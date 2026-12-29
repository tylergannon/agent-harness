# Sprint 0026 (Claude draft): Remove `agent board`

Chapter: `CHAPTER-0002` - [The headless Zig harness](../../chapters/CHAPTER-0002-headless-zig-harness.md)

## In one paragraph

`agent board` leaves the Zig CLI: the command, its flags, its rows on the home view, its mail in the plugin, its guides and its README rows. Nothing is added to `agent collab` to make up for it. Of the three skills, one is rewritten for collab, one is retired, and one keeps its content and changes how its seats talk. The removal is done when the built binary has been seen refusing the old surface cheaply, still running plain turns and a collab on all three apps, and a session that has only the rewritten skill has been seen running a team.

This plan says what the finished CLI looks like and what must be seen. How to build it is the builder's call.

## Why

[Sprint 0025](../SPRINT-0025.md) built the replacement and ran it live. Tyler decided the board goes once that had happened. Two ways to run a team, with two vocabularies, is what makes coordinators fumble; the point of this sprint is that there is one.

## What a caller sees afterwards

### What is gone

- `agent board` and every subcommand of it.
- The flags that existed for the board: `--as`, `--to`, `--board`, `--detach`, `--auto`, `--post-answer`, `--worktree`, `--label`, and `--steer` / `--interrupt` addressed by board and peer name. `--steer` and `--interrupt` by session ID stay exactly as they are. `agent say --to NAME` and `agent collab say --to NAME` are collab's and stay.
- `AGENT_BOARD` and `AGENT_PEER` mean nothing.
- The board rows and unread board mail on bare `agent`, and anything home printed only so that board mail could be addressed to it.
- Board mail in the Agent Harness plugin's session context. The plugin keeps session presence, a collab member's words, and telling a starting session about its run.
- The board section of `zig/README.md`, the board guides under `zig/docs/`, and the "Swarm boards" row of the feature grid. The grid's home-view, presence and skills rows are reworded to what is true afterwards. Sprint records stay as history.

### What the caller is told

- `agent board`, bare or with anything after it, calls no model. It exits 2 with one answer in the CLI's usual form: the board was removed, `agent collab` runs a team, and `agent collab start --help` has everything needed to start. `board` stays a word that is never sent as a prompt, so an old script or an old habit costs no tokens. `agent -- board` still sends the word as a prompt.
- A removed flag gets the ordinary unknown-option refusal every other unknown flag gets. No per-flag advice is kept in the binary.
- `agent --help` and every other help text have no board in them.
- The Zig changelog carries the table below, once, so a person upgrading can find their case.

| If you used | Now |
|---|---|
| A coordinator seating workers, running a runner and posting briefs | Write a playbook and `agent collab start FILE` |
| `board post --to` / `board read` / `board wait` as a team member | Nothing to type. A member's first prompt holds its job; `agent say` tells the team |
| `board wait` / `post --await` as the coordinator | `agent collab wait`, left in the background |
| `board status`, `board read --history` | `agent collab`, and `tail -f` on the run's `stream.log` |
| `--steer` / `--interrupt` by peer name | `agent collab say --to NAME` reaches a working member; `agent collab stop` ends the run; `--steer` / `--interrupt` by session ID still work |
| `board run --stop`, `board close` | `agent collab stop` |
| One question to one other model (`--as` + `--post-answer`) | Plain `agent --model M 'PROMPT'`, continued with `--resume` |

### Boards already on disk

They are left alone. The CLI no longer reads or lists them and does not delete them; they are plain line-per-message files a person can still read. The sessions those boards started stay in `agent sessions` and resume by ID. Worktrees and branches a board made are ordinary Git worktrees and branches. No loader, converter or cleanup command is written. The changelog says where the files are, that they can be deleted, and that a board runner started by an older binary should be stopped with that binary before upgrading.

## What the board did that collab does not

Each of these was looked at for a user. None has one that this sprint must serve, so each is let go. Collab is not changed in this sprint.

