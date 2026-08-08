#!/usr/bin/env bash
#
# reed test suite — pure bash, no external test framework. Exercises setup.sh
# as a black box: syntax, CLI surface, framework selection, generated hook
# content, real install/uninstall round trips, and — most importantly —
# runtime argument forwarding by sourcing the actual generated hook in a
# real shell process (printed heredoc output is not proof a hook is correct;
# see CLAUDE.md).
set -u

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
SETUP="$REPO_DIR/setup.sh"

PASS=0
FAIL=0
SKIP=0
TMP_DIRS=()

pass() { PASS=$((PASS + 1)); }
fail() { FAIL=$((FAIL + 1)); echo "FAIL: $1"; }
skip() { SKIP=$((SKIP + 1)); echo "SKIP: $1"; }

assert_contains() {
    local haystack="$1" needle="$2" desc="$3"
    if [[ "$haystack" == *"$needle"* ]]; then pass; else fail "$desc (expected to contain: $needle)"; fi
}

assert_not_contains() {
    local haystack="$1" needle="$2" desc="$3"
    if [[ "$haystack" != *"$needle"* ]]; then pass; else fail "$desc (expected NOT to contain: $needle)"; fi
}

assert_eq() {
    local actual="$1" expected="$2" desc="$3"
    if [[ "$actual" == "$expected" ]]; then pass; else fail "$desc (expected [$expected], got [$actual])"; fi
}

tmp_home() {
    local d
    d="$(mktemp -d "${TMPDIR:-/tmp}/reed-test.XXXXXX")"
    TMP_DIRS+=("$d")
    echo "$d"
}

cleanup() {
    local d
    for d in "${TMP_DIRS[@]:-}"; do
        [[ -n "$d" && -d "$d" ]] && rm -rf "$d"
    done
}
trap cleanup EXIT

# Runs setup.sh with the given HOME/SHELL/args, capturing combined
# stdout+stderr into $out and exit code into $rc. PATH is left as-is unless
# the caller overrides it (see PATH-controlled tests below). Always passes
# --force: setup.sh now runs this very suite as a pre-flight gate by
# default, and without --force here every one of these calls would spawn a
# full nested run of tests/run.sh (which itself spawns more...). The gate
# itself is tested separately, in isolation, via REED_TESTS_SCRIPT stubs —
# never remove --force from this helper to "test the real gate" instead.
# Also always passes --shell=<basename of $shell>: setup.sh now detects the
# actually-running shell from the parent process rather than trusting
# $SHELL, and every call here runs under this suite's own bash — without
# --shell forcing it, every "simulate fish/zsh" test below would silently
# detect bash instead and the whole per-shell test matrix would go blind.
run_setup() {
    local home="$1" shell="$2"; shift 2
    out=$(HOME="$home" SHELL="$shell" "$SETUP" --force --shell="$(basename "$shell")" "$@" 2>&1)
    rc=$?
}

echo "== syntax =="
syntax_err=$(bash -n "$SETUP" 2>&1)
assert_eq "$?" "0" "setup.sh passes bash -n${syntax_err:+ ($syntax_err)}"

echo "== CLI surface =="
run_setup "$(tmp_home)" /usr/bin/fish --help
assert_contains "$out" "reed setup" "--help prints usage banner"
assert_eq "$rc" "0" "--help exits 0"

run_setup "$(tmp_home)" /usr/bin/fish --version
assert_contains "$out" "reed" "--version prints something"
assert_eq "$rc" "0" "--version exits 0"

run_setup "$(tmp_home)" /usr/bin/fish --list-frameworks
assert_contains "$out" "Supported frameworks: claude copilot opencode" "--list-frameworks lists all three"
assert_eq "$rc" "0" "--list-frameworks exits 0"

echo "== framework selection precedence =="

# Build a restricted PATH with fake stub binaries so selection logic is
# tested independent of what's actually installed on the dev machine.
FAKE_BIN="$(tmp_home)/bin"
mkdir -p "$FAKE_BIN"
SAFE_PATH="$FAKE_BIN:/usr/bin:/bin"

make_stub() { printf '#!/bin/sh\ntrue\n' > "$FAKE_BIN/$1"; chmod +x "$FAKE_BIN/$1"; }
rm -f "$FAKE_BIN"/claude "$FAKE_BIN"/copilot "$FAKE_BIN"/opencode

