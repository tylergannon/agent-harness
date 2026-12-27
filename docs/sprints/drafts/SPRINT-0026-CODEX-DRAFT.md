# Sprint 0026 — Retire Zig boards

Once the [sprint 0025 collab](../SPRINT-0025.md) has run live, ship one PR that removes Zig boards and makes the existing collab playbook the workflow taught to team callers. Use the roles and commands in the [collab quickstart](../../../zig/README.md#collab-run-a-playbook-with-a-team).

## What callers see

Remove the board command family, its turn flags and environment-based routing, and its MCP tools. Old CLI invocations fail with usage status 2 and a short pointer to the applicable workflow. Bare `agent board` also exits with usage status 2 and points to `agent collab`. The explicit prompt form `agent -- board` still sends the literal prompt `board`. A retired invocation leaves old board state alone.

| Retired invocation | Caller guidance |
| --- | --- |
| `board run`, `board list`, `board status`, `board wait` | Start with `agent collab start FILE`, see the current run with `agent collab`, and use `agent collab wait` for a starting-session decision or the end of the run. |
| `board post`, `board read`, `board ack`, `board mcp` | Members use `agent say` or `agent say --to NAME`; the starting session uses `agent collab say`. The collab picture and stream show activity and history. Delivery needs no acknowledgement or separate MCP connection. |
| `board join`, `board leave`; turn-level `--as`, `--to`, `--board`, `--label` | Define the team and its tasks in the playbook. The starting session participates through the collab controls. For a standalone turn use a normal prompt or resume by session ID. |
| `board close`, `board reopen` | Let the run finish or use `agent collab stop`. Start a fresh run for new work. |
| `board claim`, `board unclaim`, turn-level `--worktree` | Assign separate work in the playbook. Use Git worktrees directly when checkout isolation is needed. |
| Turn-level `--detach`, `--auto`, `--post-answer` | Collab starts in the background, wakes members as needed, and delivers their final reports to the gate. |
| Board-addressed `--steer`, `--interrupt` | Send new instructions through the collab. To end the run use `agent collab stop`. Ordinary session-ID steering and interruption retain their existing behavior. |

Bare `agent` and the Agent Harness plugin show the applicable collab context and stop listing board rows, mail, claims, and worktrees. Current help and docs teach collab, and the README feature grid records the Zig removal.

## What stays retired

The orchestrator's isolated author checkout is a real use from the old skill. A caller that needs it can prepare a Git worktree and start the playbook there, or use separate ordinary turns for independent checkouts. Per-member worktree provisioning falls outside this sprint. Board-wide discovery, ad hoc seats, claims, mail receipts, reply collection, runner budgets and check-ins, and member-specific cancellation have no additional user identified in the intent. Leave them retired. External MCP clients and interactive peers lose the ability to join a shared inbox from an arbitrary session. The starting session can speak to the current step. Cross-run mail and a bridge for other interactive sessions are outside this sprint. Document the existing collab provider limits. Callers needing independent consultations on other supported providers can still use ordinary turns.

Leave old board files and linked worktrees on disk for their owners. Tell anyone who needs to finish an old board or inspect it through the CLI to use their previous Zig build. Tell them to finish active boards before upgrading. The new build neither opens nor migrates that state.

## What the skills teach

- **`agent-orchestrator`** teaches the starting session to define a goal, assign workers and watchers, and give each step a gate with an observable completion condition. It teaches how to start, observe, intervene, answer a starting-session gate, and stop with the existing collab controls.
- **`agent-boards-peer`** becomes **`agent-collab-peer`**. A member reads its supplied task and uses bare `agent` for the current picture, uses `agent say` when someone needs to act, and ends its turn with a report. An outside session uses the starting-session controls if it owns the run. Skill installation updates the orchestrator and replaces the old generated peer skill while preserving user-edited skill files.
- **`swarm-seats`** keeps the scope and correctness responsibilities. Teach scope review as a watcher and put direct live verification in the correctness role's task and the gate's completion criteria. Use collab for a team consultation and ordinary Zig turns for a one-off consultation.

## What to see live

On Bob, use the locally built Zig CLI with real Claude Code, Codex and Antigravity models. Run one small repository task using the rewritten guidance. See the starting session launch the playbook, two workers produce a real result, and a watcher on the third provider send a concrete finding that reaches a worker. Read the work and the workers' reports at the starting-session gate, answer it, and observe the run finish. See the member picture in bare `agent` and the watcher’s message delivered to a member through the Agent Harness plugin. Observe the starting session’s notification when its gate needs a decision and when the run ends. Use the installed skills for this run so their guidance is exercised with the new CLI.

In a checkout that has earlier board state, directly observe that bare `agent` and plugin session context omit board rows and mail. Try bare `agent board`, a retired board subcommand, and a retired board turn invocation and see the replacement guidance and usage failure. Confirm that `agent -- board` sends the literal prompt to a real provider. Confirm the old state remains available on disk and an ordinary session resumes against its real provider. Record what was run and observed in the single PR.
