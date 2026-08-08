# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

`reed` is not a shell implementation. It's a tiny installer (`setup.sh`) that hooks an AI CLI (`claude`, `copilot`, or `opencode`) into the user's *existing* shell (fish, zsh, or bash) via that shell's native command-not-found mechanism. When a typed command doesn't resolve on `$PATH`/builtins/aliases, the shell's own hook fires and forwards the input to the configured AI CLI instead of printing "command not found." Everything else about the user's shell — config, plugins, prompt, aliases — is untouched; `reed` never intercepts commands that do resolve.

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
- Idempotency: install checks for an existing hook (grep for `^# reed hook` in the fish func file, or the `# >>> reed >>>` marker in rc files) and exits early without prompting; uninstall does the analogous check for absence. Switching frameworks on an already-installed shell requires `--uninstall` then reinstall — there's no in-place framework swap.
- The installed hook invokes the selected framework's non-interactive/auto-approve mode, so it runs autonomously instead of prompting per-step (interactive prompts don't work from a non-interactive shell hook anyway). `NUKE_CMDS` (top of `setup.sh`) is a shared array of destructive command stems (`rm -rf`, `dd`, `mkfs`, `shutdown`/`reboot`/`poweroff`/`halt`, force-pushes) — extend that array, not the per-framework formatting. `nuke_list_claude`/`nuke_list_copilot` render it into each framework's own denylist syntax (`Bash(cmd*)` for claude's `--disallowedTools`, `--deny-tool='shell(cmd:*)'` for copilot). opencode has no CLI-level tool denylist (its `permission.bash` rules are config-file only), so the opencode invocation carries no denylist and `framework_caveat()` prints a warning about this at install time instead.

### Multi-framework support

- `SUPPORTED_FRAMEWORKS=(claude copilot opencode)` at the top of `setup.sh` is the source of truth for what's supported, and doubles as the auto-detect priority order.
- Framework selection precedence (`select_framework()`): `--framework=NAME` flag > `FRAMEWORK=` in `~/.config/reed/reed.conf` (sourced directly — it's a plain `KEY=value` shell file, not JSON/YAML, to avoid adding a `jq`/`yq` dependency to a dependency-free installer) > first of `SUPPORTED_FRAMEWORKS` found on `$PATH` > `claude` as a last-resort default.
- `invoke_line(fw, args_expr, extra)` builds the literal per-framework command line. `args_expr` must be passed as a **plain, unescaped** token (`$argv` for fish, `$*` for bash/zsh) — bash single-quotes already suppress expansion when it's passed as a function argument, so adding a backslash bakes a literal `\` into the generated hook file instead of protecting anything (this was a real bug caught by testing the generated fish hook in an actual fish process, not just reading the printed heredoc — always runtime-test generated hooks after touching `invoke_line` or the block generators).
- The three block generators (`fish_block`, `rc_block`, `zsh_block`) each call `invoke_line` with their shell's own args token; that's the only place shell-specific arg-forwarding syntax should live.
- Adding a fourth framework: add its name to `SUPPORTED_FRAMEWORKS`, add a case to `invoke_line`, add a `nuke_list_<fw>` formatter if it has a CLI-level denylist (otherwise add a case to `framework_caveat` instead), and verify its actual flags against `<fw> --help`/`man` rather than assuming — CLI flag names for these tools are not standardized and have been wrong in web search results before.
- Any `--flag` on the `setup.sh` command line that doesn't match one of reed's own options (checked first in the arg-parsing `case`) falls into the catch-all `--*)` branch and is collected into `EXTRA_ARGS`, then baked verbatim into the generated hook via `extra_args_str()` (each token individually double-quoted, so a value containing spaces still lands as one argument at runtime — verified by sourcing a generated hook and echoing `$argv`/`$@` back, not just by reading the printed heredoc). `invoke_line` splices `extra` into a different position per framework because each CLI's flag/positional ordering differs (e.g. claude's prompt is positional after `--`, copilot's is the argument to `-p`, so `extra` must not land between `-p` and its value).
- `SYSTEM_PROMPT` (top of `setup.sh`, ~50 words) tells the model it's running as a shell fallback agent, not an interactive session. It's only spliced into `invoke_line`'s claude branch via `--append-system-prompt` (append, not `--system-prompt`, so Claude Code's default system prompt/tool behavior stays intact) — verified against `claude --help` that the flag exists and against a live `claude -p --append-system-prompt ...` call that it's accepted. Copilot and opencode have no CLI flag for an inline system prompt (checked both `--help` outputs; copilot's `--agent <name>` references a saved agent config, not inline text), so `framework_caveat()` notes this instead of silently doing nothing.

## Testing changes

`tests/run.sh` is the test suite — pure bash, no external framework (bats etc. would be a new dependency; the config-format decision above already rejected that trade-off once). Run it after any change to `setup.sh`:

```bash
bash tests/run.sh
```

It's a black-box suite against `setup.sh`: syntax check, CLI surface (`--help`/`--version`/`--list-frameworks`), framework selection precedence (tested with a **restricted `$PATH`** containing fake stub binaries, not whatever happens to be installed on the dev machine), dry-run content per shell×framework combination, real install/uninstall round trips with idempotency and config-example non-clobber checks, and — the category that matters most — **runtime argument forwarding**, by sourcing the actually-generated hook file in a real fish/bash/zsh process with a stubbed framework function and asserting on what arrives. Printed heredoc output is not proof a generated hook is *correct*; a real bug (a literal backslash baked into `$argv`) only showed up once a generated hook was sourced and run, which is why that category exists and should be extended, not skipped, when touching `invoke_line` or a block generator. fish/zsh-specific tests skip (not fail) if that shell isn't installed in the environment running the suite.

For quick one-off checks while iterating, the manual `--dry-run` invocations still work and are faster than the full suite:

```bash
SHELL=/usr/bin/fish ./setup.sh --dry-run
SHELL=/usr/bin/fish ./setup.sh --dry-run --framework=copilot
bash -n setup.sh   # syntax check
```

To test a real install/uninstall round-trip without touching your actual dotfiles, override `$HOME` too:

```bash
HOME=/tmp/reed-test SHELL=/usr/bin/fish ./setup.sh
HOME=/tmp/reed-test SHELL=/usr/bin/fish ./setup.sh --uninstall
```
