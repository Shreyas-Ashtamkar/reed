#!/usr/bin/env bash
#
# reed installer — hooks an AI CLI into your shell's command-not-found handler.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
VERSION="$(cat "$SCRIPT_DIR/VERSION" 2>/dev/null || echo unknown)"
MARK_BEGIN="# >>> reed >>>"
MARK_END="# <<< reed <<<"

CONFIG_FILE="$HOME/.config/reed/reed.conf"

# Overridable so the test suite can point this at a stub script when testing
# the pre-flight gate itself, without recursively re-running the real suite.
TESTS_SCRIPT="${REED_TESTS_SCRIPT:-$SCRIPT_DIR/tests/run.sh}"

# Supported AI frameworks, in default selection priority (used when nothing
# is configured and more than one is found on PATH).
SUPPORTED_FRAMEWORKS=(claude copilot opencode)

SUPPORTED_SHELLS=(fish zsh bash)

# Commands never allowed to auto-run — always requires explicit confirmation
# from the user, regardless of the framework's "auto-approve" mode. Extend
# this list, not the per-framework formatting below.
NUKE_CMDS=("rm -rf" "rm -fr" "dd" "mkfs" "shutdown" "reboot" "poweroff" "halt" "git push --force" "git push -f")

# Short context appended to whichever framework supports an inline system
# prompt via a CLI flag. Not every framework does (see invoke_line) — only
# add here, never widen this to a general prompt-editing feature.
SYSTEM_PROMPT="You are reed, an AI agent invoked automatically when a shell command isn't found. Answer or act directly and concisely, as if replying inside a terminal. Prefer running the intended command over long explanations. You have full tool access; use it autonomously unless an action is destructive or irreversible."

FISH_FUNC="$HOME/.config/fish/functions/fish_command_not_found.fish"
ZSHRC="$HOME/.zshrc"
BASHRC="$HOME/.bashrc"

usage() {
    cat <<EOF
reed setup — install an AI-on-command-not-found hook into your shell

Usage: ./setup.sh [OPTION]

Options:
  --framework=NAME   Use this framework instead of auto-detecting/configured
                      (one of: ${SUPPORTED_FRAMEWORKS[*]})
  --shell=NAME        Install for this shell instead of auto-detecting
                      (one of: ${SUPPORTED_SHELLS[*]})
  --list-frameworks   Show supported frameworks and which are installed
  --dry-run           Show what would change, without changing anything
  --uninstall         Remove the reed hook from your shell config
  --force             Skip the pre-flight test suite (combine freely with
                      --dry-run)
  --test, --check     Just run the pre-flight test suite and exit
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

Any other --flag not listed above is passed through verbatim and baked into
the generated hook's CLI invocation, e.g.:

  ./setup.sh --framework=copilot --deny-tool='shell(curl:*)'

Framework selection, in order of precedence:
  1. --framework=NAME on the command line
  2. FRAMEWORK=NAME in $CONFIG_FILE
  3. auto-detected: the first of (${SUPPORTED_FRAMEWORKS[*]}) found on \$PATH
  4. claude, as a last-resort default

See $CONFIG_FILE.example (created on first install) to persist a choice.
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
}

configured_framework() {
    [[ -f "$CONFIG_FILE" ]] || return 0
    # shellcheck disable=SC1090
    source "$CONFIG_FILE"
    [[ -n "${FRAMEWORK:-}" ]] && echo "$FRAMEWORK"
    return 0
}

select_framework() {
    if [[ -n "$FRAMEWORK_OVERRIDE" ]]; then
        echo "$FRAMEWORK_OVERRIDE"
        return
    fi
    local configured
    configured="$(configured_framework)"
    if [[ -n "$configured" ]]; then
        echo "$configured"
        return
    fi
    local fw
    for fw in "${SUPPORTED_FRAMEWORKS[@]}"; do
        command -v "$fw" >/dev/null 2>&1 && { echo "$fw"; return; }
    done
    echo "claude"
}