# Only copilot+opencode on PATH -> claude absent, copilot wins (next in priority)
make_stub copilot
make_stub opencode
home="$(tmp_home)"
out=$(HOME="$home" SHELL=/usr/bin/fish PATH="$SAFE_PATH" "$SETUP" --force --shell=fish --dry-run 2>&1); rc=$?
assert_contains "$out" "Using framework: copilot" "auto-detect skips absent claude, picks next available (copilot)"

# Nothing on PATH -> falls back to claude (with a warning), even though absent
rm -f "$FAKE_BIN"/copilot "$FAKE_BIN"/opencode
home="$(tmp_home)"
out=$(HOME="$home" SHELL=/usr/bin/fish PATH="$SAFE_PATH" "$SETUP" --force --shell=fish --dry-run 2>&1); rc=$?
assert_contains "$out" "Using framework: claude" "no framework on PATH falls back to claude"
assert_contains "$out" "'claude' CLI not found on PATH" "warns when fallback framework isn't installed"

# --framework= flag wins over everything
home="$(tmp_home)"
out=$(HOME="$home" SHELL=/usr/bin/fish PATH="$SAFE_PATH" "$SETUP" --force --shell=fish --dry-run --framework=opencode 2>&1); rc=$?
assert_contains "$out" "Using framework: opencode" "--framework= flag overrides auto-detect"

# config file overrides auto-detect (but not the --framework= flag)
home="$(tmp_home)"
mkdir -p "$home/.config/reed"
echo "FRAMEWORK=opencode" > "$home/.config/reed/reed.conf"
run_setup "$home" /usr/bin/fish --dry-run
assert_contains "$out" "Using framework: opencode" "config file FRAMEWORK= overrides auto-detect"

home2="$(tmp_home)"
mkdir -p "$home2/.config/reed"
echo "FRAMEWORK=opencode" > "$home2/.config/reed/reed.conf"
run_setup "$home2" /usr/bin/fish --dry-run --framework=copilot
assert_contains "$out" "Using framework: copilot" "--framework= flag overrides config file"

# invalid values
run_setup "$(tmp_home)" /usr/bin/fish --dry-run --framework=nonsense
assert_contains "$out" "Unsupported framework: nonsense" "rejects unknown --framework= value"
assert_eq "$rc" "1" "unknown --framework= exits 1"

home="$(tmp_home)"
mkdir -p "$home/.config/reed"
echo "FRAMEWORK=nonsense" > "$home/.config/reed/reed.conf"
run_setup "$home" /usr/bin/fish --dry-run
assert_contains "$out" "Unsupported framework in" "rejects unknown FRAMEWORK= in config"
assert_eq "$rc" "1" "unknown config FRAMEWORK= exits 1"

echo "== active shell detection (not just \$SHELL) =="
# The actual bug this is fixing: $SHELL is the login default and can lie —
# e.g. login shell is fish, but the user typed `bash` into their terminal
# and is now actively running bash, then runs setup.sh from there. Detection
# must follow the real running shell (the parent process), not $SHELL.
#
# The trailing "; true" in each -c string matters: bash and zsh (not fish)
# optimize a lone *last* command in `-c` mode by exec-replacing themselves
# instead of forking, so the process that *was* bash/zsh becomes setup.sh
# itself and $PPID skips right past it — a shell quirk of this synthetic
# `-c "..."` construction, not of real interactive use (an interactive
# shell always forks to run a foreground command so it can print the next
# prompt). Without "; true" here this test can pass for the wrong reason —
# by accident landing on whatever invoked `bash -c`/`zsh -c`, which happens
# to also be bash in this suite.

home="$(tmp_home)"
out=$(bash -c "SHELL=/usr/bin/fish HOME='$home' '$SETUP' --force --dry-run; true" 2>&1); rc=$?
assert_contains "$out" "Will append to: $home/.bashrc" "actively running bash wins over \$SHELL=fish"

if command -v fish >/dev/null 2>&1; then
    home="$(tmp_home)"
    out=$(fish -c "set -x SHELL /usr/bin/bash; set -x HOME '$home'; '$SETUP' --force --dry-run" 2>&1); rc=$?
    assert_contains "$out" "Will create: $home/.config/fish/functions/fish_command_not_found.fish" "actively running fish wins over \$SHELL=bash"
else
    skip "active-fish-detection test (fish not installed)"
fi

if command -v zsh >/dev/null 2>&1; then
    home="$(tmp_home)"
    out=$(zsh -c "SHELL=/usr/bin/bash HOME='$home' '$SETUP' --force --dry-run; true" 2>&1); rc=$?
    assert_contains "$out" "Will append to: $home/.zshrc" "actively running zsh wins over \$SHELL=bash"
