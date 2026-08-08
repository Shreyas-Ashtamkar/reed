#!/usr/bin/env bash
#
# reed test suite — pure bash, no external test framework. Exercises the
# whole system as a black box: setup.sh's CLI, install/uninstall round
# trips, configure.sh, and — most importantly — runner.sh's runtime
# resolution and command construction, both called directly and via the
# actual shell hooks sourced in real fish/zsh/bash processes (printed
# heredoc output is not proof a hook is correct; see CLAUDE.md).
set -u

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
SETUP="$REPO_DIR/setup.sh"
RUNNER="$REPO_DIR/runner.sh"
CONFIGURE="$REPO_DIR/configure.sh"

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
# stdout+stderr into $out and exit code into $rc. Always passes --force:
# setup.sh now runs this very suite as a pre-flight gate by default, and
# without --force here every one of these calls would spawn a full nested
# run of tests/run.sh (which itself spawns more...). The gate itself is
# tested separately, in isolation, via REED_TESTS_SCRIPT stubs — never
# remove --force from this helper to "test the real gate" instead. Also
# always passes --shell=<basename of $shell>: setup.sh detects the
# actually-running shell from the parent process rather than trusting
# $SHELL, and every call here runs under this suite's own bash — without
# --shell forcing it, every "simulate fish/zsh" test below would silently
# detect bash instead and the whole per-shell test matrix would go blind.
run_setup() {
    local home="$1" shell="$2"; shift 2
    out=$(HOME="$home" SHELL="$shell" "$SETUP" --force --shell="$(basename "$shell")" "$@" 2>&1)
    rc=$?
}

# Fake stub binaries so framework availability is tested independent of
# what's actually installed on the dev machine.
FAKE_BIN_ROOT="$(tmp_home)/bin"
mkdir -p "$FAKE_BIN_ROOT"
SAFE_PATH="$FAKE_BIN_ROOT:/usr/bin:/bin"

# Captures argv as ARG<...> lines, one per arg, to stdout — used to assert
# on exactly what runner.sh passed through, regardless of framework.
make_capture_stub() {
    printf '#!/usr/bin/env bash\nfor a in "$@"; do echo "ARG<$a>"; done\n' > "$FAKE_BIN_ROOT/$1"
    chmod +x "$FAKE_BIN_ROOT/$1"
}
make_sleep_stub() {
    printf '#!/usr/bin/env bash\nsleep %s\necho done\n' "$2" > "$FAKE_BIN_ROOT/$1"
    chmod +x "$FAKE_BIN_ROOT/$1"
}
rm -f "$FAKE_BIN_ROOT"/claude "$FAKE_BIN_ROOT"/copilot "$FAKE_BIN_ROOT"/opencode

echo "== syntax =="
for f in "$SETUP" "$RUNNER" "$CONFIGURE"; do
    syntax_err=$(bash -n "$f" 2>&1)
    assert_eq "$?" "0" "$(basename "$f") passes bash -n${syntax_err:+ ($syntax_err)}"
done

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

# Regression: available_frameworks()'s last statement used to be a bare
# `command -v X && echo X` inside a for loop — under set -e, if the *last*
# framework checked (opencode, last in SUPPORTED_FRAMEWORKS) wasn't found,
# the loop's own exit status was 1, and since available_frameworks() is
# called as `installed="$(available_frameworks)"`, that silently aborted
# --list-frameworks entirely (no output, exit 1) whenever opencode wasn't
# installed but something earlier in the list was — the single most common
# case on a real machine.
make_capture_stub_bare() { printf '#!/usr/bin/env bash\ntrue\n' > "$FAKE_BIN_ROOT/$1"; chmod +x "$FAKE_BIN_ROOT/$1"; }
rm -f "$FAKE_BIN_ROOT"/claude "$FAKE_BIN_ROOT"/copilot "$FAKE_BIN_ROOT"/opencode
make_capture_stub_bare claude
out=$(PATH="$SAFE_PATH" HOME="$(tmp_home)" SHELL=/usr/bin/fish "$SETUP" --list-frameworks 2>&1); rc=$?
assert_eq "$rc" "0" "--list-frameworks exits 0 even when the last-priority framework (opencode) is absent"
assert_contains "$out" "  - claude" "--list-frameworks still lists what IS available in that case"
rm -f "$FAKE_BIN_ROOT/claude"

