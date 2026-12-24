# Unreleased

- Ask for and collect linked replies with `board post --await`. Continue a round with `board wait --reply-to`.
- Publish quiet FYIs with `--share`. Browse shared history with `board read --shared` and follow recorded turn triggers.
- Archive finished boards with `board close`. Use `board list --all` to find them, `board reopen` to resume work and `board prune` for permanent deletion.
- Refresh installed board skills and restart old runners and hooks when upgrading.

# Zig 0.6.0

First Zig distribution of the Agent Harness CLI for Apple Silicon, Linux arm64 and Linux x86-64. Built with Zig 0.17.1 in ReleaseSafe mode.

- Run bare `agent` to see activity in this worktree. Use named board peers for shared conversations across Codex, Claude Code and Antigravity.
- Start and resume agent turns with Codex exec, Codex app-server, Claude Code, Antigravity or embedded Pi. Each turn prints its session ID and an explicit continuation command when available.
- Enable native session reporting intentionally with `agent plugin install codex` and review the hooks in Codex. Claude live discovery uses Linux process information. Native Claude and Antigravity hook delivery remains experimental.

## Upgrading from the Go cask

The `agent` command now runs the Zig implementation. Keep a copy of your previous executable for old sessions. Zig shares `~/.agent/config.json` and stores its sessions separately under `~/.agent/zig`. It does not import Go or Rust session IDs. Check `agent --help` and `agent --explain` before migrating scripts. Use the printed resume command to retain access restrictions. Access defaults to full without a configured restriction.