else
    skip "active-zsh-detection test (zsh not installed)"
fi

echo "== dry-run content per shell/framework =="

declare -A ARGS_TOKEN=([fish]='$argv' [zsh]='$*' [bash]='$*')

for shell in fish zsh bash; do
    for fw in claude copilot opencode; do
        home="$(tmp_home)"
        run_setup "$home" "/usr/bin/$shell" --dry-run --framework="$fw"
        label="$shell/$fw"
        tok="${ARGS_TOKEN[$shell]}"
        case "$fw" in
            claude)
                assert_contains "$out" 'claude -p --permission-mode auto --disallowedTools "Bash(rm -rf*)' "$label: claude denylist present"
                assert_contains "$out" '--append-system-prompt "You are reed' "$label: claude gets system prompt"
                assert_contains "$out" "-- \"$tok\"" "$label: forwards args via $tok"
                ;;
            copilot)
                assert_contains "$out" "copilot -p \"$tok\" --allow-all-tools" "$label: copilot invocation shape"
                assert_contains "$out" "--deny-tool='shell(rm -rf:*)'" "$label: copilot denylist present"
                assert_not_contains "$out" "append-system-prompt" "$label: copilot does NOT get system prompt"
                assert_contains "$out" "no CLI flag for an inline system prompt" "$label: copilot caveat printed"
                ;;
            opencode)
                assert_contains "$out" "opencode run --auto \"$tok\"" "$label: opencode invocation shape"
                assert_not_contains "$out" "deny-tool" "$label: opencode has no CLI denylist"
                assert_not_contains "$out" "append-system-prompt" "$label: opencode does NOT get system prompt"
                assert_contains "$out" "tool denylist is configured in its own config file" "$label: opencode denylist caveat printed"
                ;;
        esac
    done
done

echo "== extra args passthrough (dry-run) =="
home="$(tmp_home)"
run_setup "$home" /usr/bin/fish --dry-run --framework=claude --model=opus
assert_contains "$out" '"--model=opus"' "unrecognized --flag is quoted and forwarded"
assert_contains "$out" "Passing through to the underlying CLI: --model=opus" "announces passthrough flags"

echo "== unsupported shell =="
run_setup "$(tmp_home)" /usr/bin/tcsh --dry-run
assert_contains "$out" "Unsupported or undetected shell" "unknown \$SHELL is rejected"
assert_eq "$rc" "1" "unknown shell exits 1"

echo "== uninstall with nothing installed =="
for shell in fish zsh bash; do
    home="$(tmp_home)"
    run_setup "$home" "/usr/bin/$shell" --uninstall
    assert_contains "$out" "Nothing to uninstall" "$shell: --uninstall no-ops cleanly when nothing installed"
    assert_eq "$rc" "0" "$shell: --uninstall exits 0 when nothing installed"
done

echo "== real install / idempotency / uninstall round trip =="

real_round_trip() {
    local shell="$1" fw="$2" home installed_path
    home="$(tmp_home)"

    case "$shell" in
        fish) installed_path="$home/.config/fish/functions/fish_command_not_found.fish" ;;
        zsh)  installed_path="$home/.zshrc" ;;
        bash) installed_path="$home/.bashrc" ;;
    esac

    out=$(HOME="$home" SHELL="/usr/bin/$shell" bash -c "echo y | '$SETUP' --force --shell='$shell' --framework='$fw'" 2>&1); rc=$?
    if [[ ! -f "$installed_path" ]]; then
        fail "$shell/$fw: install did not create $installed_path"
        return
    fi
    pass # install created the expected file

    # idempotency: second install must not prompt, must not duplicate
    before="$(cat "$installed_path")"
    run_setup "$home" "/usr/bin/$shell" --framework="$fw"
    assert_contains "$out" "already installed" "$shell/$fw: reinstall detected as already-installed"
    after="$(cat "$installed_path")"
    assert_eq "$after" "$before" "$shell/$fw: reinstall did not modify the hook"

    # config example was written and not clobbered on reinstall
    example="$home/.config/reed/reed.conf.example"
    if [[ -f "$example" ]]; then
        pass
        assert_contains "$(cat "$example")" "#FRAMEWORK=claude" "$shell/$fw: config example has expected template line"
        echo "# sentinel" >> "$example"
        run_setup "$home" "/usr/bin/$shell" --uninstall <<< "y" >/dev/null
        HOME="$home" SHELL="/usr/bin/$shell" bash -c "echo y | '$SETUP' --force --shell='$shell' --framework='$fw'" >/dev/null 2>&1
        assert_contains "$(cat "$example")" "# sentinel" "$shell/$fw: existing config example is not clobbered on reinstall"
        # restore clean state for the uninstall test below
        rm -f "$example"
    else
        fail "$shell/$fw: config example was not created on install"
    fi

    # uninstall removes it
    out=$(HOME="$home" SHELL="/usr/bin/$shell" bash -c "echo y | '$SETUP' --force --shell='$shell' --uninstall" 2>&1); rc=$?
    case "$shell" in
        fish)
            [[ ! -f "$installed_path" ]] && pass || fail "$shell/$fw: uninstall did not remove hook file"
            ;;
        *)
            if grep -qF '# >>> reed >>>' "$installed_path" 2>/dev/null; then
                fail "$shell/$fw: uninstall left the reed block in $installed_path"
            else
                pass
            fi
            ;;
    esac
}