| Board ability | Who used it | Verdict |
|---|---|---|
| A worktree per author (`--worktree`), file claims | A coordinator running several authors on code at once | Let go. Collab members share one directory and the playbook splits the work. Sprint 0025 already deferred a worktree per member; this is the one loss most likely to be felt, and it is Tyler's call below |
| An open-ended team with no plan: post, see what comes back, reassign | The `agent-orchestrator` coordinator | Let go. The coordinator writes a playbook, and writes another if the first run shows it was wrong |
| Mail to an open native session that is not on a team (`--to codex-UUID`) | Nobody known. It was built for the board | Let go. Collab tells its starting session, which is the one outside session it needs to reach |
| An outside session joining as a peer (`board join`), MCP board tools | An interactive session sitting on a board | Let go. The starting session is the outside seat |
| Interrupting one member by name | The coordinator, to stop a worker that has gone wrong | Let go. Words reach a working member, the gate sends work back, and the starting session can stop the run |
| Runner budgets, council check-ins | The coordinator, against runaway turns | Let go. Rounds hand off to the starting session after three, and the idle timeout stands |
| Numbered messages, kinds, reply threads, cursors, acknowledgements | Peers keeping track of mail | Let go. A member is handed what it needs; the stream is the record |
| Detached single turns (`--detach`) | The board runner | Let go |

## The three skills

- **`agent-orchestrator` stays, rewritten for collab.** It is for a session asked to run a team. It says: do not do the work yourself; turn the task into a playbook of roles, steps and gates; start it; leave the wait in the background; answer when a step waits on you; drop in with words only when the team is missing something; stop the run when it should end. It is short because the CLI teaches itself: for the playbook's rules and model names it sends the reader to `agent collab start --help` and does not copy them. It is still written from the CLI's own guidance and still checked against it, so it cannot drift.
- **`agent-boards-peer` is retired with no successor.** A collab member is told everything in its first prompt and types almost nothing, so there is nothing for a peer skill to teach. `agent skill install` removes a copy of it that an earlier install wrote, in each app, and `agent skill` no longer lists it. A copy left in place would teach commands that no longer exist.
- **`swarm-seats` keeps what it is for and changes how the seats talk.** The two standing seats, what `scope-cop` blocks, the signs a file needs splitting, and `correctness-cop`'s rules for continuous real-app proof are unchanged. Both seats become watchers in the playbook of any implementation collab in this repository, with their charters taken from the skill; they object with `agent say`, and builders are the workers. The board consultation pattern, the board gotchas and the `@name` conventions go. A second opinion from another model is a plain `agent` turn, and several at once is a small collab.

## What must be seen working

Run the built `zig/zig-out/bin/agent` on Bob with real models and read what it prints. Tests passing is not proof.

1. **The old surface is refused and costs nothing.** `agent board`, a board subcommand, and a turn with each removed flag: each exits 2 with an answer that can be acted on in one step, and no model is called. Help has no board in it.
2. **Home and the plugin are clean where boards were.** In a directory whose state has boards with unread mail from before, bare `agent` shows sessions and model defaults, no board and no error. A native session there, with the plugin reinstalled from this build, starts with no board mail in its context.
3. **Plain turns survived the cut.** The board was wired into the turn path, so on Claude Code, Codex and Antigravity: one turn and one resume of it. Once, on a running turn: `--steer` and `--interrupt` by session ID.
4. **Collab survived the cut.** One run with a member on each of the three apps, started from a native session: words reach a member mid-task, the starting session is woken for its gate and again at the end, and nothing is left running.
5. **The orchestrator skill runs a team.** After `agent skill install`, each app holds the one skill and the retired one is gone. Then in each of Claude Code, Codex and Antigravity, a fresh session that has never seen collab is asked in ordinary words to have a small team do a small task. See it use the skill, write a playbook, start the run and finish it without typing a board command and without outside help.
6. **The seats work as watchers.** A small real change in this repository is made by a collab laid out as `swarm-seats` says. See `scope-cop` and `correctness-cop` each object at least once while the builder is working, the builder act on it, and the gate shown the objections.

Then `just zig-check`, and one pull request into `main` whose description says what was run and what was seen.

## Choices for Tyler

- **Worktree per author.** Removing `--worktree` leaves no way for the harness to give parallel authors their own trees. This plan lets it go and does not add it to collab. If parallel authorship on code is wanted soon, that is a collab sprint of its own, not a reason to hold this one.
- **The one-line answer on `agent board`.** This plan keeps `board` as a refused word so that old habits do not spend tokens. The alternative is to drop the word entirely and let `agent board status` become a prompt like any other.
- **`agent-boards-peer` removed from the apps by `skill install`.** The alternative is to leave old copies for the user to delete by hand.
- **Old boards stay on disk, unread.** The alternative is to delete them at upgrade.

## Not in this sprint

- Any new ability in `agent collab`.
- Reading, converting or cleaning up old boards.
- Go and Rust.
- A release. The removal lands on `main`; when Zig next ships is its own decision.
