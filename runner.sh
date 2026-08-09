#!/usr/bin/env bash
#
# reed runtime dispatcher. Installed verbatim to ~/.config/reed/runner.sh by
# setup.sh and invoked by the shell hook (fish function / zsh or bash
# command_not_found handler) with the full missed command line as args.
#
# Unlike the hook itself, this script re-reads reed.conf on every call, so
# editing reed.conf (framework, model, flags, ...) takes effect immediately —
# no reinstall needed. See ./configure.sh to generate/edit that file.
set -euo pipefail

CONFIG_FILE="${REED_CONFIG_FILE:-$HOME/.config/reed/reed.conf}"

# Keep in sync with SUPPORTED_FRAMEWORKS in setup.sh.
SUPPORTED_FRAMEWORKS=(claude copilot opencode)

# Commands never allowed to auto-run, regardless of AUTO_APPROVE — always
# requires explicit confirmation from the user. Extend via NUKE_CMDS_EXTRA in
# reed.conf, not here.
BASE_NUKE_CMDS=("rm -rf" "rm -fr" "dd" "mkfs" "shutdown" "reboot" "poweroff" "halt" "git push --force" "git push -f")

# Base context appended to whichever framework supports an inline system
# prompt via a CLI flag. Not every framework does (see build_cmd) — extend via
# SYSTEM_PROMPT_EXTRA in reed.conf, not here.
SYSTEM_PROMPT_BASE="You are reed, an AI agent invoked automatically when a shell command isn't found. Answer or act directly and concisely, as if replying inside a terminal. Prefer running the intended command over long explanations. You have full tool access; use it autonomously unless an action is destructive or irreversible."

# --- config, with defaults matching configure.sh's generated file ----------

FRAMEWORK=""
FALLBACK_FRAMEWORK=""
MODEL=""
EXTRA_FLAGS=""
AUTO_APPROVE="yes"
CONFIRM_BEFORE_RUN="no"
QUIET="no"
TIMEOUT=""
LOG_FILE=""
SYSTEM_PROMPT_EXTRA=""
NUKE_CMDS_EXTRA=""
EXCLUDE_CMDS=""

# shellcheck disable=SC1090
[[ -f "$CONFIG_FILE" ]] && source "$CONFIG_FILE"

is_supported_framework() {
    local fw="$1" s
    for s in "${SUPPORTED_FRAMEWORKS[@]}"; do
        [[ "$fw" == "$s" ]] && return 0
    done
    return 1
}

available() {
    is_supported_framework "$1" && command -v "$1" >/dev/null 2>&1
}

# Warns (stderr, once per invocation) if FRAMEWORK/FALLBACK_FRAMEWORK is set
# to something that isn't one of SUPPORTED_FRAMEWORKS — almost always a
# typo. Without this, a misconfigured value just silently behaves as
# "unavailable" (see available()/resolve_framework()) and every miss quietly
# falls through to plain "command not found" with no clue why. Doesn't
# change resolution behavior, only diagnoses it — deliberately scoped to
# name validity, not "is it actually installed" (that's just unavailable,
# not misconfigured, and was never validated even by the old install-time
# check this replaces).
check_framework_config() {
    local key val
    for key in FRAMEWORK FALLBACK_FRAMEWORK; do
        val="${!key}"
        if [[ -n "$val" ]] && ! is_supported_framework "$val"; then
            echo "reed: $key=\"$val\" in $CONFIG_FILE is not a supported framework (${SUPPORTED_FRAMEWORKS[*]}) — ignoring it." >&2
        fi
    done
}

# Primary: the configured FRAMEWORK if set, else the first of
# SUPPORTED_FRAMEWORKS found on PATH (re-evaluated every call, so installing
# a higher-priority framework later self-heals without touching config).
# Only used if actually available; otherwise fall through to
# FALLBACK_FRAMEWORK, then to "not found" — reed never silently picks a
# framework the user didn't configure or install.
resolve_framework() {
    local primary="$FRAMEWORK"
    if [[ -z "$primary" ]]; then
        local fw
        for fw in "${SUPPORTED_FRAMEWORKS[@]}"; do
            if available "$fw"; then
                primary="$fw"
                break
            fi
        done
    fi
    if [[ -n "$primary" ]] && available "$primary"; then
        echo "$primary"
        return 0
    fi
    if [[ -n "$FALLBACK_FRAMEWORK" ]] && available "$FALLBACK_FRAMEWORK"; then
        echo "$FALLBACK_FRAMEWORK"
        return 0
    fi
    return 1
}

# --- per-framework tool-denylist formatting (arrays, not strings — avoids
# the word-splitting bug that a string-based version of this hit before) ----

nuke_list_claude() {
    local out=() cmd
    for cmd in "${BASE_NUKE_CMDS[@]}" $NUKE_CMDS_EXTRA; do
        out+=("Bash($cmd*)")
    done
    local joined
    printf -v joined '%s ' "${out[@]}"
    echo "${joined% }"
}

nuke_list_copilot() {
    local cmd
    for cmd in "${BASE_NUKE_CMDS[@]}" $NUKE_CMDS_EXTRA; do
        echo "--deny-tool=shell($cmd:*)"
    done
}