is_supported_framework() {
    local fw="$1" supported
    for supported in "${SUPPORTED_FRAMEWORKS[@]}"; do
        [[ "$fw" == "$supported" ]] && return 0
    done
    return 1
}

# --- per-framework tool-denylist formatting -------------------------------

nuke_list_claude() {
    local out=() cmd
    for cmd in "${NUKE_CMDS[@]}"; do
        out+=("Bash($cmd*)")
    done
    echo "${out[*]}"
}

nuke_list_copilot() {
    local out=() cmd
    for cmd in "${NUKE_CMDS[@]}"; do
        out+=("--deny-tool='shell($cmd:*)'")
    done
    echo "${out[*]}"
}

# --- per-framework invocation line -----------------------------------------
# Emits the literal command line the shell hook runs. args_expr is the
# shell-specific expression for "all args as one string" (fish: $argv,
# bash/zsh: $*), passed through verbatim so callers control its own quoting.
# extra is a pre-formatted, space-led string of double-quoted tokens (see
# extra_args_str()) — any --flags the user passed to setup.sh that aren't
# reed's own options, baked verbatim into the generated hook.

invoke_line() {
    local fw="$1" args_expr="$2" extra="$3"
    case "$fw" in
        claude)
            printf 'claude -p --permission-mode auto --disallowedTools "%s" --append-system-prompt "%s"%s -- "%s"' "$(nuke_list_claude)" "$SYSTEM_PROMPT" "$extra" "$args_expr"
            ;;
        copilot)
            printf 'copilot -p "%s" --allow-all-tools %s%s' "$args_expr" "$(nuke_list_copilot)" "$extra"
            ;;
        opencode)
            printf 'opencode run --auto%s "%s"' "$extra" "$args_expr"
            ;;
        *)
            echo "Unsupported framework: $fw" >&2
            exit 1
            ;;
    esac
}

# Renders EXTRA_ARGS (any --flags on the setup.sh command line that aren't
# reed's own options) as a space-led string of double-quoted tokens, ready
# to splice into invoke_line's printf output. Empty string if there are none.

extra_args_str() {
    local out="" a
    for a in "${EXTRA_ARGS[@]}"; do
        out+=" \"$a\""
    done
    echo "$out"
}

framework_caveat() {
    local fw="$1"
    case "$fw" in
        copilot)
            cat <<EOF
Note: copilot has no CLI flag for an inline system prompt, so reed's
"you're a shell fallback agent" context isn't applied for it (only claude
supports this today).
EOF
            ;;
        opencode)
            cat <<EOF
Note: opencode's tool denylist is configured in its own config file, not via
CLI flags, so reed cannot enforce the nuke-tools denylist for it the way it
does for claude/copilot. Consider hardening the "permission.bash" rules in
your opencode config: https://opencode.ai/docs/permissions/
Also note: opencode has no CLI flag for an inline system prompt either, so
reed's "you're a shell fallback agent" context isn't applied for it (only
claude supports this today).
EOF
            ;;
    esac
}

fish_block() {
    local fw="$1"
    cat <<EOF
# reed hook (framework: $fw)
function fish_command_not_found
    $(invoke_line "$fw" '$argv' "$(extra_args_str)")
end
EOF
}

rc_block() {
    local fw="$1"
    cat <<EOF
$MARK_BEGIN
# framework: $fw
command_not_found_handle() {
    $(invoke_line "$fw" '$*' "$(extra_args_str)")
}
$MARK_END
EOF
}

zsh_block() {
    local fw="$1"
    cat <<EOF
$MARK_BEGIN
# framework: $fw
command_not_found_handler() {
    $(invoke_line "$fw" '$*' "$(extra_args_str)")
}
$MARK_END
EOF
}

confirm() {
    read -r -p "$1 [y/N] " reply
    case "$reply" in
        [yY]|[yY][eE][sS]) return 0 ;;
        *) return 1 ;;
    esac
}

