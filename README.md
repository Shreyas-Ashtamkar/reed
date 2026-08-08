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

## Frameworks

`reed` supports three AI CLIs:

| Framework | Invocation |
|---|---|
| [Claude Code](https://claude.com/product/claude-code) (`claude`) | `claude -p --permission-mode auto --disallowedTools "..." --append-system-prompt "..."` |
| [GitHub Copilot CLI](https://docs.github.com/en/copilot/how-tos/copilot-cli) (`copilot`) | `copilot -p "..." --allow-all-tools --deny-tool='shell(...)'` |
| [opencode](https://opencode.ai) (`opencode`) | `opencode run --auto "..."` |

Which one gets installed, in order of precedence:

1. `--framework=NAME` on the `setup.sh` command line
2. `FRAMEWORK=NAME` in `~/.config/reed/reed.conf`
3. auto-detected: the first of claude/copilot/opencode found on `$PATH`
4. `claude`, as a last-resort default

Run `./setup.sh --list-frameworks` to see what's installed and what would be picked. To pin a choice, copy the example config created on install:

```bash
cp ~/.config/reed/reed.conf.example ~/.config/reed/reed.conf
# then edit FRAMEWORK=... in that file
```

opencode's tool-permission denylist lives in its own config file, not CLI flags, so `reed` can't enforce the nuke-tools denylist for it the way it does for claude/copilot — harden the `permission.bash` rules in your [opencode config](https://opencode.ai/docs/permissions/) if you use it.

Claude Code also gets a short (~50-word) system prompt via `--append-system-prompt`, telling it it's being invoked as a shell fallback agent rather than in an interactive session — this nudges it toward terse, terminal-appropriate answers. Copilot CLI and opencode have no CLI flag for an inline system prompt, so this isn't applied for them.

### Passing extra flags to the underlying CLI

Any `--flag` on the `setup.sh` command line that isn't one of reed's own options is passed through verbatim and baked into the generated hook's invocation. Useful for pinning a model, adding an allowed directory, or adding your own tool rules:

```bash
./setup.sh --framework=copilot --deny-tool='shell(curl:*)'
./setup.sh --framework=claude --model=opus
```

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

Requires the [Claude Code CLI](https://claude.com/product/claude-code) (`claude`) installed and authenticated — `reed` just shells out to `claude -p`.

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
    claude -p --permission-mode auto --disallowedTools "Bash(rm -rf*) Bash(dd*) ..." -- "$argv"
end
```

That's the entire integration for fish users. `reed`'s installer does this for you, plus the bash/zsh equivalents — see `NUKE_TOOLS` in `setup.sh` for the full denylist.

## Development

```bash
bash tests/run.sh
```

Runs the test suite — a black-box bash script with no external dependencies. `setup.sh` also runs this automatically before every install/uninstall (see above); running it directly is faster for iterating. See the "Testing changes" section in `CLAUDE.md` for what it covers.

## Status

Early and experimental. The fish hook is the primary target and the most seamless; bash/zsh support relies on their respective `command_not_found` mechanisms, which are close but not perfectly equivalent (e.g. behavior inside pipelines differs). Issues and PRs welcome.

## License

MIT
