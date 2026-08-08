#!/usr/bin/env bash
#
# reed installer — hooks an AI CLI into your shell's command-not-found handler.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
VERSION="$(cat "$SCRIPT_DIR/VERSION" 2>/dev/null || echo unknown)"
MARK_BEGIN="# >>> reed >>>"
MARK_END="# <<< reed <<<"

CONFIG_FILE="$HOME/.config/reed/reed.conf"
RUNNER_DEST="$HOME/.config/reed/runner.sh"

# Overridable so the test suite can point this at a stub script when testing
# the pre-flight gate itself, without recursively re-running the real suite.
TESTS_SCRIPT="${REED_TESTS_SCRIPT:-$SCRIPT_DIR/tests/run.sh}"

# Supported AI frameworks, in default selection priority (used when nothing
# is configured and more than one is found on PATH). Kept in sync with
# runner.sh's own copy — runner.sh does the actual runtime resolution, this
# copy is only for setup.sh's own validation/help/--list-frameworks output.
SUPPORTED_FRAMEWORKS=(claude copilot opencode)

# Supported shells are whatever templates exist in hooks/ — dropping a new
# file there (plus the install/uninstall wiring for its target path, since
# fish/zsh/bash each have a different install mechanism) is how a shell gets
# added, rather than editing a hardcoded list.
SUPPORTED_SHELLS=()
for _f in "$SCRIPT_DIR"/hooks/*; do
    [[ -f "$_f" ]] && SUPPORTED_SHELLS+=("$(basename "$_f")")
done
unset _f

FISH_FUNC="$HOME/.config/fish/functions/fish_command_not_found.fish"
ZSHRC="$HOME/.zshrc"
BASHRC="$HOME/.bashrc"

usage() {
    cat <<EOF
reed setup — install an AI-on-command-not-found hook into your shell

Usage: ./setup.sh [OPTION]

Options:
  --framework=NAME   Set this as the primary framework in $CONFIG_FILE
                      (one of: ${SUPPORTED_FRAMEWORKS[*]})
  --shell=NAME        Install for this shell instead of auto-detecting
                      (one of: ${SUPPORTED_SHELLS[*]})
  --list-frameworks   Show supported frameworks, which are installed, and
                      which would be selected right now
  --dry-run           Show what would change, without changing anything
  --uninstall         Remove the reed hook from your shell config
  --force             Skip the pre-flight test suite (combine freely with
                      --dry-run)
  --test, --check     Just run the pre-flight test suite and exit
  --configure         Run ./configure.sh now, even if $CONFIG_FILE
                      already exists (normally it only runs on first install)
  --version           Print the reed version
  --help              Show this help text

With no options, installs the hook into whichever shell is actually running
this script — detected from the parent process, not just \$SHELL (which is
your login default and can be stale, e.g. if you run fish interactively but
never ran chsh). Falls back to \$SHELL if that detection isn't possible.

Before installing (--dry-run included), reed runs its own test suite
(tests/run.sh) and refuses to proceed if it fails, so a broken checkout
can't silently install a broken hook. Pass --force to skip this.
--uninstall never runs the test suite — removing the hook is low-risk and
shouldn't be blocked by an unrelated test failure.

The installed hook is a static one-line trampoline that forwards every miss
to ~/.config/reed/runner.sh, which re-reads $CONFIG_FILE on every
call. That means changing framework, model, or any other option is just an
edit to that file — no reinstall needed, and switching frameworks no longer
requires --uninstall first. If $CONFIG_FILE doesn't exist yet, this
installer runs ./configure.sh for you to create it (interactively, if your
terminal is a TTY; with defaults otherwise).

Any other --flag not listed above is folded into EXTRA_FLAGS in
$CONFIG_FILE — raw flags/args the hook inserts before the prompt on every
invocation, e.g.:

  ./setup.sh --framework=copilot --effort=high

Primary framework resolution (done at *call time* by runner.sh, not here):
  1. FRAMEWORK=NAME in $CONFIG_FILE, if set and available
  2. auto-detected: the first of (${SUPPORTED_FRAMEWORKS[*]}) found on \$PATH
  3. FALLBACK_FRAMEWORK=NAME in $CONFIG_FILE, if the above is unavailable
  4. otherwise, reed steps aside and your shell's normal "command not
     found" happens

See ./configure.sh (or $CONFIG_FILE directly) for the full set of options:
model, extra flags, auto-approve, confirm-before-run, timeout, logging,
system-prompt/denylist extensions, and commands to never intercept.
EOF
}

# Detects the shell actually running this install, not the user's login
# default: $SHELL is only set once at login and drifts from reality whenever
# someone launches a different shell interactively (e.g. $SHELL says bash
# because chsh was never run, but they've been living in fish for years).
# Precedence: --shell=NAME override > the parent process (the shell that
# invoked ./setup.sh, via `ps`) > $SHELL as a last-resort fallback for
# contexts where the parent isn't a real interactive shell (cron, CI) or ps
# is unavailable.
detect_shell() {
    if [[ -n "$SHELL_OVERRIDE" ]]; then
        echo "$SHELL_OVERRIDE"
        return
    fi
    if command -v ps >/dev/null 2>&1; then
        local ppid_comm
        ppid_comm="$(ps -p "$PPID" -o comm= 2>/dev/null | tr -d '[:space:]')"
        ppid_comm="$(basename -- "$ppid_comm" 2>/dev/null)"
        ppid_comm="${ppid_comm#-}" # login shells report as "-fish", "-zsh", etc.
        local s
        for s in "${SUPPORTED_SHELLS[@]}"; do
            if [[ "$ppid_comm" == "$s" ]]; then
                echo "$s"
                return
            fi
        done
    fi
    basename "${SHELL:-}"
}

run_preflight_tests() {
    if [[ ! -f "$TESTS_SCRIPT" ]]; then
        echo "Warning: test suite not found at $TESTS_SCRIPT; skipping pre-flight checks." >&2
        return 0
    fi
    echo "Running pre-flight tests (use --force to skip)..."
    if bash "$TESTS_SCRIPT"; then
        echo "Pre-flight tests passed."
        return 0
    fi
    return 1
}

available_frameworks() {
    local fw
    for fw in "${SUPPORTED_FRAMEWORKS[@]}"; do
        command -v "$fw" >/dev/null 2>&1 && echo "$fw"
    done
    true # see would_select's comment: a bare `cmd && echo` as the last thing
         # a for-loop does makes the loop's (and thus the function's) own
         # exit status 1 whenever the *last* iteration's command fails —
         # here, whenever the last-priority framework (opencode) isn't
         # installed. Since this is called as `installed="$(available_frameworks)"`,
         # that would silently abort --list-frameworks under set -e.
}

is_supported_framework() {
    local fw="$1" supported
    for supported in "${SUPPORTED_FRAMEWORKS[@]}"; do
        [[ "$fw" == "$supported" ]] && return 0
    done
    return 1
}

# What runner.sh would resolve to *right now*, given the current config and
# PATH — delegates to the real resolution logic in runner.sh (via
# REED_RESOLVE_ONLY) rather than re-implementing it here, so this can never
# drift out of sync with what actually runs at call time. Empty output means
# reed would step aside entirely (no primary or fallback available).
#
# Optional $1 previews as if FRAMEWORK were set to that value instead of
# whatever's on disk — used for --framework=NAME, which isn't written to
# $CONFIG_FILE until a real (non-dry-run) install. Still fallback-aware
# (splices into a copy of the real config rather than a bare FRAMEWORK=only
# file), so e.g. --framework=copilot with copilot absent but a configured,
# available FALLBACK_FRAMEWORK correctly previews the fallback, not "none".
would_select() {
    local override="${1:-}" conf="$CONFIG_FILE" tmp=""
    if [[ -n "$override" ]]; then
        tmp="$(mktemp)"
        [[ -f "$CONFIG_FILE" ]] && grep -v '^FRAMEWORK=' "$CONFIG_FILE" > "$tmp" 2>/dev/null
        printf 'FRAMEWORK=%s\n' "$(dquote "$override")" >> "$tmp"
        conf="$tmp"
    fi
    REED_CONFIG_FILE="$conf" REED_RESOLVE_ONLY=1 bash "$SCRIPT_DIR/runner.sh" 2>/dev/null || true
    [[ -n "$tmp" ]] && rm -f "$tmp"
    true # see runner.sh's build_cmd for why: under set -e, a plain
         # `var=$(fn)` assignment aborts the script if fn's own last
         # statement was a false `[[ ]] && ...` (the common case here, when
         # $tmp is empty) — this trailing `true` makes the function's return
         # status always 0 regardless of which branch it took.
}

# copilot/opencode caveats the old per-framework invocation used to print
# (before framework selection moved into runner.sh) — reintroduced here,
# unconditionally rather than gated on any TTY check, so scripted/CI
# installs see them too, not just interactive ones. $1 is the resolved
# framework (would_select's output); no-op for claude or an empty/unknown
# value.
framework_caveat() {
    case "$1" in
        copilot)
            cat <<EOF
Note: copilot has no CLI flag for an inline system prompt, so reed's
built-in "you're a shell fallback agent" context (and SYSTEM_PROMPT_EXTRA)
isn't applied for it — only claude supports this.
EOF
            ;;
        opencode)
            cat <<EOF
Note: opencode's tool-permission denylist is configured in its own config
file, not CLI flags, so reed cannot enforce NUKE_CMDS/NUKE_CMDS_EXTRA for it
the way it does for claude/copilot — harden the "permission.bash" rules in
your opencode config: https://opencode.ai/docs/permissions/
Also note: opencode has no CLI flag for an inline system prompt either, so
SYSTEM_PROMPT_EXTRA isn't applied for it — only claude supports this.
EOF
            ;;
    esac
}

# Escapes a value for safe embedding inside a double-quoted shell assignment
# (backslash, ", `, $ — the characters double-quoting itself doesn't
# neutralize) and wraps it in quotes. Used everywhere reed.conf is written,
# by this script and by configure.sh, because reed.conf is `source`d
# directly by runner.sh: an unescaped value containing e.g. `$(...)` would
# be executed, not treated as text, the next time a command misses.
dquote() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//\$/\\\$}"
    s="${s//\`/\\\`}"
    printf '"%s"' "$s"
}

# Merges a KEY=value into $CONFIG_FILE, creating the file (via configure.sh
# defaults) first if it doesn't exist. Used for --framework=NAME and for
# folding unrecognized setup.sh flags into EXTRA_FLAGS — both used to be
# baked into the generated hook; now they're just config, so the hook itself
# never needs to change.
#
# Rewrites the file line-by-line in bash rather than using sed for the
# update-existing-key case: sed's replacement text treats `&` (whole match)
# and `\` specially and `|` breaks the `s|||` delimiter, so a value
# containing any of those either silently corrupted the file or crashed the
# install under set -euo pipefail. Plain string comparison sidesteps all of
# that.
set_config_value() {
    local key="$1" value="$2" quoted line found=0 tmp
    quoted="$(dquote "$value")"
    tmp="$(mktemp "${CONFIG_FILE}.XXXXXX")"
    if [[ -f "$CONFIG_FILE" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            if [[ "$line" == "${key}="* ]]; then
                printf '%s=%s\n' "$key" "$quoted" >> "$tmp"
                found=1
            else
                printf '%s\n' "$line" >> "$tmp"
            fi
        done < "$CONFIG_FILE"
    fi
    [[ "$found" != 1 ]] && printf '%s=%s\n' "$key" "$quoted" >> "$tmp"
    mv "$tmp" "$CONFIG_FILE"
}

# Ensures $CONFIG_FILE exists (running ./configure.sh if not — interactively
# if stdin is a TTY, with defaults otherwise), then applies any
# --framework=NAME / passthrough-flag overrides from this invocation on top
# of it. Only called on a real (non-dry-run) install, right before writing
# the hook, so --dry-run never touches disk.
ensure_config() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        if [[ -f "$SCRIPT_DIR/configure.sh" ]]; then
            echo "No config found; running ./configure.sh to create $CONFIG_FILE ..."
            REED_CONFIG_FILE="$CONFIG_FILE" bash "$SCRIPT_DIR/configure.sh"
        else
            echo "Warning: configure.sh not found; writing $CONFIG_FILE with built-in defaults." >&2
            mkdir -p "$(dirname "$CONFIG_FILE")"
            printf 'FRAMEWORK=%s\nFALLBACK_FRAMEWORK=%s\n' "$(dquote "")" "$(dquote "")" > "$CONFIG_FILE"
        fi
    elif [[ "$RECONFIGURE" == 1 ]]; then
        REED_CONFIG_FILE="$CONFIG_FILE" bash "$SCRIPT_DIR/configure.sh" --force
    fi
    [[ -n "$FRAMEWORK_OVERRIDE" ]] && set_config_value FRAMEWORK "$FRAMEWORK_OVERRIDE"
    if [[ "${#EXTRA_ARGS[@]}" -gt 0 ]]; then
        set_config_value EXTRA_FLAGS "${EXTRA_ARGS[*]}"
    fi
}

install_runner() {
    mkdir -p "$(dirname "$RUNNER_DEST")"
    cp "$SCRIPT_DIR/runner.sh" "$RUNNER_DEST"
    chmod +x "$RUNNER_DEST"
}

confirm() {
    read -r -p "$1 [y/N] " reply
    case "$reply" in
        [yY]|[yY][eE][sS]) return 0 ;;
        *) return 1 ;;
    esac
}

# Handles the "hook already installed" branch for both install_fish and
# install_rc, including --configure. Previously --configure on an
# already-installed shell just printed a "...or rerun with --configure"
# hint and exited — RECONFIGURE is only ever consumed by ensure_config(),
# which was never reached from this branch, so the flag silently did
# nothing here.
already_installed() {
    local location="$1"
    echo "reed is already installed $location."
    if [[ "$RECONFIGURE" == 1 ]]; then
        if [[ "$DRY_RUN" == 1 ]]; then
            echo "Would reconfigure: $CONFIG_FILE"
        else
            ensure_config
            echo "Reconfigured $CONFIG_FILE."
        fi
    else
        echo "Framework/model/etc. are controlled by $CONFIG_FILE — edit it (or rerun with --configure), no reinstall needed."
    fi
    exit 0
}

install_fish() {
    if [[ -f "$FISH_FUNC" ]] && grep -q "reed/runner.sh" "$FISH_FUNC" 2>/dev/null; then
        already_installed "for fish ($FISH_FUNC)"
    fi
    echo "Will install runner: $RUNNER_DEST"
    echo "Will create: $FISH_FUNC"
    echo "---"
    cat "$SCRIPT_DIR/hooks/fish"
    echo "---"
    echo "Would currently select: ${selected:-(none — reed would step aside)}"
    framework_caveat "$selected"
    if [[ ! -f "$CONFIG_FILE" || "$RECONFIGURE" == 1 ]]; then
        echo "Note: this will also run ./configure.sh to set up $CONFIG_FILE (a few quick questions if your terminal supports it)."
    fi
    [[ "$DRY_RUN" == 1 ]] && exit 0
    confirm "Install this hook?" || { echo "Aborted."; exit 1; }
    ensure_config
    install_runner
    mkdir -p "$(dirname "$FISH_FUNC")"
    cp "$SCRIPT_DIR/hooks/fish" "$FISH_FUNC"
    echo "Installed. Restart fish or run: source $FISH_FUNC"
}

install_rc() {
    local rc="$1" tpl="$2"
    if [[ -f "$rc" ]] && grep -qF "$MARK_BEGIN" "$rc" 2>/dev/null; then
        already_installed "in $rc"
    fi
    echo "Will install runner: $RUNNER_DEST"
    echo "Will append to: $rc"
    echo "---"
    { echo "$MARK_BEGIN"; cat "$SCRIPT_DIR/hooks/$tpl"; echo "$MARK_END"; }
    echo "---"
    echo "Would currently select: ${selected:-(none — reed would step aside)}"
    framework_caveat "$selected"
    if [[ ! -f "$CONFIG_FILE" || "$RECONFIGURE" == 1 ]]; then
        echo "Note: this will also run ./configure.sh to set up $CONFIG_FILE (a few quick questions if your terminal supports it)."
    fi
    [[ "$DRY_RUN" == 1 ]] && exit 0
    confirm "Install this hook?" || { echo "Aborted."; exit 1; }
    ensure_config
    install_runner
    { printf '\n%s\n' "$MARK_BEGIN"; cat "$SCRIPT_DIR/hooks/$tpl"; echo "$MARK_END"; } >> "$rc"
    echo "Installed. Restart your shell or run: source $rc"
}

uninstall_fish() {
    if [[ ! -f "$FISH_FUNC" ]]; then
        echo "Nothing to uninstall (no $FISH_FUNC)."
        exit 0
    fi
    echo "Will remove: $FISH_FUNC"
    [[ "$DRY_RUN" == 1 ]] && exit 0
    confirm "Remove this file?" || { echo "Aborted."; exit 1; }
    rm -f "$FISH_FUNC"
    echo "Uninstalled."
}

uninstall_rc() {
    local rc="$1"
    if [[ ! -f "$rc" ]] || ! grep -qF "$MARK_BEGIN" "$rc" 2>/dev/null; then
        echo "Nothing to uninstall (no reed block in $rc)."
        exit 0
    fi
    echo "Will remove the reed block from: $rc"
    [[ "$DRY_RUN" == 1 ]] && exit 0
    confirm "Remove this block?" || { echo "Aborted."; exit 1; }
    sed -i.bak "/$MARK_BEGIN/,/$MARK_END/d" "$rc"
    rm -f "$rc.bak"
    echo "Uninstalled."
}

DRY_RUN=0
ACTION="install"
# FORCE has exactly one job: skip the pre-flight test gate below and
# proceed regardless of whether the tests would have passed. It must not
# grow into a general "skip other checks" flag (confirm(), idempotency
# checks, framework validation, etc. all stay in effect under --force) — if
# a future change wants to bypass one of those, give it its own flag.
FORCE=0
RECONFIGURE=0
FRAMEWORK_OVERRIDE=""
SHELL_OVERRIDE=""
EXTRA_ARGS=()

for arg in "$@"; do
    case "$arg" in
        --help) usage; exit 0 ;;
        --version) echo "reed $VERSION"; exit 0 ;;
        --dry-run) DRY_RUN=1 ;;
        --uninstall) ACTION="uninstall" ;;
        --force) FORCE=1 ;;
        --configure) RECONFIGURE=1 ;;
        --test|--check) run_preflight_tests; exit $? ;;
        --shell=*) SHELL_OVERRIDE="${arg#--shell=}" ;;
        --framework=*) FRAMEWORK_OVERRIDE="${arg#--framework=}" ;;
        --list-frameworks)
            echo "Supported frameworks: ${SUPPORTED_FRAMEWORKS[*]}"
            echo "Installed on this system:"
            installed="$(available_frameworks)"
            if [[ -n "$installed" ]]; then
                echo "$installed" | sed 's/^/  - /'
            else
                echo "  (none found on \$PATH)"
            fi
            selected="$(would_select "$FRAMEWORK_OVERRIDE")"
            echo "Would select: ${selected:-(none — reed would step aside)}"
            exit 0
            ;;
        --*) EXTRA_ARGS+=("$arg") ;;
        *) echo "Unknown option: $arg" >&2; usage >&2; exit 1 ;;
    esac
done

# The only place $FORCE is read. Under --force the tests are never invoked
# at all (cheaper than running them and discarding a failure, and equally
# valid per the flag's contract above) — everything after this block runs
# exactly as it would without --force. Only gates installs (dry-run
# included) — --uninstall is a low-risk removal and shouldn't be blocked by
# an unrelated test failure.
if [[ "$ACTION" == "install" ]]; then
    if [[ "$FORCE" == 1 ]]; then
        echo "Skipping pre-flight tests (--force)."
    elif ! run_preflight_tests; then
        echo "Pre-flight tests failed. Aborting. Pass --force to skip this check." >&2
        exit 1
    fi
fi

if [[ "${#EXTRA_ARGS[@]}" -gt 0 ]]; then
    echo "Will fold into EXTRA_FLAGS in $CONFIG_FILE: ${EXTRA_ARGS[*]}"
fi

if [[ -n "$FRAMEWORK_OVERRIDE" ]] && ! is_supported_framework "$FRAMEWORK_OVERRIDE"; then
    echo "Unsupported framework: $FRAMEWORK_OVERRIDE (supported: ${SUPPORTED_FRAMEWORKS[*]})" >&2
    exit 1
fi

# Preview-only: what runner.sh would resolve to right now. Reflects
# --framework=NAME too (even though it isn't written to $CONFIG_FILE until a
# real, non-dry-run install) via would_select's override param — otherwise
# an override naming a framework that isn't actually installed would show
# whatever the *old* on-disk config resolves to and never warn about it.
selected="$(would_select "$FRAMEWORK_OVERRIDE")"
if [[ "$ACTION" == "install" && -z "$selected" ]]; then
    if [[ -n "$FRAMEWORK_OVERRIDE" ]]; then
        echo "Warning: '$FRAMEWORK_OVERRIDE' CLI not found on PATH, and no available FALLBACK_FRAMEWORK is configured." >&2
    else
        echo "Warning: no configured/available framework found." >&2
    fi
    echo "  The installed hook would step aside until one is set up. Install one: claude (https://claude.com/product/claude-code), copilot (https://docs.github.com/en/copilot/how-tos/copilot-cli/set-up-copilot-cli), or opencode (https://opencode.ai)" >&2
fi

shell_name="$(detect_shell)"

case "$shell_name" in
    fish)
        [[ "$ACTION" == "install" ]] && install_fish || uninstall_fish
        ;;
    zsh)
        [[ "$ACTION" == "install" ]] && install_rc "$ZSHRC" zsh || uninstall_rc "$ZSHRC"
        ;;
    bash)
        [[ "$ACTION" == "install" ]] && install_rc "$BASHRC" bash || uninstall_rc "$BASHRC"
        ;;
    *)
        echo "Unsupported or undetected shell: '${shell_name:-unknown}' (\$SHELL=${SHELL:-unset})" >&2
        echo "reed supports ${SUPPORTED_SHELLS[*]}. If detection got this wrong, override with --shell=NAME." >&2
        exit 1
        ;;
esac

