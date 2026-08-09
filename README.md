# reed

Your shell, with a fallback to an AI CLI when a command doesn't exist.

`reed` is not a new shell. It's a tiny hook installed into the shell you already use — fish, bash, or zsh, with your full existing config, plugins, prompt, aliases, and environment untouched. The only thing that changes: if you type something that isn't a real command, instead of `command not found`, `reed` sends it to an AI CLI (Claude Code, GitHub Copilot CLI, or opencode) and prints the answer right there in your terminal.

```
~/proj on main
❯ ls
Cargo.toml  src  target

~/proj on main
❯ what does this project do and how do I run the tests
This is a Rust CLI (see Cargo.toml). Tests are under src/ with #[cfg(test)]
modules. Run them with:

  cargo test

~/proj on main
❯ git status
On branch main
nothing to commit, working tree clean
```

## Why

Every day you alt-tab between a terminal and a chat window: run a command, hit an error, copy the error into Claude, read the fix, come back, type it in. `reed` collapses that loop — without asking you to give up your shell, your dotfiles, or your muscle memory to get it.

Most shells already expose a hook for "the user typed something that isn't a command." That hook is the entire integration point:

| Shell | Hook |
|---|---|
| fish  | `fish_command_not_found` |
| zsh   | `command_not_found_handler` |
| bash  | `command_not_found_handle` |

`reed` installs a small function on that hook in your shell's config. Nothing else about your shell changes. If a command resolves, it runs exactly as it always has — full fidelity, zero overhead, zero interception. Only unresolved input ever touches Claude.

## How it works

1. You type into your normal shell — fish, bash, or zsh, whichever `$SHELL` already is.
2. The shell resolves the first token against `$PATH`, builtins, aliases, and functions, same as always.
3. **Resolved** → runs normally. `reed` is never involved.
4. **Not resolved** → the shell's `command_not_found`-style hook fires, `reed` catches it, and forwards the full input line to your configured AI CLI in its non-interactive, auto-approve mode. It can act autonomously — running commands, reading files — without stopping to ask permission for each step, the way it would in an interactive session.

**Except for nuke-able commands.** `rm -rf`, `dd`, `mkfs`, `shutdown`/`reboot`/`poweroff`/`halt`, and force-pushes (`git push --force`/`-f`) are denylisted and never auto-run, no matter what auto mode allows elsewhere. Those always require you to run them yourself. This denylist is enforced via CLI flags for Claude Code and Copilot CLI; opencode's tool permissions are config-file-only (see [Frameworks](#frameworks) below).

Because this rides on a hook the shell already calls, there's no wrapper process, no re-parsing of shell syntax, and no shell-specific reimplementation of pipes, redirects, or job control — you keep the real thing.

## Configuration

The installed hook is a one-line trampoline that forwards every miss to `~/.config/reed/runner.sh`, which re-reads `~/.config/reed/reed.conf` *on every invocation*. That means every setting below — which framework runs, its model, its flags, whether it auto-approves tool calls — is controlled by editing that one file. No reinstall, ever.