# --- command construction ---------------------------------------------------
# Builds the argv array for the resolved framework. Verified against each
# CLI's own --help, not assumed: claude (-p/--model/--permission-mode/
# --disallowedTools/--append-system-prompt), copilot (-p/--model/
# --allow-all-tools/--deny-tool), opencode run (-m/--model/--auto).

build_cmd() {
    local fw="$1" prompt="$2"
    cmd=()
    case "$fw" in
        claude)
            cmd=(claude -p)
            [[ "$AUTO_APPROVE" == yes ]] && cmd+=(--permission-mode auto)
            cmd+=(--disallowedTools "$(nuke_list_claude)")
            cmd+=(--append-system-prompt "$SYSTEM_PROMPT_BASE${SYSTEM_PROMPT_EXTRA:+ $SYSTEM_PROMPT_EXTRA}")
            [[ -n "$MODEL" ]] && cmd+=(--model "$MODEL")
            # EXTRA_FLAGS is a raw user-supplied flag string — word-splitting
            # is intentional here, it's how it becomes separate argv tokens.
            # Limitation: a value containing a space (e.g. a path) is NOT
            # preserved as one token — quotes inside EXTRA_FLAGS are not
            # re-interpreted by word-splitting, they become literal
            # characters in the split tokens. Only space-separated *simple*
            # tokens are supported (e.g. "--effort high"); use MODEL for a
            # single value, or a path with no spaces.
            # shellcheck disable=SC2206
            [[ -n "$EXTRA_FLAGS" ]] && cmd+=($EXTRA_FLAGS)
            cmd+=(-- "$prompt")
            ;;
        copilot)
            cmd=(copilot -p "$prompt")
            [[ "$AUTO_APPROVE" == yes ]] && cmd+=(--allow-all-tools)
            local deny
            while IFS= read -r deny; do
                cmd+=("$deny")
            done < <(nuke_list_copilot)
            [[ -n "$MODEL" ]] && cmd+=(--model "$MODEL")
            # shellcheck disable=SC2206
            [[ -n "$EXTRA_FLAGS" ]] && cmd+=($EXTRA_FLAGS)
            ;;
        opencode)
            cmd=(opencode run)
            [[ "$AUTO_APPROVE" == yes ]] && cmd+=(--auto)
            [[ -n "$MODEL" ]] && cmd+=(--model "$MODEL")
            # shellcheck disable=SC2206
            [[ -n "$EXTRA_FLAGS" ]] && cmd+=($EXTRA_FLAGS)
            cmd+=("$prompt")
            ;;
        *)
            echo "reed: unsupported framework: $fw" >&2
            exit 1
            ;;
    esac
    true # copilot/opencode branches can end on a false `[[ ]] &&` (e.g. empty
         # EXTRA_FLAGS) — under set -e that would make build_cmd's own return
         # status abort main() right after calling it, since it's called as
         # a bare statement, not inside an if/&&/while.
}

not_found() {
    echo "${0##*/}: $1: command not found" >&2
    exit 127
}

main() {
    local prompt="$*"
    local first_word="${1:-}"

    check_framework_config

    # EXCLUDE_CMDS is checked against the first word, and — since `sudo cmd`
    # is by far the most common prefix — the second word too when the first
    # is `sudo`. This is a deliberately narrow, single-prefix unwrap, not a
    # general scan of the whole command line (which would risk false
    # positives on unrelated later words).
    local check_word="$first_word"
    [[ "$first_word" == "sudo" && -n "${2:-}" ]] && check_word="$2"
    local ex
    for ex in $EXCLUDE_CMDS; do
        { [[ "$first_word" == "$ex" ]] || [[ "$check_word" == "$ex" ]]; } && not_found "$first_word"
    done

    local fw
    if ! fw="$(resolve_framework)"; then
        not_found "$first_word"
    fi

    # Internal introspection hook for setup.sh's --dry-run preview and for
    # the test suite: report the resolved framework without invoking it.
    if [[ "${REED_RESOLVE_ONLY:-0}" == 1 ]]; then
        echo "$fw"
        exit 0
    fi

    if [[ "$CONFIRM_BEFORE_RUN" == yes ]]; then
        local reply
        read -r -p "reed: run $fw on '$prompt'? [y/N] " reply </dev/tty || reply="n"
        case "$reply" in
            [yY]|[yY][eE][sS]) ;;
            *) exit 127 ;;
        esac
    fi

    [[ "$QUIET" != yes ]] && echo "reed: routing to $fw${MODEL:+ (model: $MODEL)}" >&2

    if [[ -n "$LOG_FILE" ]]; then
        mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
        printf '%s\tpwd=%s\tframework=%s\tmodel=%s\tcmd=%s\n' \
            "$(date -Iseconds 2>/dev/null || date)" "$PWD" "$fw" "${MODEL:-default}" "$prompt" >> "$LOG_FILE"
    fi

    local cmd=()
    build_cmd "$fw" "$prompt"

    if [[ -n "$TIMEOUT" ]] && command -v timeout >/dev/null 2>&1; then
        cmd=(timeout "$TIMEOUT" "${cmd[@]}")
    fi

    exec "${cmd[@]}"
}

main "$@"
