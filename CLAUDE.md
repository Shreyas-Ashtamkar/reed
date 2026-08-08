# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

`reed` is not a shell implementation. It's a tiny installer (`setup.sh`) that hooks an AI CLI (`claude`, `copilot`, or `opencode`) into the user's *existing* shell (fish, zsh, or bash) via that shell's native command-not-found mechanism. When a typed command doesn't resolve on `$PATH`/builtins/aliases, the shell's own hook fires and forwards the input to the configured AI CLI instead of printing "command not found." Everything else about the user's shell — config, plugins, prompt, aliases — is untouched; `reed` never intercepts commands that do resolve.

The whole project is currently the single `setup.sh` script plus `README.md`.

## Architecture of setup.sh

- Per-shell install target and hook mechanism differ:
  - **fish**: writes a real function file at `~/.config/fish/functions/fish_command_not_found.fish` (fish auto-loads functions from this directory; no rc-file edit needed).
  - **zsh**: appends a `command_not_found_handler()` block to `~/.zshrc`.
  - **bash**: appends a `command_not_found_handle()` block to `~/.bashrc`.
- bash/zsh installs are wrapped in `# >>> reed >>> ... # <<< reed <<<` marker comments so `--uninstall` can cleanly `sed` the block back out. fish's uninstall just deletes the whole function file, since that file's sole purpose is the hook.
- `install_*`/`uninstall_*` functions always print what they're about to do (the exact block/path) *before* prompting — `--dry-run` reuses this same print path and simply exits before the confirmation, so dry-run output and real-run preview output can't drift apart.
- Exactly one `confirm()` call per invocation is a deliberate constraint — don't add further prompts inside the install/uninstall paths.
- Idempotency: install checks for an existing hook (grep for `^# reed hook` in the fish func file, or the `# >>> reed >>>` marker in rc files) and exits early without prompting; uninstall does the analogous check for absence. Switching frameworks on an already-installed shell requires `--uninstall` then reinstall — there's no in-place framework swap.
- The installed hook invokes the selected framework's non-interactive/auto-approve mode, so it runs autonomously instead of prompting per-step (interactive prompts don't work from a non-interactive shell hook anyway). `NUKE_CMDS` (top of `setup.sh`) is a shared array of destructive command stems (`rm -rf`, `dd`, `mkfs`, `shutdown`/`reboot`/`poweroff`/`halt`, force-pushes) — extend that array, not the per-framework formatting. `nuke_list_claude`/`nuke_list_copilot` render it into each framework's own denylist syntax (`Bash(cmd*)` for claude's `--disallowedTools`, `--deny-tool='shell(cmd:*)'` for copilot). opencode has no CLI-level tool denylist (its `permission.bash` rules are config-file only), so the opencode invocation carries no denylist and `framework_caveat()` prints a warning about this at install time instead.

### Active shell detection

`detect_shell()` does **not** just read `$SHELL` — that's the login default and can be stale (e.g. login shell is fish, but the user typed `bash` at their fish prompt and is now actively running bash; `$SHELL` still says fish). Precedence: `--shell=NAME` flag (`$SHELL_OVERRIDE`) > the parent process, found via `ps -p "$PPID" -o comm=` and matched against `SUPPORTED_SHELLS=(fish zsh bash)` (stripping a leading `-` for login shells, which report as `-fish`/`-zsh`/etc.) > `$SHELL` as a last-resort fallback for contexts where the parent isn't a real interactive shell (cron, CI) or `ps` is unavailable.

