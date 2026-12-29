# Sprint 0026 Intent: Remove `agent board`

## Seed

`agent collab` (sprint 0025) runs a playbook with a team of real models. Tyler decided the whole board feature goes away once its replacement has run live. Plan the sprint that removes `agent board` from the Zig CLI and rewrites the three skills that depend on it so they use `agent collab`.

## Facts

- What replaced it: [the sprint 0025 plan](../SPRINT-0025.md) and the collab quickstart in `zig/README.md`.
- The board is about 8,400 lines under `zig/src/agent/board/` and `zig/src/cli/board/`, plus wiring in `turn.zig`, `options.zig`, `home.zig`, `skill.zig`, `discover.zig` and `presence.zig`.
- Flags that exist for the board: `--as`, `--to`, `--board`, `--detach`, `--auto`, `--post-answer`, `--worktree`, `--label`, and `--steer`/`--interrupt` by board name.
- Three skills depend on it: `agent-orchestrator` and `agent-boards-peer` under `zig/skills/` (written from the CLI's own guidance with `just zig-skills`), and `swarm-seats` under `.agents/skills/`.
- The bare `agent` home view and the Agent Harness plugin's session context both show board rows and board mail.
- The README feature grid has board rows.
- Boards from earlier runs are on disk under the state directory.

## What the plan must settle

- What a caller sees after the sprint: the commands that are gone, and what each one's user is told to do instead.
- Whether anything the board did has a user and no home in collab. Say who the user is, or let it go.
- What each of the three skills becomes.
- What must be seen working live before the removal counts as done.

## The bar

The repository rules in `AGENTS.md` apply. A plan here describes the finished feature and the live proof. It does not say how to build it: no file and line lists, no variable names, no step-by-step edits. One sprint is one pull request.