write_config_example() {
    local dir example
    dir="$(dirname "$CONFIG_FILE")"
    example="$CONFIG_FILE.example"
    [[ -f "$example" ]] && return 0
    mkdir -p "$dir"
    cat > "$example" <<EOF
# reed configuration
# Copy this file to reed.conf (or edit reed.conf directly) to pin which AI
# framework the installed hook uses.
#
# Supported: ${SUPPORTED_FRAMEWORKS[*]}
# If unset, reed auto-detects the first one found on \$PATH.
#FRAMEWORK=claude
EOF
}

install_fish() {
    local fw="$1"
    if [[ -f "$FISH_FUNC" ]] && grep -q "^# reed hook" "$FISH_FUNC" 2>/dev/null; then
        echo "reed is already installed for fish ($FISH_FUNC)."
        echo "To switch frameworks, run --uninstall first, then reinstall with --framework=NAME."
        exit 0
    fi
    echo "Using framework: $fw"
    framework_caveat "$fw"
    echo "Will create: $FISH_FUNC"
    echo "---"
    fish_block "$fw"
    echo "---"
    [[ "$DRY_RUN" == 1 ]] && exit 0
    confirm "Install this hook?" || { echo "Aborted."; exit 1; }
    mkdir -p "$(dirname "$FISH_FUNC")"
    fish_block "$fw" > "$FISH_FUNC"
    write_config_example
    echo "Installed. Restart fish or run: source $FISH_FUNC"
}

install_rc() {
    local rc="$1" block_fn="$2" fw="$3"
    if [[ -f "$rc" ]] && grep -qF "$MARK_BEGIN" "$rc" 2>/dev/null; then
        echo "reed is already installed in $rc."
        echo "To switch frameworks, run --uninstall first, then reinstall with --framework=NAME."
        exit 0
    fi
    echo "Using framework: $fw"
    framework_caveat "$fw"
    echo "Will append to: $rc"
    echo "---"
    "$block_fn" "$fw"
    echo "---"
    [[ "$DRY_RUN" == 1 ]] && exit 0
    confirm "Install this hook?" || { echo "Aborted."; exit 1; }
    printf '\n' >> "$rc"
    "$block_fn" "$fw" >> "$rc"
    write_config_example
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
            echo "Would select: $(select_framework)"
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
    echo "Passing through to the underlying CLI: ${EXTRA_ARGS[*]}"
fi

if [[ -n "$FRAMEWORK_OVERRIDE" ]] && ! is_supported_framework "$FRAMEWORK_OVERRIDE"; then
    echo "Unsupported framework: $FRAMEWORK_OVERRIDE (supported: ${SUPPORTED_FRAMEWORKS[*]})" >&2
    exit 1
fi

framework="$(select_framework)"
if ! is_supported_framework "$framework"; then
    echo "Unsupported framework in $CONFIG_FILE: $framework (supported: ${SUPPORTED_FRAMEWORKS[*]})" >&2
    exit 1
fi

if ! command -v "$framework" >/dev/null 2>&1; then
    echo "Warning: '$framework' CLI not found on PATH." >&2
    case "$framework" in
        claude) echo "  Install Claude Code: https://claude.com/product/claude-code" >&2 ;;
        copilot) echo "  Install GitHub Copilot CLI: https://docs.github.com/en/copilot/how-tos/copilot-cli/set-up-copilot-cli" >&2 ;;
        opencode) echo "  Install opencode: https://opencode.ai" >&2 ;;
    esac
fi

shell_name="$(detect_shell)"

case "$shell_name" in
    fish)
        [[ "$ACTION" == "install" ]] && install_fish "$framework" || uninstall_fish
        ;;
    zsh)
        [[ "$ACTION" == "install" ]] && install_rc "$ZSHRC" zsh_block "$framework" || uninstall_rc "$ZSHRC"
        ;;
    bash)
        [[ "$ACTION" == "install" ]] && install_rc "$BASHRC" rc_block "$framework" || uninstall_rc "$BASHRC"
        ;;
    *)
        echo "Unsupported or undetected shell: '${shell_name:-unknown}' (\$SHELL=${SHELL:-unset})" >&2
        echo "reed supports fish, zsh, and bash. If detection got this wrong, override with --shell=NAME." >&2
        exit 1
        ;;
esac