- This works because normal interactive command execution always forks: when a user runs `./setup.sh` at their prompt, the shell forks a child to run it (it has to — it needs to survive and print the next prompt), so that child's `$PPID` correctly points at the live interactive shell process.
- **Gotcha that broke the test suite for this, worth knowing before touching `detect_shell()` or its tests**: bash and zsh (not fish) optimize a lone *last* command in `-c "..."` mode by `exec`-replacing themselves instead of forking — e.g. `zsh -c "some_command"` with nothing after `some_command` means the zsh process's PID gets reused directly by `some_command`, so `some_command`'s own `$PPID` skips right past "zsh" to whatever invoked `zsh -c` in the first place. This is irrelevant to real interactive use (see above) but is an easy trap when simulating "run setup.sh as if launched from shell X" via `bash -c "... setup.sh"` / `zsh -c "... setup.sh"` in tests — the simulated shell can silently not be the one `ps` actually sees. The fix in `tests/run.sh` is a trailing `; true` in those `-c` strings, forcing a real fork. fish does not have this optimization (verified empirically, not assumed).
- Because most of `tests/run.sh` invokes `setup.sh` directly from the suite's own bash process (not from a genuinely-forked fish/zsh/bash), relying on `ps`-based detection there would make every "simulate shell X" test silently detect bash instead. `run_setup()` and every raw invocation pass `--shell=<name>` explicitly for this reason — same rationale as the `--force` recursion-avoidance note below, different flag.

### Multi-framework support

- `SUPPORTED_FRAMEWORKS=(claude copilot opencode)` at the top of `setup.sh` is the source of truth for what's supported, and doubles as the auto-detect priority order.
- Framework selection precedence (`select_framework()`): `--framework=NAME` flag > `FRAMEWORK=` in `~/.config/reed/reed.conf` (sourced directly — it's a plain `KEY=value` shell file, not JSON/YAML, to avoid adding a `jq`/`yq` dependency to a dependency-free installer) > first of `SUPPORTED_FRAMEWORKS` found on `$PATH` > `claude` as a last-resort default.
- `invoke_line(fw, args_expr, extra)` builds the literal per-framework command line. `args_expr` must be passed as a **plain, unescaped** token (`$argv` for fish, `$*` for bash/zsh) — bash single-quotes already suppress expansion when it's passed as a function argument, so adding a backslash bakes a literal `\` into the generated hook file instead of protecting anything (this was a real bug caught by testing the generated fish hook in an actual fish process, not just reading the printed heredoc — always runtime-test generated hooks after touching `invoke_line` or the block generators).
- The three block generators (`fish_block`, `rc_block`, `zsh_block`) each call `invoke_line` with their shell's own args token; that's the only place shell-specific arg-forwarding syntax should live.
- Adding a fourth framework: add its name to `SUPPORTED_FRAMEWORKS`, add a case to `invoke_line`, add a `nuke_list_<fw>` formatter if it has a CLI-level denylist (otherwise add a case to `framework_caveat` instead), and verify its actual flags against `<fw> --help`/`man` rather than assuming — CLI flag names for these tools are not standardized and have been wrong in web search results before.
- Any `--flag` on the `setup.sh` command line that doesn't match one of reed's own options (checked first in the arg-parsing `case`) falls into the catch-all `--*)` branch and is collected into `EXTRA_ARGS`, then baked verbatim into the generated hook via `extra_args_str()` (each token individually double-quoted, so a value containing spaces still lands as one argument at runtime — verified by sourcing a generated hook and echoing `$argv`/`$@` back, not just by reading the printed heredoc). `invoke_line` splices `extra` into a different position per framework because each CLI's flag/positional ordering differs (e.g. claude's prompt is positional after `--`, copilot's is the argument to `-p`, so `extra` must not land between `-p` and its value).
- `SYSTEM_PROMPT` (top of `setup.sh`, ~50 words) tells the model it's running as a shell fallback agent, not an interactive session. It's only spliced into `invoke_line`'s claude branch via `--append-system-prompt` (append, not `--system-prompt`, so Claude Code's default system prompt/tool behavior stays intact) — verified against `claude --help` that the flag exists and against a live `claude -p --append-system-prompt ...` call that it's accepted. Copilot and opencode have no CLI flag for an inline system prompt (checked both `--help` outputs; copilot's `--agent <name>` references a saved agent config, not inline text), so `framework_caveat()` notes this instead of silently doing nothing.

### Pre-flight test gate

`setup.sh` runs `tests/run.sh` before every **install** (dry-run included) and aborts with exit 1 if it fails, so a broken checkout can't silently install a broken hook. `--force` skips this and is deliberately compatible with `--dry-run` (`--dry-run --force` still previews normally, just without the gate). `--uninstall` never runs the gate at all — removing the hook is low-risk (just deletes a file or `sed`s out a marked block) and shouldn't be blocked by an unrelated test failure elsewhere in the suite. `--test`/`--check` run the suite standalone and exit with its result, without touching the install/uninstall paths at all.

