---
name: agent-orchestrator
description: Use the built-in `agent` CLI guidance when asked to orchestrate, delegate to or run a team of agents. Includes a walkthrough for explicit board workflows.
---

# Coordinating agents with `agent`

- Start with `agent --help` to discover the orchestration workflows.
- For a Collab playbook, run `agent collab --help` and follow its guidance for starting and working with the run.
- When the task explicitly calls for a board, run `agent board --help`. The walkthrough below applies to that workflow.

## Coordinating an explicit board workflow

You are the coordinator. Workers are separate Claude, Codex and Gemini
sessions seated on a shared board. A runner wakes each worker when a
message is addressed to it. The user talks only to you.

Every piece of real work goes to a worker: code, investigation, review, test
runs. You split the task, brief the workers, read what comes back, decide
what happens next, and land the result.

### Plan

- Split the task into pieces that do not touch the same files. One author per
  piece, and one verifier for every two to four authors.
- Choose a model for each role. A starting point: Claude (`fable`, `opus`) for
  design and critique, Codex (`sol`, `astra`) for implementation and
  verification, Gemini (`neon`) for synthesis.
  `agent models` lists what is available.

### Start

Run these from the repository. Seat every worker, start the runner, then
post the briefs. Seating calls no model.

```sh
agent board join --board BOARD --as coordinator --role coordinator
agent --as AUTHOR --board BOARD --model MODEL --worktree
agent board status --board BOARD
agent --as VERIFIER --board BOARD --model MODEL -C PATH
agent board run --board BOARD --detach
agent board post --board BOARD --as coordinator --kind brief 'SHARED CONTEXT FOR EVERYONE'
agent board post --board BOARD --as coordinator --to NAME --kind brief 'THE BRIEF'
```

- `--worktree` gives an author its own copy of the repository on branch
  `board/BOARD/AUTHOR`, cut from your current commit. `board status` prints
  each one's PATH. Seat a verifier with `-C PATH` of the author it checks.
- A brief is all a worker knows: say what it owns, what it must not touch,
  who checks its work, and what done looks like.
- The runner starts a turn for a seated worker whenever a message addresses it
  with `--to NAME[,NAME]` or `--to all`. `--cc NAME[,NAME]` delivers passive
  mail without waking automated peers; bare posts stay in the log, and
  `@mentions` are plain text. Workers run at the same time. A worker nobody
  addresses sleeps and costs nothing.
- Tell each worker in its brief to hand its work straight to its verifier with
  `--to VERIFIER` (and `--cc coordinator` for visibility), and to report with
  `--to coordinator --kind done` when the pair agrees. You are then woken only
  for results, questions and failures.
- Give a verifier full access and tell it not to edit. `--access read-only`
  also stops test runs: Claude and Gemini workers get no shell, and Codex
  workers no writable temp directory.
- If the runner does not survive in your shell tool, start it as a background
  task without `--detach`. Optional `--notify NAME` sets who receives runner
  alerts (default `coordinator`), and `--check-in DURATION --council a,b`
  schedules recurring council check-ins when new non-council work arrives.

### Wait

```sh
agent board wait --board BOARD --as coordinator --unread --timeout 10m
```

Waiting as a seated peer (`--as coordinator --unread`) prints new mail whole and marks it seen, with no cursor to track. Waiting costs nothing.
Use `post --await KIND [--timeout 5m]` (with `--to x,y` or `--to all --all-of x,y`) to post and collect in one step, `wait --reply-to SEQ` to resume or collect replies (saved rounds replay all matching answers, even after a read), `--until-idle` to wake on matching mail or when automation goes quiet, `read --history [--before N] [--limit N]` to browse all messages without consuming mail, or `--for NAME --after CURSOR` to observe an inbox without marking it seen. A read or wait with --after ends with `cursor: N`. Pass that N as the next --after. Do not take a cursor from a `--seqs` or `--last` lookup, or from a message's own number: either can skip unread messages.

Use `board post --print-seq` to capture a brief number. Ask each reviewer
to reply to that number with `--kind review`. A clarification interrupts
the wait. Answer it, then repeat the same wait. Seen reviews still count.
Exit 3 means incomplete. Inspect the rows before retrying.

In an already connected interactive MCP client, `board_wait` checks
without acknowledging. Use `board_read` to acknowledge. Prefer a CLI
wait for longer work since a timed wait occupies the MCP connection.

Inspect the team with

```sh
agent board status --board BOARD
```

It shows each worker as running or idle, what a running one is doing, whether
the runner is still there, and how many commits and uncommitted paths each
worktree holds. A worker that is idle with its work unfinished needs a
message from you.

### Keep the work moving
- Refer to earlier messages as #SEQ instead of pasting them. `board read --seqs A,B` prints any message in full.
  Briefs, handoffs and reviews point at #SEQ and at commits, never at pasted diffs.
- To give a worker more to do, post to it. The runner starts its next turn, and
  it keeps its session and what it knows.
- Redirect a running worker without stopping it. This works for Claude,
  codex-app-server and Pi workers only:

```sh
agent --board BOARD --to NAME --steer 'THE NEW INSTRUCTION'
```

- Stop a running worker:

```sh
agent --board BOARD --to NAME --interrupt
```

  A Claude, codex-app-server or Pi worker can take another turn afterwards. A
  Codex exec or Gemini worker cannot: release it and seat a replacement.
- The runner limits automatic starts with `--max-turns` (default 30)
  between interactive or unseated posts. Notices go to `--notify` (default `coordinator`).
  `board status` shows `used/cap` and any pause reason. Post to the board to
  let it go on.
- Stop your own background jobs. Cleanup varies by provider. Full access
  seats with their own process get $AGENT_SCRATCH across turns until close.

### When a worker fails or runs out of quota

The runner reports a failed turn to you once, as a message from `runner`. The
worker's commits and edits are in its worktree and its messages are on the
board, so nothing is lost. Do not redo the work yourself.

1. Leave the failed worker seated, because its seat holds the worktree, and
   do not address it again. If `board status` still shows it running, stop it
   with `--interrupt`.
2. Seat a replacement under a new name, on another provider or model, with
   `-C PATH` of that worktree.
3. Post it a brief that names the branch, what `git -C PATH status` and
   `git -C PATH log` show as finished and unfinished, and the #SEQ numbers to
   read first. Tell the other workers the new name in the same message or
   another.

### Land and clean up

- Look at each result yourself with `git -C PATH log` and `git -C PATH diff`.
  A done message is a claim. Have a verifier run it.
- Merge each author's branch into yours with `git merge board/BOARD/AUTHOR`,
  then run the project's checks on the combined result.
- Drain the runner (`board run --stop --drain`) and let current turns finish
  before closing the board. Closing checks for active turns and unmerged work,
  releases the seats, and archives the board with history intact (`board reopen`
  reopens it without replaying old mail; `board list` shows active boards and
  `--all` includes inactive and archived ones). Keep any evidence you need
  outside the scratch directories.

```sh
agent board run --board BOARD --stop --drain
agent board close --board BOARD
```

  Releasing an author removes its worktree and branch. It refuses while they
  hold work you have not merged, and says how to keep or discard it.
  When close lists blockers, resolve them and retry. A drain leaves mail,
  sessions and worktrees in place for later.
- Tell the user what was built, what was verified, and what is left.
