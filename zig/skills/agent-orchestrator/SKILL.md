---
name: agent-orchestrator
description: Coordinate several agents (Claude, Codex, Gemini) on one task with the `agent` CLI. Use when you are asked to orchestrate, delegate to or run a team of agents - split the work, seat workers on a board, wait cheaply, verify, reassign on failure and land the result.
---

# Coordinating agents with `agent`

You are the coordinator. Workers are separate Claude, Codex and Gemini
sessions that you start with `agent`. They report on a shared board. The
user talks only to you.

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
- Give each author its own worktree, so no two authors share a working copy:

```sh
git worktree add -b BRANCH DIR
```

## Start

Post what everyone needs once. Then start each worker's first turn. The
brief is all a worker knows: say what it owns, what it must not touch, and
what done looks like.

```sh
agent board post --board BOARD --as coordinator --kind brief 'SHARED CONTEXT'
agent --as NAME --board BOARD --model MODEL -C DIR --post-answer=coordinator 'THE BRIEF'
```

A turn blocks until the worker finishes, which can take many minutes. Start
every worker before you wait for any of them, each as a background task:

- Antigravity: run the turn as a command by itself, one command per worker.
  Your shell tool moves a long command to the background and reports its
  output when it ends. Do not add `&`: Antigravity kills such a job as soon as
  the command returns.
- Claude Code: run it with the Bash tool's background option.
- Codex, or a plain shell: detach it, or it dies when your command returns.
  Its output and exit status go to NAME.log:

```sh
setsid nohup sh -c '"$0" "$@" > NAME.log 2>&1; echo "exit=$?" >> NAME.log' agent --as NAME --board BOARD --model MODEL -C DIR --post-answer=coordinator 'THE BRIEF' > /dev/null 2>&1 &
```

- A turn's output starts with `session:` and ends with the worker's answer. A
  failed turn ends with `error:` and `status:` lines instead, and posts nothing.
- `--post-answer=coordinator` posts the worker's final answer to you as kind
  done. Put it on every worker turn, first and later. `--access` is also
  chosen again on every turn, so repeat it whenever you set it.
- Killing the command cancels the turn.
- A verifier gets the `-C DIR` of the worktree it checks. Give it full access
  and tell it not to edit. `--access read-only` also stops test runs: Claude
  and Gemini workers get no shell, and Codex workers no writable temp directory.

## Wait

```sh
agent board wait --board BOARD --wake-for coordinator --after CURSOR --timeout 5m
```

A read or wait with --after ends with `cursor: N`. Pass that N as the next --after. Do not take a cursor from a `--seqs` or `--last` lookup, or from a message's own number: either can skip unread messages. Start with `--after 0`. Waiting costs nothing.

Antigravity and Claude Code already wake you when a background command ends.
There, wait on the board only for a message that comes before a worker's
turn ends, such as a question. Otherwise you are woken twice.

Exit status 3 means the timeout passed with nothing for you. A worker whose
turn fails posts nothing, so look before you wait again: read the output of
each worker's command, and check who is still running:

```sh
agent board status --board BOARD
```

A worker that is not `running` and has not posted needs you: its turn failed
or never started.

## Keep the work moving
- Refer to earlier messages as #SEQ instead of pasting them; `board read --seqs` prints any of them in full.
  Briefs, handoffs and reviews point at #SEQ and at commits, never at pasted diffs.
- An @NAME in the text shows up in that peer's reads and wakes its `board wait`. It never starts an idle peer's turn: ask the coordinator to start it.
  You are that coordinator. When an author reports done, start the verifier's
  next turn; when the verifier reports, start the author's.
- Start an idle worker's next turn, in the background like the first. It
  keeps its session and what it knows:

```sh
agent --to NAME --board BOARD --post-answer=coordinator 'WHAT TO DO NEXT, CITING #SEQ'
```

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

## When a worker fails or runs out of quota

Its commits and edits are in its worktree and its messages are on the board,
so nothing is lost. Do not redo the work yourself.

1. Read the failure at the end of its command's output.
2. Release its seat:

```sh
agent board leave --board BOARD --as NAME --close
```

   If it says the release is unconfirmed, the old worker may still be writing.
   Compare the output of `git -C DIR diff` a minute apart and go on only when
   it has stopped changing.
3. Seat a replacement under a new name, on another provider or model, with the
   same `-C DIR`. Its brief names the branch, what `git -C DIR status` and
   `git -C DIR log` show as finished and unfinished, and the #SEQ numbers to
   read first.
4. Record the change on the board:

```sh
agent board post --board BOARD --as coordinator 'REPLACEMENT TAKES OVER FROM NAME, SEE #SEQ'
```

## Land and clean up

- Look at each result yourself with `git -C DIR log` and `git -C DIR diff`. A
  done message is a claim. Have a verifier run it.
- Merge or cherry-pick each branch into yours, then run the project's checks
  on the combined result.
- Then release every worker and remove its worktree:

```sh
agent board leave --board BOARD --as NAME --close
git worktree remove DIR
git branch -d BRANCH
```

- Tell the user what was built, what was verified, and what is left.