- `TESTS_SCRIPT="${REED_TESTS_SCRIPT:-$SCRIPT_DIR/tests/run.sh}"` — the path is overridable via env var *specifically* so the gate itself can be tested against a stub instead of the real suite (see below). `run_preflight_tests()` treats a missing tests script as a warning, not a hard failure — someone may have `setup.sh` without the rest of the repo.
- The gate call sits immediately after the arg-parsing loop, gated on `[[ "$ACTION" == "install" ]]`, before framework selection or any `Using framework:`/install-preview output — a failed gate must abort before anything else runs, not partway through. `--test`/`--check` are handled earlier, inside the arg-parsing loop itself (same pattern as `--help`/`--list-frameworks`): they call `run_preflight_tests` directly and `exit $?`, so they never reach the `ACTION`-based gate or any install/uninstall logic.
- **Recursion hazard, read before touching this**: `tests/run.sh` invokes `setup.sh` ~30+ times across its assertions. If those invocations don't pass `--force`, each one triggers a full nested run of `tests/run.sh` — which itself makes ~30+ more `setup.sh` calls — for exponential blowup. `run_setup()` (the test helper) always prepends `--force`, and every raw `bash -c "... '$SETUP' ..."` call in the suite has `--force` hand-added. **Any new `setup.sh` invocation added to `tests/run.sh` must include `--force` too** — there is no test for "forgot to add `--force` somewhere" other than the suite hanging or ballooning in runtime, so when in doubt run it under `timeout` while iterating.
- The gate's own behavior (aborts on failure, proceeds on success, `--force` skips it, missing-script warns) is tested in the "pre-flight test gate" section of `tests/run.sh` via `REED_TESTS_SCRIPT` pointed at small inline fake pass/fail stub scripts — never at the real suite, for the same recursion reason.
- `$FORCE`'s scope is deliberately narrow: it's read in exactly one place (the gate check), and its only effect is skipping that gate. It must never grow into a general "skip other checks" flag — `confirm()`, the idempotency checks, and framework validation all still apply under `--force`. If a future feature wants to bypass one of those, give it its own flag rather than overloading this one.

## Testing changes

`tests/run.sh` is the test suite — pure bash, no external framework (bats etc. would be a new dependency; the config-format decision above already rejected that trade-off once). Run it after any change to `setup.sh`:

```bash
bash tests/run.sh
```

It's a black-box suite against `setup.sh`: syntax check, CLI surface (`--help`/`--version`/`--list-frameworks`), framework selection precedence (tested with a **restricted `$PATH`** containing fake stub binaries, not whatever happens to be installed on the dev machine), dry-run content per shell×framework combination, real install/uninstall round trips with idempotency and config-example non-clobber checks, and — the category that matters most — **runtime argument forwarding**, by sourcing the actually-generated hook file in a real fish/bash/zsh process with a stubbed framework function and asserting on what arrives. Printed heredoc output is not proof a generated hook is *correct*; a real bug (a literal backslash baked into `$argv`) only showed up once a generated hook was sourced and run, which is why that category exists and should be extended, not skipped, when touching `invoke_line` or a block generator. fish/zsh-specific tests skip (not fail) if that shell isn't installed in the environment running the suite.

For quick one-off checks while iterating, `setup.sh --dry-run` still works — but note it now runs the full suite as a pre-flight gate by default (see below), so add `--force` for a fast manual check that skips that. Use `--shell=NAME` to force a specific shell rather than `$SHELL` — since detection now follows the actual running shell (see above), setting `$SHELL` alone won't change which one gets picked when you run these directly from your own terminal:

```bash
./setup.sh --dry-run --force --shell=fish
./setup.sh --dry-run --force --shell=fish --framework=copilot
bash -n setup.sh   # syntax check
```

To test a real install/uninstall round-trip without touching your actual dotfiles, override `$HOME` too:

```bash
HOME=/tmp/reed-test ./setup.sh --force --shell=fish
HOME=/tmp/reed-test ./setup.sh --force --shell=fish --uninstall
```