echo "== supported shells are discovered from hooks/, not hardcoded =="
hook_files=("$REPO_DIR"/hooks/*)
assert_eq "${#hook_files[@]}" "3" "hooks/ has exactly 3 templates"
for s in fish zsh bash; do
    [[ -f "$REPO_DIR/hooks/$s" ]] && pass || fail "hooks/$s exists"
done
run_setup "$(tmp_home)" /usr/bin/fish --help
for s in fish zsh bash; do
    assert_contains "$out" "$s" "--help's shell list (derived from hooks/) includes $s"
done

echo "== runner.sh: framework resolution =="

resolve() {
    # $1=config contents (may be empty), $2=PATH, remaining = argv to runner.sh
    local conf home
    home="$(tmp_home)"
    conf="$home/reed.conf"
    printf '%s' "$1" > "$conf"
    shift
    local path="$1"; shift
    REED_CONFIG_FILE="$conf" REED_RESOLVE_ONLY=1 PATH="$path" "$RUNNER" "$@" 2>/dev/null
}

make_capture_stub copilot
make_capture_stub opencode
out="$(resolve "" "$SAFE_PATH" foo)"
assert_eq "$out" "copilot" "no FRAMEWORK set, claude absent -> auto-detect picks next available (copilot)"

rm -f "$FAKE_BIN_ROOT/copilot" "$FAKE_BIN_ROOT/opencode"
out="$(resolve "" "$SAFE_PATH" foo)"
assert_eq "$out" "" "nothing available and nothing configured -> resolves to nothing"

make_capture_stub opencode
out="$(resolve $'FRAMEWORK=claude\nFALLBACK_FRAMEWORK=opencode' "$SAFE_PATH" foo)"
assert_eq "$out" "opencode" "configured primary unavailable -> falls back to configured fallback"

out="$(resolve $'FRAMEWORK=claude\nFALLBACK_FRAMEWORK=copilot' "$SAFE_PATH" foo)"
assert_eq "$out" "" "primary and fallback both unavailable -> resolves to nothing, no silent third choice"

make_capture_stub claude
out="$(resolve $'FRAMEWORK=claude\nFALLBACK_FRAMEWORK=opencode' "$SAFE_PATH" foo)"
assert_eq "$out" "claude" "configured primary, when available, wins over fallback"
rm -f "$FAKE_BIN_ROOT/claude"

home="$(tmp_home)"
conf="$home/reed.conf"
printf 'EXCLUDE_CMDS="git ls"\n' > "$conf"
out=$(REED_CONFIG_FILE="$conf" PATH="$SAFE_PATH" "$RUNNER" ls -la 2>&1); rc=$?
assert_contains "$out" "ls: command not found" "EXCLUDE_CMDS steps aside before even trying to resolve a framework"
assert_eq "$rc" "127" "excluded command exits 127"

home="$(tmp_home)"
conf="$home/reed.conf"
printf 'EXCLUDE_CMDS="docker"\n' > "$conf"
out=$(REED_CONFIG_FILE="$conf" PATH="$SAFE_PATH" "$RUNNER" sudo docker ps 2>&1); rc=$?
assert_contains "$out" "sudo: command not found" "EXCLUDE_CMDS also catches a sudo-prefixed excluded command"
assert_eq "$rc" "127" "sudo-prefixed excluded command exits 127"

home="$(tmp_home)"
conf="$home/reed.conf"
printf 'FRAMEWORK="cluade"\n' > "$conf"
out=$(REED_CONFIG_FILE="$conf" PATH="$SAFE_PATH" "$RUNNER" foo 2>&1)
assert_contains "$out" 'FRAMEWORK="cluade"' "typo'd FRAMEWORK gets a clear diagnostic instead of silent fallthrough"
assert_contains "$out" "not a supported framework" "diagnostic explains why"

home="$(tmp_home)"
conf="$home/reed.conf"
printf 'FALLBACK_FRAMEWORK="cluade"\n' > "$conf"
out=$(REED_CONFIG_FILE="$conf" PATH="$SAFE_PATH" "$RUNNER" foo 2>&1)
assert_contains "$out" 'FALLBACK_FRAMEWORK="cluade"' "typo'd FALLBACK_FRAMEWORK also gets a diagnostic"

echo "== runner.sh: command construction per framework =="

make_capture_stub claude
make_capture_stub copilot
make_capture_stub opencode

build() {
    # $1=config contents, remaining = argv to runner.sh
    local conf home
    home="$(tmp_home)"
    conf="$home/reed.conf"
    printf '%s' "$1" > "$conf"
    shift
    REED_CONFIG_FILE="$conf" PATH="$SAFE_PATH" "$RUNNER" "$@" 2>/dev/null
}

out="$(build $'FRAMEWORK=claude' do-a-thing --now)"
assert_contains "$out" "ARG<-p>" "claude: -p present"
assert_contains "$out" "ARG<--permission-mode>" "claude: auto-approve maps to --permission-mode (default AUTO_APPROVE=yes)"
assert_contains "$out" "ARG<auto>" "claude: --permission-mode value is auto"
assert_contains "$out" "ARG<--disallowedTools>" "claude: denylist flag present"
assert_contains "$out" "ARG<Bash(rm -rf*) Bash(rm -fr*)" "claude: base nuke commands in denylist"
assert_contains "$out" "ARG<--append-system-prompt>" "claude: system prompt flag present"
assert_contains "$out" "ARG<You are reed" "claude: base system prompt text present"
assert_contains "$out" "ARG<-->" "claude: -- separator before prompt"
assert_contains "$out" "ARG<do-a-thing --now>" "claude: full command line forwarded as one prompt arg"

out="$(build $'FRAMEWORK=copilot' do-a-thing --now)"
assert_contains "$out" "ARG<-p>" "copilot: -p present"
assert_contains "$out" "ARG<do-a-thing --now>" "copilot: prompt is the arg to -p"
assert_contains "$out" "ARG<--allow-all-tools>" "copilot: auto-approve maps to --allow-all-tools"
assert_contains "$out" "ARG<--deny-tool=shell(rm -rf:*)>" "copilot: denylist present as separate tokens"

out="$(build $'FRAMEWORK=opencode' do-a-thing --now)"
assert_contains "$out" "ARG<run>" "opencode: run subcommand present"
assert_contains "$out" "ARG<--auto>" "opencode: auto-approve maps to --auto"
assert_contains "$out" "ARG<do-a-thing --now>" "opencode: prompt is the final positional arg"

echo "== runner.sh: MODEL, EXTRA_FLAGS, AUTO_APPROVE, NUKE_CMDS_EXTRA config knobs =="

out="$(build $'FRAMEWORK=claude\nMODEL=opus\nEXTRA_FLAGS="--effort high"\nNUKE_CMDS_EXTRA="curl wget"' hi)"
assert_contains "$out" $'ARG<--model>\nARG<opus>' "claude: MODEL becomes --model <value>"
assert_contains "$out" $'ARG<--effort>\nARG<high>' "claude: EXTRA_FLAGS word-split into separate argv tokens"
# NUKE_CMDS_EXTRA is itself space-split into individual (single-word) stems,
# same as BASE_NUKE_CMDS's own single-word entries — it can't represent a
# multi-word stem, only add more stems. Both land in the same joined
# --disallowedTools argument as the base list, not separate ARG<> tokens.
assert_contains "$out" "Bash(curl*)" "claude: NUKE_CMDS_EXTRA's first stem appended to denylist"
assert_contains "$out" "Bash(wget*)" "claude: NUKE_CMDS_EXTRA's second stem appended to denylist"

out="$(build $'FRAMEWORK=claude\nAUTO_APPROVE=no' hi)"
assert_not_contains "$out" "permission-mode" "claude: AUTO_APPROVE=no omits --permission-mode"

out="$(build $'FRAMEWORK=copilot\nAUTO_APPROVE=no' hi)"
assert_not_contains "$out" "allow-all-tools" "copilot: AUTO_APPROVE=no omits --allow-all-tools"

out="$(build $'FRAMEWORK=opencode\nAUTO_APPROVE=no' hi)"
assert_not_contains "$out" "ARG<--auto>" "opencode: AUTO_APPROVE=no omits --auto"

out="$(build $'FRAMEWORK=claude' hi)"
assert_not_contains "$out" "model" "claude: blank MODEL omits --model entirely"

echo "== runner.sh: QUIET, CONFIRM_BEFORE_RUN, LOG_FILE, TIMEOUT =="

home="$(tmp_home)"
conf="$home/reed.conf"
printf 'FRAMEWORK=claude\n' > "$conf"
out=$(REED_CONFIG_FILE="$conf" PATH="$SAFE_PATH" "$RUNNER" hi 2>&1)
assert_contains "$out" "reed: routing to claude" "QUIET=no (default): routing banner shown"

home="$(tmp_home)"
conf="$home/reed.conf"
printf 'FRAMEWORK=claude\nQUIET=yes\n' > "$conf"
out=$(REED_CONFIG_FILE="$conf" PATH="$SAFE_PATH" "$RUNNER" hi 2>&1)
assert_not_contains "$out" "reed: routing to" "QUIET=yes: routing banner suppressed"

home="$(tmp_home)"
conf="$home/reed.conf"
printf 'FRAMEWORK=claude\nCONFIRM_BEFORE_RUN=yes\n' > "$conf"
out=$(REED_CONFIG_FILE="$conf" PATH="$SAFE_PATH" "$RUNNER" hi </dev/null 2>&1); rc=$?
assert_eq "$rc" "127" "CONFIRM_BEFORE_RUN=yes with no tty available safely declines rather than auto-running"

home="$(tmp_home)"
conf="$home/reed.conf"
logfile="$home/reed.log"
printf 'FRAMEWORK=claude\nLOG_FILE=%s\n' "$logfile" > "$conf"
REED_CONFIG_FILE="$conf" PATH="$SAFE_PATH" "$RUNNER" my-command >/dev/null 2>&1
assert_contains "$(cat "$logfile" 2>/dev/null)" "framework=claude" "LOG_FILE: invocation metadata logged"
assert_contains "$(cat "$logfile" 2>/dev/null)" "cmd=my-command" "LOG_FILE: command logged"
assert_not_contains "$(cat "$logfile" 2>/dev/null)" "ARG<" "LOG_FILE: never logs the framework's response, only the invocation"

if command -v timeout >/dev/null 2>&1; then
    make_sleep_stub claude 2
    home="$(tmp_home)"
    conf="$home/reed.conf"
    printf 'FRAMEWORK=claude\nTIMEOUT=1\n' > "$conf"
    start=$SECONDS
    REED_CONFIG_FILE="$conf" PATH="$SAFE_PATH" "$RUNNER" hi >/dev/null 2>&1; rc=$?
    elapsed=$((SECONDS - start))
    assert_eq "$rc" "124" "TIMEOUT kills a slow invocation with timeout(1)'s exit code"
    [[ "$elapsed" -lt 2 ]] && pass || fail "TIMEOUT actually cuts the invocation short (took ${elapsed}s, expected <2s)"
    make_capture_stub claude
else
    skip "TIMEOUT test (no \`timeout\` binary on this system)"
fi

echo "== setup.sh: config-write safety (injection & sed-metacharacter payloads) =="
# reed.conf is `source`d directly by runner.sh on every invocation, so any
# value written into it unescaped is a potential arbitrary-code-execution
# vector the moment it's next sourced. Values reach reed.conf via unrecognized
# setup.sh flags (folded into EXTRA_FLAGS) and, less directly, anything typed
# at a configure.sh prompt — both go through the same dquote()/set_config_value().

home="$(tmp_home)"
marker="$home/PWNED_INJECTION"
echo y | HOME="$home" SHELL=/usr/bin/fish "$SETUP" --force --shell=fish --framework=claude "--payload=\$(touch $marker)" >/dev/null 2>&1
[[ ! -e "$marker" ]] && pass || fail "command substitution embedded in an unrecognized --flag value must never execute"
conf="$home/.config/reed/reed.conf"
(source "$conf"; [[ "$EXTRA_FLAGS" == '--payload=$(touch '"$marker"')' ]]) \
    && pass || fail "the payload survives as literal text in EXTRA_FLAGS after round-tripping through reed.conf"

# Exercises set_config_value()'s *update an existing key* path specifically
# (EXTRA_FLAGS already exists — configure.sh just wrote it blank — so this
# is the update branch, not the append-new-key one): before the fix this
# used sed with the raw value as replacement text, where `&` means "whole
# match" and `|` breaks the `s|||` delimiter.
home="$(tmp_home)"
out=$(echo y | HOME="$home" SHELL=/usr/bin/fish "$SETUP" --force --shell=fish --framework=claude '--a=x&y|z' 2>&1); rc=$?
assert_eq "$rc" "0" "a value containing sed-special characters (&, |) doesn't crash the install"
conf="$home/.config/reed/reed.conf"
(source "$conf"; [[ "$EXTRA_FLAGS" == '--a=x&y|z' ]]) \
    && pass || fail "& and | survive unescaped/uncorrupted in the written config (not sed-expanded/truncated)"

echo "== configure.sh =="

home="$(tmp_home)"
conf="$home/reed.conf"
REED_CONFIG_FILE="$conf" "$CONFIGURE" </dev/null >/dev/null 2>&1
assert_eq "$?" "0" "configure.sh (non-interactive, no tty) exits 0"
[[ -f "$conf" ]] && pass || fail "configure.sh writes the config file"
assert_contains "$(cat "$conf" 2>/dev/null)" "FRAMEWORK=" "configure.sh's output has a FRAMEWORK= line"
assert_contains "$(cat "$conf" 2>/dev/null)" 'AUTO_APPROVE="yes"' "configure.sh's non-interactive defaults include AUTO_APPROVE=yes"

out=$(REED_CONFIG_FILE="$conf" "$CONFIGURE" </dev/null 2>&1); rc=$?
assert_contains "$out" "already exists" "configure.sh refuses to clobber an existing config without --force"
assert_eq "$rc" "0" "configure.sh no-ops cleanly (exit 0) rather than failing on an existing config"

echo "FRAMEWORK=sentinel-value" > "$conf"
REED_CONFIG_FILE="$conf" "$CONFIGURE" --force </dev/null >/dev/null 2>&1
assert_not_contains "$(cat "$conf")" "sentinel-value" "configure.sh --force regenerates the config from scratch"

echo "== setup.sh: dry-run preview reflects runner.sh's real resolution =="

home="$(tmp_home)"
mkdir -p "$home/.config/reed"
printf 'FRAMEWORK=copilot\n' > "$home/.config/reed/reed.conf"
run_setup "$home" /usr/bin/fish --dry-run
assert_contains "$out" "Would currently select: copilot" "dry-run preview shows the configured primary"

home="$(tmp_home)"
run_setup "$home" /usr/bin/fish --dry-run --framework=nonsense
assert_contains "$out" "Unsupported framework: nonsense" "rejects unknown --framework= value"
assert_eq "$rc" "1" "unknown --framework= exits 1"

# Regression: the "no framework available" warning used to be gated on
# `-z "$FRAMEWORK_OVERRIDE"`, so passing --framework=NAME for a CLI that
# isn't actually installed suppressed the warning outright, regardless of
# whether it (or a fallback) was reachable. The "command construction"
# section above left claude/copilot/opencode stubs all present in
# FAKE_BIN_ROOT for later sections to reuse — copilot/opencode are
# deliberately removed for the next few tests and restored afterward so
# that invariant holds for everything downstream (notably the runtime
# forwarding tests near the end of this file).
rm -f "$FAKE_BIN_ROOT/copilot" "$FAKE_BIN_ROOT/opencode"

home="$(tmp_home)"
out=$(HOME="$home" SHELL=/usr/bin/fish PATH="$SAFE_PATH" "$SETUP" --force --shell=fish --dry-run --framework=copilot 2>&1); rc=$?
assert_contains "$out" "'copilot' CLI not found on PATH" "--framework=NAME for an uninstalled CLI still warns"
assert_contains "$out" "Would currently select: (none" "...and the preview honestly reflects that, not stale on-disk state"

# Same override, but with an available FALLBACK_FRAMEWORK configured — the
# override-aware preview must still find it (not just check the override in
# isolation), and no warning should fire since the hook wouldn't actually
# step aside.
make_capture_stub opencode
home="$(tmp_home)"
mkdir -p "$home/.config/reed"
printf 'FALLBACK_FRAMEWORK="opencode"\n' > "$home/.config/reed/reed.conf"
out=$(HOME="$home" SHELL=/usr/bin/fish PATH="$SAFE_PATH" "$SETUP" --force --shell=fish --dry-run --framework=copilot 2>&1); rc=$?
assert_contains "$out" "Would currently select: opencode" "--framework=NAME preview is fallback-aware, not override-in-isolation"
assert_not_contains "$out" "Warning:" "...so no 'would step aside' warning fires when a fallback actually covers it"

# Regression: framework_caveat() (copilot/opencode caveats) was dropped
# entirely when framework selection moved into runner.sh, with no
# non-interactive replacement — only configure.sh's TTY-gated prompts
# mentioned it, so scripted/CI installs got no warning at all.
make_capture_stub copilot
home="$(tmp_home)"
out=$(HOME="$home" SHELL=/usr/bin/fish PATH="$SAFE_PATH" "$SETUP" --force --shell=fish --dry-run --framework=copilot </dev/null 2>&1)
assert_contains "$out" "no CLI flag for an inline system prompt" "copilot caveat prints even for a non-interactive (stdin not a TTY) dry-run"

home="$(tmp_home)"
out=$(HOME="$home" SHELL=/usr/bin/fish PATH="$SAFE_PATH" "$SETUP" --force --shell=fish --dry-run --framework=opencode </dev/null 2>&1)
assert_contains "$out" "denylist is configured in its own config" "opencode caveat prints non-interactively too"

# Restore the fixture invariant: claude/copilot/opencode all present, as
# the "command construction" section above left them and as later sections
# (runtime forwarding especially) assume.
make_capture_stub copilot
make_capture_stub opencode

echo "== setup.sh: hook content is static, framework-independent =="

hook_body() {
    # Everything between the two "---" markers in the dry-run preview — the
    # part that doesn't vary by tmp $HOME.
    sed -n '/^---$/,/^---$/p' <<< "$1" | sed '1d;$d'
}

home="$(tmp_home)"
run_setup "$home" /usr/bin/fish --dry-run
fish_preview="$(hook_body "$out")"
home="$(tmp_home)"
run_setup "$home" /usr/bin/fish --dry-run --framework=opencode
assert_eq "$(hook_body "$out")" "$fish_preview" "the fish hook preview is identical regardless of --framework= (framework lives in config, not the hook)"
assert_contains "$out" 'reed/runner.sh" $argv' "fish hook forwards argv to runner.sh"

home="$(tmp_home)"
run_setup "$home" /usr/bin/bash --dry-run
assert_contains "$out" 'reed/runner.sh" "$@"' "bash hook forwards args to runner.sh"
assert_contains "$out" "command_not_found_handle()" "bash hook defines the bash-specific handler name"

home="$(tmp_home)"
run_setup "$home" /usr/bin/zsh --dry-run
assert_contains "$out" "command_not_found_handler()" "zsh hook defines the zsh-specific handler name"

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

    conf="$home/.config/reed/reed.conf"
    [[ -f "$conf" ]] && pass || fail "$shell/$fw: install did not create $conf"
    assert_contains "$(cat "$conf" 2>/dev/null)" "FRAMEWORK=\"$fw\"" "$shell/$fw: --framework= was written into reed.conf"

    runner_dest="$home/.config/reed/runner.sh"
    [[ -x "$runner_dest" ]] && pass || fail "$shell/$fw: runner.sh was installed and made executable"

    # idempotency: second install must not prompt, must not duplicate, and
    # must not touch the hook file or the config
    before_hook="$(cat "$installed_path")"
    before_conf="$(cat "$conf")"
    run_setup "$home" "/usr/bin/$shell" --framework="$fw"
    assert_contains "$out" "already installed" "$shell/$fw: reinstall detected as already-installed"
    assert_eq "$(cat "$installed_path")" "$before_hook" "$shell/$fw: reinstall did not modify the hook"
    assert_eq "$(cat "$conf")" "$before_conf" "$shell/$fw: reinstall did not modify the config"

    # uninstall removes the hook but leaves config/runner alone (shared,
    # low-risk to leave behind — see CLAUDE.md on --uninstall's scope)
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
    [[ -f "$conf" ]] && pass || fail "$shell/$fw: uninstall left reed.conf in place"
    [[ -x "$runner_dest" ]] && pass || fail "$shell/$fw: uninstall left runner.sh in place"
}

real_round_trip fish claude
real_round_trip bash copilot
if command -v zsh >/dev/null 2>&1; then
    real_round_trip zsh opencode
else
    skip "zsh round-trip test (zsh not installed)"
fi

echo "== real install: unrecognized flags fold into EXTRA_FLAGS =="

home="$(tmp_home)"
out=$(HOME="$home" SHELL=/usr/bin/fish bash -c "echo y | '$SETUP' --force --shell=fish --framework=claude --model=opus --effort=high" 2>&1); rc=$?
assert_contains "$out" "Will fold into EXTRA_FLAGS in" "announces which flags will be folded into config"
conf="$home/.config/reed/reed.conf"
assert_contains "$(cat "$conf" 2>/dev/null)" 'EXTRA_FLAGS="--model=opus --effort=high"' "unrecognized flags land in EXTRA_FLAGS verbatim"

echo "== real install: first install auto-runs configure.sh, second doesn't =="

home="$(tmp_home)"
out=$(HOME="$home" SHELL=/usr/bin/fish bash -c "echo y | '$SETUP' --force --shell=fish" 2>&1); rc=$?
assert_contains "$out" "running ./configure.sh" "first install with no config runs configure.sh automatically"
conf="$home/.config/reed/reed.conf"
[[ -f "$conf" ]] && pass || fail "reed.conf exists after first install"

echo y | HOME="$home" SHELL=/usr/bin/fish bash -c "echo y | '$SETUP' --force --shell=fish --uninstall" >/dev/null 2>&1
before_conf="$(cat "$conf")"
out=$(HOME="$home" SHELL=/usr/bin/fish bash -c "echo y | '$SETUP' --force --shell=fish" 2>&1); rc=$?
assert_not_contains "$out" "running ./configure.sh" "reinstalling with an existing config does not re-run configure.sh"
assert_eq "$(cat "$conf")" "$before_conf" "existing config is untouched by a reinstall"

echo "== real install: --configure forces regeneration even if config exists =="

home="$(tmp_home)"
HOME="$home" SHELL=/usr/bin/fish bash -c "echo y | '$SETUP' --force --shell=fish" >/dev/null 2>&1
conf="$home/.config/reed/reed.conf"
sed -i.bak 's/^FRAMEWORK=.*/FRAMEWORK=sentinel-fw/' "$conf" && rm -f "$conf.bak"
HOME="$home" SHELL=/usr/bin/fish bash -c "echo y | '$SETUP' --force --shell=fish --uninstall" >/dev/null 2>&1
out=$(HOME="$home" SHELL=/usr/bin/fish bash -c "echo y | '$SETUP' --force --shell=fish --configure" 2>&1); rc=$?
assert_not_contains "$(cat "$conf" 2>/dev/null)" "sentinel-fw" "--configure regenerates the config, discarding prior edits"

# Regression: the case above uninstalls before running --configure, which
# never actually exercised the bug — install_fish/install_rc's "already
# installed" branch always exited before ensure_config() (the only
# consumer of RECONFIGURE) ever ran, so --configure on an existing,
# still-installed hook was silently a no-op, contradicting the very "...or
# rerun with --configure" hint the "already installed" message prints.
# This one does NOT uninstall first — the hook is still there.
home="$(tmp_home)"
HOME="$home" SHELL=/usr/bin/fish bash -c "echo y | '$SETUP' --force --shell=fish" >/dev/null 2>&1
conf="$home/.config/reed/reed.conf"
sed -i.bak 's/^FRAMEWORK=.*/FRAMEWORK="sentinel-fw2"/' "$conf" && rm -f "$conf.bak"
hook="$home/.config/fish/functions/fish_command_not_found.fish"
before_hook="$(cat "$hook")"
out=$(HOME="$home" SHELL=/usr/bin/fish "$SETUP" --force --shell=fish --configure 2>&1); rc=$?
assert_contains "$out" "already installed" "--configure on an existing install still reports it as already installed"
assert_contains "$out" "Reconfigured" "...but this time actually reconfigures rather than just hinting"
assert_not_contains "$(cat "$conf" 2>/dev/null)" "sentinel-fw2" "--configure on an already-installed hook actually regenerates the config"
assert_eq "$(cat "$hook")" "$before_hook" "...without touching the hook file itself"

# --configure --dry-run must not touch anything (same "no changes" contract
# as install/uninstall's --dry-run).
home="$(tmp_home)"
HOME="$home" SHELL=/usr/bin/fish bash -c "echo y | '$SETUP' --force --shell=fish" >/dev/null 2>&1
conf="$home/.config/reed/reed.conf"
before_conf="$(cat "$conf")"
out=$(HOME="$home" SHELL=/usr/bin/fish "$SETUP" --force --shell=fish --configure --dry-run 2>&1); rc=$?
assert_contains "$out" "Would reconfigure" "--configure --dry-run previews rather than acting"
assert_eq "$(cat "$conf")" "$before_conf" "--configure --dry-run leaves the config untouched"

# The heads-up note (finding: configure.sh's prompts chaining after the
# single confirm() shouldn't be a silent surprise) shows up whenever a real
# install would trigger it, including for the already-installed+--configure
# path above and for a bare first install.
home="$(tmp_home)"
run_setup "$home" /usr/bin/fish --dry-run
assert_contains "$out" "will also run ./configure.sh" "first-install dry-run previews the chained configure.sh step"

echo "== runtime argument forwarding through the real installed hooks =="

if command -v fish >/dev/null 2>&1; then
    home="$(tmp_home)"
    HOME="$home" SHELL=/usr/bin/fish bash -c "echo y | '$SETUP' --force --shell=fish --framework=claude" >/dev/null 2>&1
    conf="$home/.config/reed/reed.conf"
    hook="$home/.config/fish/functions/fish_command_not_found.fish"
    # PATH is set from inside the -c script, after fish has already loaded
    # its own config.fish/fish_user_paths (which can otherwise prepend a
    # *real* claude ahead of our stub) — an env-var PATH passed at process
    # launch isn't enough to guarantee that ordering.
    captured=$(fish -c "
        set -x HOME '$home'
        set -x REED_CONFIG_FILE '$conf'
        set -x PATH '$FAKE_BIN_ROOT' /usr/bin /bin
        source '$hook'
        fish_command_not_found not-a-real-cmd --flag 'with space'
    " 2>&1)
    assert_contains "$captured" 'ARG<not-a-real-cmd --flag with space>' "fish: full miss line, including a multi-word arg, forwarded as one prompt"
else
    skip "fish runtime forwarding test (fish not installed)"
fi

home="$(tmp_home)"
HOME="$home" SHELL=/usr/bin/bash bash -c "echo y | '$SETUP' --force --shell=bash --framework=copilot" >/dev/null 2>&1
conf="$home/.config/reed/reed.conf"
captured=$(PATH="$SAFE_PATH:$PATH" bash -c "
    export HOME='$home'
    export REED_CONFIG_FILE='$conf'
    source '$home/.bashrc'
    command_not_found_handle not-a-real-cmd --flag 'with space'
")
assert_contains "$captured" 'ARG<not-a-real-cmd --flag with space>' "bash: full miss line forwarded as one prompt"

if command -v zsh >/dev/null 2>&1; then
    home="$(tmp_home)"
    HOME="$home" SHELL=/usr/bin/zsh bash -c "echo y | '$SETUP' --force --shell=zsh --framework=opencode" >/dev/null 2>&1
    conf="$home/.config/reed/reed.conf"
    captured=$(PATH="$SAFE_PATH:$PATH" zsh -c "
        export HOME='$home'
        export REED_CONFIG_FILE='$conf'
        source '$home/.zshrc'
        command_not_found_handler not-a-real-cmd --flag 'with space'
    ")
    assert_contains "$captured" 'ARG<run>' "zsh: opencode invoked with its run subcommand"
    assert_contains "$captured" 'ARG<not-a-real-cmd --flag with space>' "zsh: full miss line forwarded as one prompt"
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
assert_not_contains "$out" "Would currently select" "gate: install preview never runs after a failed gate"

home="$(tmp_home)"
out=$(REED_TESTS_SCRIPT="$fake_pass" HOME="$home" SHELL=/usr/bin/fish "$SETUP" --shell=fish --dry-run 2>&1); rc=$?
assert_contains "$out" "Pre-flight tests passed" "gate: success message shown"
assert_contains "$out" "Would currently select" "gate: install preview runs after a passing gate"
assert_eq "$rc" "0" "gate: exits 0 when pre-flight tests pass"

home="$(tmp_home)"
out=$(REED_TESTS_SCRIPT="$fake_fail" HOME="$home" SHELL=/usr/bin/fish "$SETUP" --shell=fish --dry-run --force 2>&1); rc=$?
assert_contains "$out" "Skipping pre-flight tests (--force)" "gate: --force announces the skip"
assert_not_contains "$out" "fake suite" "gate: --force never invokes the pre-flight suite at all"
assert_contains "$out" "Would currently select" "gate: --force + --dry-run still previews normally"
assert_eq "$rc" "0" "gate: --force + --dry-run exits 0 even though the (skipped) suite would fail"

home="$(tmp_home)"
out=$(REED_TESTS_SCRIPT="$(tmp_home)/does-not-exist.sh" HOME="$home" SHELL=/usr/bin/fish "$SETUP" --shell=fish --dry-run 2>&1); rc=$?
assert_contains "$out" "test suite not found" "gate: missing tests script warns instead of failing"
assert_contains "$out" "Would currently select" "gate: missing tests script does not block install preview"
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
assert_not_contains "$out" "Would currently select" "--test: never proceeds to an install preview"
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
