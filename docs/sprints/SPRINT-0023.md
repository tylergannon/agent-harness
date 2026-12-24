# Sprint 0023: A Zig `agent` turn prints one document on stdout

Chapter: `CHAPTER-0002` - [The headless Zig harness](../chapters/CHAPTER-0002-headless-zig-harness.md)

## Pyramid Index

- **L0** — Claude Code runs `agent` and reads the session, the command to continue it, and the answer or the failure, all from stdout.
- **L1**
  - [What to build](#what-to-build): five things.
  - [What to prove](#what-to-prove): six real runs.
  - [Order of work](#order-of-work): three steps, one pull request.
- **L2** — [Things to get right](#things-to-get-right) · [Not in this sprint](#not-in-this-sprint) · [how the plan was reached](drafts/SPRINT-0023-MERGE-NOTES.md)

## Why

The Zig CLI's first user is a coding agent. Today a turn prints the bare answer on stdout and puts the session ID, the resume command and every error on stderr. A failed turn prints nothing on stdout at all. The caller has to read two streams and guess.

## What to build

**1. A turn prints everything the caller needs on stdout.** Stderr is empty.

```
$ agent --model astra 'Write fib.py that prints the first 15 Fibonacci numbers, run it, report the last one.'
session: session_3c7f…
access: full
resume: agent --resume session_3c7f… --access full 'PROMPT'
answer:
The last number is 377.
```

The first three lines print before the provider starts. The answer is printed exactly as the model wrote it and is the last thing in the output. `agent` blocks until the turn ends.

**2. A failure prints why, in the same place.**

```
$ agent --model nosuch 'hi'
error: Unknown model 'nosuch'. Run agent models.
status: not_found
```

`status` is one word: `usage`, `not_found`, `busy`, `closed`, `idle`, `timeout`, `interrupted` or `failed`. If the session already exists, its three head lines come first. Exit codes are 0 for success, 1 for failure and 2 for a mistake in the command. With `--json`, a failure prints a JSON object with `error` and `status`.

**3. `agent status ID` shows one session.** It replaces `inspect`.

```
$ agent status session_3c7f…
session: session_3c7f…
status: idle
asked: Write fib.py that prints the first 15 Fibonacci numbers…
resume: agent --resume session_3c7f… --access full 'PROMPT'
answer:
The last number is 377.
```

`status` is `running` while a turn is in progress, then `idle`. A session whose turn was killed shows `interrupted`.

**4. `agent sessions`, `models` and `roles` print short tables.**

```
$ agent sessions
sessions[2]{id,status,provider,model,created,workdir}:
  session_ebb5…,running,claude,claude-fable-5-2,2026-12-23T17:36:15Z,/home/t/src/x
  session_3c7f…,idle,codex,gpt-6.3-astra,2026-12-23T17:34:53Z,/home/t/src/x
```

`--json` on these three commands prints exactly what it prints today.

**5. Stopping the command stops the agent.** When `agent` receives `SIGTERM`, `SIGINT` or `SIGHUP`, the provider underneath stops within a second and the turn is recorded as interrupted. Nobody wants a cancelled turn's output, so nothing is recovered and the session is not continued.

## What to prove

Run the built `zig/zig-out/bin/agent` by hand, with Fable 5.2 and Astra 6.3, in a scratch project with its own state directory. Read each result directly. Tests passing is not proof.

1. **A turn works.** On each model, ask for `fib.py` to be written and run. Stdout shows the three head lines and the right answer. Stderr is empty. The file exists and prints the numbers.
2. **The resume line works.** Copy it, replace `PROMPT` with a question about the earlier turn, run it. The model answers from memory.
3. **The answer is untouched.** Ask for several paragraphs with a code block. The bytes after `answer:` are identical to the answer saved for that run.
4. **Failures are readable.** An unknown model, a second turn on a busy session, a real provider error and an unknown flag each print `error` and `status` on stdout with the right exit code. Repeat one with `--json`.
5. **Status, lists and stop work on a live turn.** While a turn runs a long command: `agent status ID` says `running` and `agent sessions` lists it. Send `SIGTERM`. `agent` exits within a second, the provider's processes are gone, and `status` says `interrupted`. Do this on Claude and on Codex.
6. **Claude Code can use it cold.** A fresh Claude Code session is told only: "use `agent` to have Codex write and run fib.py". It reports the right answer. Its transcript shows it never read stderr and never ran a second command to find the session ID. Then have it start a turn in the background and stop it, and check the provider stopped.

Write what was run and what was seen in `docs/sprints/SPRINT-0023-EVIDENCE.md`, along with the list of places where calling `agent` took more shell than it should.

## Order of work

One pull request into `dev`. It includes the `codec` rename already in this worktree.

1. **The turn and its failure** (items 1 and 2). Mostly `zig/src/main.zig`: where the result is printed, where errors are printed, and the help text. Run proofs 1 to 4.
2. **Status and lists** (items 3 and 4). `zig/src/inspect.zig` and `main.zig`.
3. **Stop** (item 5). First measure how long a stop takes today on a real turn. It may already be fast enough. Change only what the measurement shows is needed. Run proof 5.

Then run all six proofs on the final build, update `zig/README.md` and the feature grid, and open the pull request.

## Things to get right

- **Print the `resume` line as plain text.** The TOON encoder would wrap a shell command in quotes and break copy and paste. Everything else in the head goes through the encoder.
- **Add nothing to the answer,** including a final newline.
- **`agent inspect ID` must not start a turn.** Once `inspect` is gone the word would be read as a prompt. Make it an error that names `agent status ID`.
- **`running` comes from the session's lock,** which the kernel frees however the process dies. No new stored state.
- **`--output-schema` still prints only the answer** on stdout, with the head on stderr. `--events` is unchanged.

## Not in this sprint

- Board, `secret` and config commands. Their output is untouched.
- The home view for bare `agent` (issue 100) and plugins for the upstream tools (issue 101).
- Running several models in one call, detaching a turn, or returning early.
- Codex and Antigravity as the caller.
- Go and Rust.

Two bugs found while planning go to issue 98: `board read --limit` prints a cursor that skips messages, and a use-after-free when the final save of a turn fails.