On first install, `setup.sh` runs `./configure.sh` for you to create it (interactively if your terminal's a TTY, with sane defaults otherwise). Run `./configure.sh` yourself any time to change it, or `./setup.sh --configure` to regenerate it from scratch.

| Key | What it controls |
|---|---|
| `FRAMEWORK` | Primary AI CLI (`claude`/`copilot`/`opencode`). Blank = auto-detect the first available, in that priority order. |
| `FALLBACK_FRAMEWORK` | Used only if the primary is unset/unavailable. Blank = none — reed steps aside to your shell's normal "command not found". |
| `MODEL` | Model id/alias, passed via each CLI's own `--model` flag. |
| `EXTRA_FLAGS` | Raw CLI flags/args inserted before the prompt, e.g. `--add-dir /some/path`. Space-separated simple tokens only — a value containing a space itself (e.g. a path with spaces) isn't preserved as one token. |
| `AUTO_APPROVE` | `yes`/`no` — auto-approve tool calls (yolo mode) instead of the CLI's normal interactive permission prompts, which don't work from a non-interactive hook anyway. |
| `CONFIRM_BEFORE_RUN` | `yes`/`no` — ask y/N before invoking the AI at all, on every miss. |
| `QUIET` | `yes`/`no` — suppress reed's own "routing to `<framework>`" status line. |
| `TIMEOUT` | Seconds before killing the AI (needs `timeout` on `$PATH`). Blank = no limit. |
| `LOG_FILE` | Path to append one line of invocation metadata (timestamp, cwd, framework, command) per miss. Never logs the AI's response. |
| `SYSTEM_PROMPT_EXTRA` | Extra text appended after reed's built-in shell-fallback system prompt. Claude only. |
| `NUKE_CMDS_EXTRA` | Extra destructive command stems, appended to the built-in denylist. Claude/copilot only. |
| `EXCLUDE_CMDS` | Commands reed should never intercept — falls through to the real "command not found" immediately. Also catches a `sudo`-prefixed miss (e.g. `docker` in the list also excludes `sudo docker ps`). |

Only one framework is ever primary — reed never silently picks between multiple installed CLIs at random; resolution is always primary → fallback → step aside, re-evaluated fresh on every call (so installing a higher-priority CLI later self-heals without touching config).

Run `./setup.sh --list-frameworks` to see what's installed and what would be selected right now.

### `--framework=` and passthrough flags on `setup.sh`

`./setup.sh --framework=NAME` sets `FRAMEWORK` in `reed.conf` (creating it via `configure.sh` first if needed) rather than baking a choice into the hook — so switching frameworks later is just editing that file, no `--uninstall` required.

Any other `--flag` not recognized by `setup.sh` is folded into `EXTRA_FLAGS` in `reed.conf`:

```bash
./setup.sh --framework=claude --model=opus
```

## Frameworks

`reed` supports three AI CLIs, each with real (`--help`-verified) flags for auto-approve and model selection:

| Framework | Invocation shape |
|---|---|
| [Claude Code](https://claude.com/product/claude-code) (`claude`) | `claude -p --permission-mode auto --disallowedTools "..." --append-system-prompt "..." --model "..." -- "<prompt>"` |
| [GitHub Copilot CLI](https://docs.github.com/en/copilot/how-tos/copilot-cli) (`copilot`) | `copilot -p "<prompt>" --allow-all-tools --deny-tool="shell(...)" --model "..."` |
| [opencode](https://opencode.ai) (`opencode`) | `opencode run --auto --model "..." "<prompt>"` |

opencode's tool-permission denylist lives in its own config file, not CLI flags, so `reed` can't enforce `NUKE_CMDS`/`NUKE_CMDS_EXTRA` for it the way it does for claude/copilot — harden the `permission.bash` rules in your [opencode config](https://opencode.ai/docs/permissions/) if you use it. Same caveat for `SYSTEM_PROMPT_EXTRA`: only Claude Code has a CLI flag for an inline system prompt.

## Installation

```bash
git clone https://github.com/<you>/reed.git
cd reed
./setup.sh
```

`setup.sh` detects the shell you're *actually* running it from — the parent process, not just `$SHELL` (your login default, which can be stale: e.g. your login shell is fish, but you typed `bash` into your terminal and are now actively running bash — reed installs for bash) — and appends the matching hook to your config:

- fish → `~/.config/fish/functions/fish_command_not_found.fish`
- zsh  → `command_not_found_handler()` in `~/.zshrc`
- bash → `command_not_found_handle()` in `~/.bashrc`

If detection ever gets it wrong, force it with `./setup.sh --shell=fish` (or `zsh`/`bash`).

Requires at least one of [Claude Code](https://claude.com/product/claude-code), [GitHub Copilot CLI](https://docs.github.com/en/copilot/how-tos/copilot-cli), or [opencode](https://opencode.ai) installed and authenticated — `reed` just shells out to whichever one resolves (see [Configuration](#configuration)). If none is available, the installed hook steps aside and your shell's normal "command not found" happens.

Nothing is installed as your login shell. `reed` is not a binary in `$PATH`; it's a function inside the shell you already have.

Before installing (`--dry-run` included), `setup.sh` runs its own test suite (`tests/run.sh`) and refuses to proceed if it fails — a broken checkout can't silently install a broken hook. Pass `--force` to skip this (safe to combine with `--dry-run`); `--uninstall` never runs it, since removing the hook is low-risk. Run `./setup.sh --test` (or `--check`) to just run the suite without installing anything:

```bash
./setup.sh --force
./setup.sh --dry-run --force
./setup.sh --test
```

### fish, by hand

If you'd rather see exactly what gets installed, this is the whole thing:

```fish
# ~/.config/fish/functions/fish_command_not_found.fish
function fish_command_not_found
    "$HOME/.config/reed/runner.sh" $argv
end
```

That's the entire integration for fish users — bash/zsh get the same one-liner with their own handler name (see `hooks/` in this repo). All the actual logic (which framework, which model, denylist, etc.) lives in `~/.config/reed/runner.sh`, a copy of this repo's `runner.sh` that's re-read fresh on every invocation.

## Development

```bash
bash tests/run.sh
```

Runs the test suite — a black-box bash script with no external dependencies. `setup.sh` also runs this automatically before every install (`--dry-run` included, `--uninstall` excepted — see above); running it directly is faster for iterating. See the "Testing changes" section in `CLAUDE.md` for what it covers.

## Status

Early and experimental. The fish hook is the primary target and the most seamless; bash/zsh support relies on their respective `command_not_found` mechanisms, which are close but not perfectly equivalent (e.g. behavior inside pipelines differs). Issues and PRs welcome.

## License

MIT
