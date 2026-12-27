# Sprint 0026: Remove `agent board`

Chapter: `CHAPTER-0002` - [The headless Zig harness](../chapters/CHAPTER-0002-headless-zig-harness.md)

## Pyramid Index

- **L0** — `agent board` leaves the Zig CLI. `agent collab` is the one way to run a team, and the skills teach it.
- **L1**
  - [What a caller sees afterwards](#what-a-caller-sees-afterwards): what is gone, what the caller is told, what each old command's user does now.
  - [What the board did that collab does not](#what-the-board-did-that-collab-does-not): each loss, its user, and the verdict.
  - [The three skills](#the-three-skills)
  - [What must be seen working](#what-must-be-seen-working)
- **L2** — [Open questions for Tyler](#open-questions-for-tyler) · [Not in this sprint](#not-in-this-sprint) · [the intent](drafts/SPRINT-0026-INTENT.md) · [the decisions and whose each one is](drafts/SPRINT-0026-DECISIONS.md)

## Why

[Sprint 0025](SPRINT-0025.md) built `agent collab` and it has run live; this plan was itself written by a collab. Tyler decided the board goes once that had happened. Two ways to run a team, with two vocabularies, is what makes coordinators fumble. After this sprint there is one.

Nothing is added to `agent collab` here. This plan says what the finished CLI looks like and what must be seen. How to build it is the builder's call. It is one pull request into `main`.

## What a caller sees afterwards

### What is gone

- `agent board` and every subcommand of it, including `board mcp` and its tools.
- The flags that existed for the board: `--as`, `--to`, `--board`, `--detach`, `--auto`, `--post-answer`, `--worktree`, `--label`, and `--steer` / `--interrupt` addressed by board and peer name. `--steer` and `--interrupt` by session ID stay as they are. `agent say --to NAME` and `agent collab say --to NAME` are collab's and stay.
- `AGENT_BOARD` and `AGENT_PEER` mean nothing.
- Board rows and unread board mail on bare `agent`, and anything the home view printed only so that board mail could be addressed to an open session.
- Board mail in the Agent Harness plugin's session context. The plugin keeps session presence, a collab member's words, and telling a starting session about its run.
- The board section of `zig/README.md` and the board documents under `zig/docs/`. Sprint records stay as history.
- The "Swarm boards" row of the [README feature grid](../../README.md#implementations-and-features). It would be a row of three dashes, and the grid lists what is available. The home-view, presence and skills rows are reworded to what is true afterwards.

### What the caller is told

- `agent board`, with anything or nothing after it, calls no model. It exits 2 with one answer in the CLI's usual form: the board was removed, `agent collab` runs a team, and `agent collab start --help` has everything needed to start. The answer is the same whatever follows the word; the binary does not recognise the old subcommands. `agent -- board` is still a prompt, as it is today.
- A removed flag gets the refusal any unknown flag gets. No per-flag advice is kept in the binary.
- No help text mentions the board.
- The Zig changelog carries the table below, once, complete. It is where a person upgrading finds their case.

| If you used | Now |
|---|---|
| `board run` and turns with `--as`, `--board`, `--label`, `--detach`, `--auto`: a coordinator seating peers and a runner | Write a playbook and `agent collab start FILE`. The run starts in the background and wakes its own members |
| `board post`, `board read`, `--to`, as a team member | Nothing to type for the task: a member's first prompt holds it. `agent say`, or `agent say --to NAME`, tells the team |
| `board post` as the coordinator | `agent collab say`, or `agent collab say --to NAME` |
| `board wait` | `agent collab wait`, left in the background. It returns when a step waits on you or the run ends |
| `board post --await`, `board wait --reply-to` | Retired. `agent collab wait` does not collect addressed replies. A worker's last words go to its gate; put the question in a step's task |
| `--post-answer` | Retired. A member's last words are its report and the gate reads them |
| `board status`, `board read --history` | `agent collab` for where the run stands; the run's `stream.log` for everything said |
| `board list` | Retired. `agent collab` shows the run of this directory; there is one run per directory |
| `board ack` | Retired. Delivery needs no acknowledgement |
| `board join`, `board leave` | Retired. The team is the playbook's roles. The session that starts the run is the outside seat |
| `board mcp` | Retired. No separate connection is needed; the Agent Harness plugin delivers a member's words |
| `board claim`, `board unclaim` | Retired. Split the work between roles in the playbook |
| `--worktree` | Make a Git worktree yourself and start the playbook there, or run plain turns in separate worktrees. A run shares one working directory |
| `board close`, `board run --stop` | `agent collab stop` |
| `board reopen` | Retired. Start a new run |
| `--steer` / `--interrupt` by peer name | `agent collab say --to NAME` reaches a working member and `agent collab stop` ends the run. `--steer` and `--interrupt` by session ID still work |
| A peer on Pi or the Codex app-server | A plain `agent --model M 'PROMPT'` turn, continued with `--resume`. Collab members run on Claude Code, Codex exec and Antigravity only |
| A peer seated with `--access read-only` | A plain `agent --model M --access read-only 'PROMPT'` turn, continued with `--resume`. A playbook role has no access setting |
| One question to one other model | A plain `agent --model M 'PROMPT'`, continued with `--resume` |

### Boards already on disk

They stay where they are. The new build never opens, lists, converts or deletes them. Sessions those boards started remain ordinary sessions, and worktrees and branches a board made remain ordinary Git worktrees and branches. Someone with an unfinished board finishes or inspects it with the build that made it, and stops a running board runner with that build before upgrading. The changelog says so.

## What the board did that collab does not

Each was looked at for a user. None has one this sprint must serve.

| Board ability | Who used it | Verdict |
|---|---|---|
| A worktree per author, and file claims | A coordinator running several authors on code at once; the old `agent-orchestrator` skill did this | Let go for this sprint. The caller makes a Git worktree and starts the playbook there, or runs plain turns in separate worktrees. [Open question 2](#open-questions-for-tyler) |
| Peers on Pi and the Codex app-server | A coordinator seating a Pi model or an app-server session beside the others | Let go. Collab members run on Claude Code, Codex exec and Antigravity only, as sprint 0025 left it. A model on either route is asked with a plain `agent --model M` turn, continued with `--resume` |
| Access per peer (`--access read-only`) | A coordinator seating an advisor that must not write; `swarm-seats` seated its advisors this way | Let go. A playbook role has a name, a model and a charter, and no access setting. A read-only opinion is a plain `agent --model M --access read-only` turn, continued with `--resume` |
| An open-ended team with no plan: post, see what comes back, reassign | The coordinator | Let go. The coordinator writes a playbook, and another if the first run shows it was wrong |
| Collecting a set of addressed replies (`post --await`) | The coordinator | Let go. The gate reads every worker's report |
| Mail to an open session that is on no team | Nobody known; it was built for the board | Let go. Collab tells its starting session, the one outside session it needs to reach |
| An outside session joining as a peer, and the MCP board tools | An interactive session sitting on a board | Let go. The starting session is the outside seat |
| Interrupting one member by name | The coordinator, to stop a worker gone wrong | Let go. Words reach a working member, the gate sends work back, and the starting session can stop the run |
| Runner budgets and council check-ins | The coordinator, against runaway turns | Let go. The idle timeout stands and a stuck step is handed to the starting session |
| Numbered messages, kinds, threads, cursors, acknowledgements | Peers keeping track of mail | Let go. A member is handed what it needs and the stream is the record |
| Detached single turns | The board runner | Let go |

## The three skills

- **`agent-orchestrator` is rewritten for collab.** It is for a session asked to run a team. It teaches: do not do the work yourself; turn the task into a playbook of roles, steps and gates, each gate with a condition that can be observed; start it; leave the wait in the background; answer when a step waits on you; speak to the team only when it is missing something; stop the run when it should end. When authors need separate checkouts it gives the worktree advice from the table above. It is short because the CLI teaches itself: for the playbook's rules and the model names it sends the reader to `agent collab start --help` and does not copy them. It is still written from the CLI's own guidance with `just zig-skills` and checked against it.
- **`agent-boards-peer` is retired with no successor.** A member's first prompt already holds its role, its task, the picture and the one command it types, and sprint 0025 promised "no manual to read first". A skill beside the prompt is a second copy that can only drift. `agent skill` no longer lists it, and `agent skill install` removes it from the place it installed it, in each app. Install does not try to tell a user's edit from an old version; it already rewrites a stale copy without asking. [Open question 1](#open-questions-for-tyler).
- **`swarm-seats` keeps its two seats and changes how they are seated.** What `scope-cop` blocks, the signs a file needs splitting, and `correctness-cop`'s rules for real-app proof are unchanged. For an implementation collab in this repository the skill says how to put them in the playbook:
  - `scope-cop` is a watcher. It objects with `agent say`.
  - `correctness-cop` is a worker in any step that needs a live check, and the check is its task. The gate reads its report in full, and the step's `done` requires it. A watcher that finds nothing says nothing, so a round could close with the check never run; a worker's cannot.

  The board consultation pattern, the board gotchas and the `@name` conventions go. A second opinion from another model is a plain `agent` turn, and several at once is a small collab.

## What must be seen working

On Bob, with the built `zig/zig-out/bin/agent` and real models, run by hand and read. Tests passing is not proof.

1. **The orchestrator skill runs a team, and collab and the turn path survived the cut.** One run. A fresh session that was told nothing about collab is asked in ordinary words to have a team do a small task in this repository. See it load the rewritten `agent-orchestrator` skill, write the playbook, seat the scope and correctness roles as `swarm-seats` says, and finish the run without a board command and without outside help. The run has members on Claude Code, Codex and Antigravity. See words reach a member while it is working, the correctness role's live check in its report to the gate, the session told when its gate waits on it and again when the run ends, and nothing left running.
2. **Skill installation in each of the three apps.** After `agent skill install`, each app holds the rewritten orchestrator skill and the old peer skill is gone from it.
3. **`--steer` and `--interrupt` by session ID**, each once on a running turn. They shared their option handling with the board forms.
4. **`agent board status` exits 2 with the pointer and calls no model.**
5. **Home and the plugin are clean where boards were.** In a directory whose state holds boards with unread mail from an earlier build, bare `agent` shows sessions and model defaults with no board and no error, and a native session with the plugin reinstalled from this build starts with no board mail in its context. The board files are still on disk.

Then `just zig-check`, and the pull request description says what was run and what was seen.

Not asked for: a cold-start run in each app, forced objections from the seats, or a live check of `agent -- board`, which this sprint does not change.

## Open questions for Tyler

The plan follows a working answer on each. None holds the sprint.

1. **Is there a peer skill?** Working answer: no; `agent-boards-peer` is retired with no successor. The intent says three skills are rewritten, and this makes it two rewritten and one retired.
2. **Is losing a worktree per author acceptable for now?** Working answer: yes, with the advice above. Whether parallel authors on code are wanted soon enough to plan a collab sprint for it is Tyler's to decide. The same goes for two smaller losses the decisions do not cover and this plan lets go: members on Pi or the Codex app-server, and read-only access for one member.
3. **Old boards and the old peer skill.** Working answer: old boards stay on disk and the new build never opens them, and `agent skill install` removes the retired peer skill from where it installed it without asking.

The other choices were the agent caller's to make and are [recorded with their reasons](drafts/SPRINT-0026-DECISIONS.md): one answer for the word `board`, and `correctness-cop` as a worker.

## Not in this sprint

- Any new ability in `agent collab`, a worktree per member included.
- Reading, converting or cleaning up old boards.
- Go and Rust.
- A release. The removal lands on `main`; when Zig next ships is its own decision.
