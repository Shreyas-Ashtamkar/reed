# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

`reed` is not a shell implementation. It's a tiny installer (`setup.sh`) that hooks `claude -p` into the user's *existing* shell (fish, zsh, or bash) via that shell's native command-not-found mechanism. When a typed command doesn't resolve on `$PATH`/builtins/aliases, the shell's own hook fires and forwards the input to `claude -p` instead of printing "command not found." Everything else about the user's shell — config, plugins, prompt, aliases — is untouched; `reed` never intercepts commands that do resolve.

The whole project is currently the single `setup.sh` script plus `README.md`.

## Architecture of setup.sh

- Shell detection is via `$SHELL` (not `$0` or process introspection) — `detect_shell()` takes the basename of `$SHELL`.
- Per-shell install target and hook mechanism differ:
  - **fish**: writes a real function file at `~/.config/fish/functions/fish_command_not_found.fish` (fish auto-loads functions from this directory; no rc-file edit needed).
  - **zsh**: appends a `command_not_found_handler()` block to `~/.zshrc`.
  - **bash**: appends a `command_not_found_handle()` block to `~/.bashrc`.
- bash/zsh installs are wrapped in `# >>> reed >>> ... # <<< reed <<<` marker comments so `--uninstall` can cleanly `sed` the block back out. fish's uninstall just deletes the whole function file, since that file's sole purpose is the hook.
- `install_*`/`uninstall_*` functions always print what they're about to do (the exact block/path) *before* prompting — `--dry-run` reuses this same print path and simply exits before the confirmation, so dry-run output and real-run preview output can't drift apart.
- Exactly one `confirm()` call per invocation is a deliberate constraint — don't add further prompts inside the install/uninstall paths.
- Idempotency: install checks for an existing hook (grep for `claude -p` in the fish func file, or the marker in rc files) and exits early without prompting; uninstall does the analogous check for absence.
- The installed hook invokes `claude -p --permission-mode auto`, so Claude runs autonomously instead of prompting per-step (interactive prompts don't work from a non-interactive shell hook anyway). `NUKE_TOOLS` (top of `setup.sh`) is passed via `--disallowedTools` to carve out an exception list — destructive/irreversible commands (`rm -rf`, `dd`, `mkfs`, `shutdown`/`reboot`/`poweroff`/`halt`, force-pushes) stay blocked even in auto mode. It's a single shared variable interpolated into all three block generators (`fish_block`, `rc_block`, `zsh_block`) — extend that list, not each block individually.

## Testing changes

There's no test suite. Verify changes by running the script with a forced `$SHELL` and `--dry-run`, e.g.:

```bash
SHELL=/usr/bin/fish ./setup.sh --dry-run
SHELL=/usr/bin/zsh ./setup.sh --dry-run
SHELL=/usr/bin/bash ./setup.sh --dry-run
bash -n setup.sh   # syntax check
```

To test a real install/uninstall round-trip without touching your actual dotfiles, override `$HOME` too:

```bash
HOME=/tmp/reed-test SHELL=/usr/bin/fish ./setup.sh
HOME=/tmp/reed-test SHELL=/usr/bin/fish ./setup.sh --uninstall
```
