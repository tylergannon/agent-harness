# Critique of the Claude draft

## Keep

- Keep the board removal in one Zig PR and use the collab that already ran live. The draft covers bare `agent board`, its subcommands, the literal prompt escape, and session-ID controls. The [Zig quickstart](../../../zig/README.md) documents the escape and both supported forms of `say --to`.
- Keep the changelog as the upgrade guide, leave board state and Git worktrees in place, and preserve ordinary session access. Telling users to stop an old runner with its own binary gives them a way to finish an upgrade without requiring migration support.
- Keep the short orchestrator skill and the argument for retiring the peer skill. The [collab quickstart](../../../zig/README.md#collab-run-a-playbook-with-a-team) documents that the first prompt gives each member its assignment and the home view supplies its context. That makes a separate installed member skill optional. Keep the scope and correctness responsibilities in the repository skill.

## Change before adopting

- Complete the upgrade table for `board list`, `reopen`, `join`, `leave`, `claim`, `unclaim`, `ack`, and `mcp`. The [board command table](../../../zig/README.md#boards-and-named-peers) identifies those callers. Give the closest workflow or say the operation is retired. In particular, `collab wait` returns for a starting-session decision or run completion. It cannot collect a set of addressed replies like `post --await`.
- Set one expectation for retired flags. The draft specifies ordinary unknown-option output and then asks every flag refusal to provide actionable advice in one step. Ordinary usage errors plus a complete changelog are enough if the plan explicitly puts flag migration guidance there. Include the prompt escape in the live check, since keeping bare `board` reserved relies on distinguishing those two invocations.
- Define which installed peer copies get removed. The intent identifies an installer-generated skill, and a file with the old name may have been edited or installed by the user. Limit automatic cleanup to identifiable stock copies. Give owners of modified copies a clear retirement note.
- Use the gate's completion criterion for required live verification. The draft makes both repository seats watchers and relies on both finding something to object to mid-turn. The quickstart says watchers get a last look and send findings to the gate. A successful task can produce no objection. Where a correctness seat must run a live check and report its findings, give it an explicit task and require the gate to see the result.
- Combine the proof runs. One fresh starting session can use the installed orchestrator skill to run a small repository task with members across the three supported apps and a repository watcher. Observe a genuine message delivered mid-task, the gate notification, the completed work, and the completion notification. Inspect skill installation in all three apps and directly exercise the affected ordinary turn path on its real providers. Three more full cold-start runs and two mandatory objections retest sprint 0025 behavior or make success depend on the team finding defects.
- Keep user guidance for isolated authors concrete. The existing orchestrator skill expressly uses an author worktree before landing changes. A coordinator can prepare an isolated checkout with Git and start collab there, or use independent ordinary turns in separate worktrees. A single collab still shares its working directory.

## Choices only Tyler can make

- Is losing automatic isolation for parallel authors acceptable in this removal, or does that workflow justify a separate collab capability before board retirement? The draft recommends removal now and ordinary Git worktrees for the callers who need isolation.
- Should there be an installed collab member skill for discoverability, or should the member prompt and home view be the only guidance? The draft recommends retiring the old peer skill. The intent calls for rewriting three skills, so retirement in place of a rewrite needs Tyler's decision.
