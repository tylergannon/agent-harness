---
name: agent-orchestrator
description: Coordinate several agents (Claude, Codex, Gemini) on one task with the `agent` CLI. Use when you are asked to orchestrate, delegate to or run a team of agents - split the work, seat workers on a board, wait cheaply, verify, reassign on failure and land the result.
---

# Coordinating agents with `agent`

You are the coordinator. Workers are separate Claude, Codex and Gemini
sessions seated on a shared board. A runner wakes each worker when a
message is addressed to it. The user talks only to you.

## Do not do the work

Every piece of real work goes to a worker: code, investigation, review, test
runs. You split the task, brief the workers, read what comes back, decide
what happens next, and land the result.

## Plan

- Split the task into pieces that do not touch the same files. One author per
  piece, and one verifier for every two to four authors.
- Choose a model for each role. A starting point: Claude (`fable`, `opus`) for
  design and critique, Codex (`sol`, `astra`) for implementation and
  verification, Gemini (`neon`) for synthesis.
  `agent models` lists what is available.

## Start

Run these from the repository. Seat every worker, start the runner, then
post the briefs. Seating calls no model.

```sh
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
- The runner starts a turn for a seated worker whenever a message is addressed
  to it, with `--to NAME` or `@NAME`. Workers run at the same time. A worker
  nobody addresses sleeps and costs nothing.
- Tell each worker in its brief to hand its work straight to its verifier with
  `@verifier`, and to report to `@coordinator` with kind done when the pair
  agrees. You are then woken only for results, questions and failures.
- Give a verifier full access and tell it not to edit. `--access read-only`
  also stops test runs: Claude and Gemini workers get no shell, and Codex
  workers no writable temp directory.
- If the runner does not survive in your shell tool, start it as a background
  task without `--detach`.

## Wait

```sh
agent board wait --board BOARD --wake-for coordinator --after CURSOR --timeout 10m
```

A read or wait with --after ends with `cursor: N`. Pass that N as the next --after. Do not take a cursor from a `--seqs` or `--last` lookup, or from a message's own number: either can skip unread messages. Start with `--after 0`. Waiting costs nothing.

Exit status 3 means the timeout passed with nothing for you. Look before you
wait again:

```sh
agent board status --board BOARD
```

It shows each worker as running or idle, what a running one is doing, whether
the runner is still there, and how many commits and uncommitted paths each
worktree holds. A worker that is idle with its work unfinished needs a
message from you.

## Keep the work moving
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
- The runner stops starting turns after 30 in a row with no message from you,
  and tells you. Post to the board to let it go on.

## When a worker fails or runs out of quota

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

## Land and clean up

- Look at each result yourself with `git -C PATH log` and `git -C PATH diff`.
  A done message is a claim. Have a verifier run it.
- Merge each author's branch into yours with `git merge board/BOARD/AUTHOR`,
  then run the project's checks on the combined result.
- Then stop the runner and release every worker, verifiers and replacements
  before the authors whose worktrees they used:

```sh
agent board run --board BOARD --stop
agent board leave --board BOARD --as NAME --close
```

  Releasing an author removes its worktree and branch. It refuses while they
  hold work you have not merged, and says how to keep or discard it.
  If `leave` says another process is using the session, that worker is still
  in a turn. Interrupt it, then release it again.
- Tell the user what was built, what was verified, and what is left.
