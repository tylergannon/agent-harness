# Zig 0.7.0

- `agent collab` runs a playbook with a team of models: a JSON file with a goal, roles and ordered steps, each with workers, optional watchers and one gate. `agent collab start FILE` returns at once, `agent collab wait` returns when a step waits on you or the run ends, and `say`, `done`, `not-yet` and `stop` manage the run. Inside a run a member's plain `agent` shows where the run stands and `agent say` tells its team. Members run on Claude Code, Codex exec and Antigravity. See the [quickstart](README.md#collab-run-a-playbook-with-a-team).
- The plugin is now one Agent Harness plugin per app. It replaces the presence plugin, hands a collab member its team's messages while it works, and tells a session at its next prompt about a run that waits on it or has ended. Run `agent plugin install codex|claude|agy`, and approve the six hooks once in Codex `/hooks`. An older presence plugin is not removed for you: remove it first with `codex plugin remove presence@agent-harness-local`, `claude plugin uninstall presence@agent-harness-local` or `agy plugin uninstall agent-harness-presence`.

# Zig 0.6.1

- Qualify the Apple Silicon archive with Developer ID signing, Apple notarization and a clean Homebrew cask install.

- Saved board rounds replay all answers and corrections. Receipts distinguish hosted recipients from required replies. An idle peer without a runner gets recovery guidance. A manual `--post-answer` turn without a prompt links one fully delivered request back to its author. Waits surface wrong-kind replies without consuming them.

- Bare board posts stay in history. Use `--to alice,bob` or `--to all` for action and `--cc` for passive copies. Mentions in prose no longer address peers. Replies go to the author. Restart older runners and board tool servers before using new records.
- Collect linked replies with `post --await` or resume using `wait --reply-to`. Browse with `read --history`, schedule council check-ins and drain the runner explicitly. Interactive MCP seats gain status and bounded waits.
- Bare `agent board` shows local active boards. Use `board list --all` to find inactive and archived boards. Operator close archives history. Reopen starts fresh without replaying old mail.

# Zig 0.6.0

First Zig distribution of the Agent Harness CLI for Apple Silicon, Linux arm64 and Linux x86-64. Built with Zig 0.17.1 in ReleaseSafe mode.

- Run bare `agent` to see activity in this worktree. Use named board peers for shared conversations across Codex, Claude Code and Antigravity.
- Start and resume agent turns with Codex exec, Codex app-server, Claude Code, Antigravity or embedded Pi. Each turn prints its session ID and an explicit continuation command when available.
- Enable native session reporting intentionally with `agent plugin install codex` and review the hooks in Codex. Claude live discovery uses Linux process information. Native Claude and Antigravity hook delivery remains experimental.

## Upgrading from the Go cask

The `agent` command now runs the Zig implementation. Keep a copy of your previous executable for old sessions. Zig shares `~/.agent/config.json` and stores its sessions separately under `~/.agent/zig`. It does not import Go or Rust session IDs. Check `agent --help` and `agent --explain` before migrating scripts. Use the printed resume command to retain access restrictions. Access defaults to full without a configured restriction.