real_round_trip fish claude
real_round_trip bash copilot
if command -v zsh >/dev/null 2>&1; then
    real_round_trip zsh opencode
else
    skip "zsh round-trip test (zsh not installed)"
fi

echo "== runtime argument forwarding (sourced hooks in real shells) =="

if command -v fish >/dev/null 2>&1; then
    home="$(tmp_home)"
    HOME="$home" SHELL=/usr/bin/fish bash -c "echo y | '$SETUP' --force --shell=fish --framework=claude --add-dir='/some path/with space' --model=opus" >/dev/null 2>&1
    hook="$home/.config/fish/functions/fish_command_not_found.fish"
    captured=$(fish -c "
        source '$hook'
        function claude
            for a in \$argv
                echo \"ARG<\$a>\"
            end
        end
        fish_command_not_found not-a-real-cmd --flag
    " 2>&1)
    assert_contains "$captured" 'ARG<--add-dir=/some path/with space>' "fish: extra arg with spaces forwarded as one token"
    assert_contains "$captured" 'ARG<--model=opus>' "fish: second extra arg forwarded"
    assert_contains "$captured" 'ARG<not-a-real-cmd --flag>' "fish: attempted command line forwarded as the prompt"
else
    skip "fish runtime forwarding test (fish not installed)"
fi

home="$(tmp_home)"
HOME="$home" SHELL=/usr/bin/bash bash -c "echo y | '$SETUP' --force --shell=bash --framework=copilot --add-dir='/some path/with space'" >/dev/null 2>&1
captured=$(bash -c "
    copilot() { for a in \"\$@\"; do echo \"ARG<\$a>\"; done; }
    source '$home/.bashrc'
    command_not_found_handle not-a-real-cmd --flag
")
assert_contains "$captured" 'ARG<--add-dir=/some path/with space>' "bash: extra arg with spaces forwarded as one token"
assert_contains "$captured" 'ARG<not-a-real-cmd --flag>' "bash: attempted command line forwarded as the prompt"

if command -v zsh >/dev/null 2>&1; then
    home="$(tmp_home)"
    HOME="$home" SHELL=/usr/bin/zsh bash -c "echo y | '$SETUP' --force --shell=zsh --framework=opencode" >/dev/null 2>&1
    captured=$(zsh -c "
        opencode() { for a in \"\$@\"; do echo \"ARG<\$a>\"; done; }
        source '$home/.zshrc'
        command_not_found_handler not-a-real-cmd --flag
    ")
    assert_contains "$captured" 'ARG<run>' "zsh: opencode invoked with run subcommand"
    assert_contains "$captured" 'ARG<not-a-real-cmd --flag>' "zsh: attempted command line forwarded as the prompt"
else
    skip "zsh runtime forwarding test (zsh not installed)"
fi

echo "== pre-flight test gate =="
# Tested in isolation via REED_TESTS_SCRIPT stubs, never against the real
# tests/run.sh — pointing setup.sh's gate at the real suite here would spawn
# a nested run of this very suite. See the note on run_setup() above.

fake_pass="$(tmp_home)/fake-pass.sh"
printf '#!/usr/bin/env bash\necho "fake suite: all good"\nexit 0\n' > "$fake_pass"
chmod +x "$fake_pass"

fake_fail="$(tmp_home)/fake-fail.sh"
printf '#!/usr/bin/env bash\necho "fake suite: boom"\nexit 1\n' > "$fake_fail"
chmod +x "$fake_fail"

home="$(tmp_home)"
out=$(REED_TESTS_SCRIPT="$fake_fail" HOME="$home" SHELL=/usr/bin/fish "$SETUP" --shell=fish --dry-run 2>&1); rc=$?
assert_contains "$out" "fake suite: boom" "gate: failing pre-flight suite's output is shown"
assert_contains "$out" "Pre-flight tests failed" "gate: failure message shown"
assert_eq "$rc" "1" "gate: aborts (exit 1) when pre-flight tests fail"
assert_not_contains "$out" "Using framework" "gate: install preview never runs after a failed gate"

home="$(tmp_home)"
out=$(REED_TESTS_SCRIPT="$fake_pass" HOME="$home" SHELL=/usr/bin/fish "$SETUP" --shell=fish --dry-run 2>&1); rc=$?
assert_contains "$out" "Pre-flight tests passed" "gate: success message shown"
assert_contains "$out" "Using framework" "gate: install preview runs after a passing gate"
assert_eq "$rc" "0" "gate: exits 0 when pre-flight tests pass"

home="$(tmp_home)"
out=$(REED_TESTS_SCRIPT="$fake_fail" HOME="$home" SHELL=/usr/bin/fish "$SETUP" --shell=fish --dry-run --force 2>&1); rc=$?
assert_contains "$out" "Skipping pre-flight tests (--force)" "gate: --force announces the skip"
assert_not_contains "$out" "fake suite" "gate: --force never invokes the pre-flight suite at all"
assert_contains "$out" "Using framework" "gate: --force + --dry-run still previews normally"
assert_eq "$rc" "0" "gate: --force + --dry-run exits 0 even though the (skipped) suite would fail"

home="$(tmp_home)"
out=$(REED_TESTS_SCRIPT="$(tmp_home)/does-not-exist.sh" HOME="$home" SHELL=/usr/bin/fish "$SETUP" --shell=fish --dry-run 2>&1); rc=$?
assert_contains "$out" "test suite not found" "gate: missing tests script warns instead of failing"
assert_contains "$out" "Using framework" "gate: missing tests script does not block install preview"
assert_eq "$rc" "0" "gate: missing tests script still exits 0"

# --uninstall never runs the gate, even with a suite that would fail
home="$(tmp_home)"
out=$(REED_TESTS_SCRIPT="$fake_fail" HOME="$home" SHELL=/usr/bin/fish "$SETUP" --shell=fish --uninstall 2>&1); rc=$?
assert_not_contains "$out" "fake suite" "gate: --uninstall never invokes the pre-flight suite"
assert_not_contains "$out" "Pre-flight" "gate: --uninstall prints no pre-flight messaging at all"
assert_contains "$out" "Nothing to uninstall" "gate: --uninstall proceeds normally with a failing suite present"
assert_eq "$rc" "0" "gate: --uninstall exits 0 despite the (never-run) suite failing"

home="$(tmp_home)"
out=$(REED_TESTS_SCRIPT="$fake_fail" HOME="$home" SHELL=/usr/bin/fish "$SETUP" --shell=fish --dry-run --uninstall 2>&1); rc=$?
assert_not_contains "$out" "fake suite" "gate: --dry-run --uninstall never invokes the pre-flight suite either"

echo "== --test / --check standalone flags =="

home="$(tmp_home)"
out=$(REED_TESTS_SCRIPT="$fake_pass" HOME="$home" SHELL=/usr/bin/fish "$SETUP" --test 2>&1); rc=$?
assert_contains "$out" "fake suite: all good" "--test: runs the (stubbed) suite and shows its output"
assert_not_contains "$out" "Using framework" "--test: never proceeds to an install preview"
assert_eq "$rc" "0" "--test: exits 0 when the suite passes"
[[ ! -e "$home/.config" ]] && pass || fail "--test: made no filesystem changes under HOME"

home="$(tmp_home)"
out=$(REED_TESTS_SCRIPT="$fake_fail" HOME="$home" SHELL=/usr/bin/fish "$SETUP" --check 2>&1); rc=$?
assert_contains "$out" "fake suite: boom" "--check: runs the (stubbed) suite and shows its output"
assert_eq "$rc" "1" "--check: exits 1 when the suite fails"

echo
echo "== summary =="
echo "PASS: $PASS  FAIL: $FAIL  SKIP: $SKIP"
[[ "$FAIL" -eq 0 ]]
