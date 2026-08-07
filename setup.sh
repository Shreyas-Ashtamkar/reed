#!/usr/bin/env bash
#
# reed installer — hooks `claude -p` into your shell's command-not-found handler.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
VERSION="$(cat "$SCRIPT_DIR/VERSION" 2>/dev/null || echo unknown)"
MARK_BEGIN="# >>> reed >>>"
MARK_END="# <<< reed <<<"

# Commands claude is never allowed to auto-run — always requires explicit
# confirmation from the user, regardless of --permission-mode auto.
NUKE_TOOLS="Bash(rm -rf*) Bash(rm -fr*) Bash(dd*) Bash(mkfs*) Bash(shutdown*) Bash(reboot*) Bash(poweroff*) Bash(halt*) Bash(git push --force*) Bash(git push -f*)"

FISH_FUNC="$HOME/.config/fish/functions/fish_command_not_found.fish"
ZSHRC="$HOME/.zshrc"
BASHRC="$HOME/.bashrc"

usage() {
    cat <<EOF
reed setup — install the claude-on-command-not-found hook into your shell

Usage: ./setup.sh [OPTION]

Options:
  --dry-run     Show what would change, without changing anything
  --uninstall   Remove the reed hook from your shell config
  --version     Print the reed version
  --help        Show this help text

With no options, installs the hook into whichever shell \$SHELL points to
(fish, zsh, or bash), after a single confirmation.
EOF
}

detect_shell() {
    basename "${SHELL:-}"
}

fish_block() {
    cat <<EOF
function fish_command_not_found
    claude -p --permission-mode auto --disallowedTools "$NUKE_TOOLS" -- "\$argv"
end
EOF
}

rc_block() {
    cat <<EOF
$MARK_BEGIN
command_not_found_handle() {
    claude -p --permission-mode auto --disallowedTools "$NUKE_TOOLS" -- "\$*"
}
$MARK_END
EOF
}

zsh_block() {
    cat <<EOF
$MARK_BEGIN
command_not_found_handler() {
    claude -p --permission-mode auto --disallowedTools "$NUKE_TOOLS" -- "\$*"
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

install_fish() {
    if [[ -f "$FISH_FUNC" ]] && grep -q "claude -p" "$FISH_FUNC" 2>/dev/null; then
        echo "reed is already installed for fish ($FISH_FUNC)."
        exit 0
    fi
    echo "Will create: $FISH_FUNC"
    echo "---"
    fish_block
    echo "---"
    [[ "$DRY_RUN" == 1 ]] && exit 0
    confirm "Install this hook?" || { echo "Aborted."; exit 1; }
    mkdir -p "$(dirname "$FISH_FUNC")"
    fish_block > "$FISH_FUNC"
    echo "Installed. Restart fish or run: source $FISH_FUNC"
}

install_rc() {
    local rc="$1" block_fn="$2"
    if [[ -f "$rc" ]] && grep -qF "$MARK_BEGIN" "$rc" 2>/dev/null; then
        echo "reed is already installed in $rc."
        exit 0
    fi
    echo "Will append to: $rc"
    echo "---"
    "$block_fn"
    echo "---"
    [[ "$DRY_RUN" == 1 ]] && exit 0
    confirm "Install this hook?" || { echo "Aborted."; exit 1; }
    printf '\n' >> "$rc"
    "$block_fn" >> "$rc"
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

for arg in "$@"; do
    case "$arg" in
        --help) usage; exit 0 ;;
        --version) echo "reed $VERSION"; exit 0 ;;
        --dry-run) DRY_RUN=1 ;;
        --uninstall) ACTION="uninstall" ;;
        *) echo "Unknown option: $arg" >&2; usage >&2; exit 1 ;;
    esac
done

if ! command -v claude >/dev/null 2>&1; then
    echo "Warning: 'claude' CLI not found on PATH. Install Claude Code first: https://claude.com/product/claude-code" >&2
fi

shell_name="$(detect_shell)"

case "$shell_name" in
    fish)
        [[ "$ACTION" == "install" ]] && install_fish || uninstall_fish
        ;;
    zsh)
        [[ "$ACTION" == "install" ]] && install_rc "$ZSHRC" zsh_block || uninstall_rc "$ZSHRC"
        ;;
    bash)
        [[ "$ACTION" == "install" ]] && install_rc "$BASHRC" rc_block || uninstall_rc "$BASHRC"
        ;;
    *)
        echo "Unsupported or undetected shell: '${shell_name:-unknown}' (\$SHELL=${SHELL:-unset})" >&2
        echo "reed supports fish, zsh, and bash." >&2
        exit 1
        ;;
esac
