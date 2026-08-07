# reed

Your shell, with a fallback to Claude when a command doesn't exist.

`reed` is not a new shell. It's a tiny hook installed into the shell you already use — fish, bash, or zsh, with your full existing config, plugins, prompt, aliases, and environment untouched. The only thing that changes: if you type something that isn't a real command, instead of `command not found`, `reed` sends it to `claude -p` and prints the answer right there in your terminal.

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
4. **Not resolved** → the shell's `command_not_found`-style hook fires, `reed` catches it, and forwards the full input line to `claude -p --permission-mode auto`. Claude can act autonomously — running commands, reading files — without stopping to ask permission for each step, the way it would in an interactive session.

**Except for nuke-able commands.** `rm -rf`, `dd`, `mkfs`, `shutdown`/`reboot`/`poweroff`/`halt`, and force-pushes (`git push --force`/`-f`) are passed via `--disallowedTools` and are never auto-run, no matter what auto mode allows elsewhere. Those always require you to run them yourself.

Because this rides on a hook the shell already calls, there's no wrapper process, no re-parsing of shell syntax, and no shell-specific reimplementation of pipes, redirects, or job control — you keep the real thing.

## Installation

```bash
git clone https://github.com/<you>/reed.git
cd reed
./setup.sh
```

`setup.sh` detects `$SHELL` and appends the matching hook to your config:

- fish → `~/.config/fish/functions/fish_command_not_found.fish`
- zsh  → `command_not_found_handler()` in `~/.zshrc`
- bash → `command_not_found_handle()` in `~/.bashrc`

Requires the [Claude Code CLI](https://claude.com/product/claude-code) (`claude`) installed and authenticated — `reed` just shells out to `claude -p`.

Nothing is installed as your login shell. `reed` is not a binary in `$PATH`; it's a function inside the shell you already have.

### fish, by hand

If you'd rather see exactly what gets installed, this is the whole thing:

```fish
# ~/.config/fish/functions/fish_command_not_found.fish
function fish_command_not_found
    claude -p --permission-mode auto --disallowedTools "Bash(rm -rf*) Bash(dd*) ..." -- "$argv"
end
```

That's the entire integration for fish users. `reed`'s installer does this for you, plus the bash/zsh equivalents — see `NUKE_TOOLS` in `setup.sh` for the full denylist.

## Status

Early and experimental. The fish hook is the primary target and the most seamless; bash/zsh support relies on their respective `command_not_found` mechanisms, which are close but not perfectly equivalent (e.g. behavior inside pipelines differs). Issues and PRs welcome.

## License

MIT
