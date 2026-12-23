# Sprint 0023 Intent: Make the Zig `agent` CLI an axi for Claude as the caller

## Seed

The owner and the orchestrator settled the output contract in conversation. The owner's go-ahead: "yeah sounds good and we'll use Fable 5.2 and Astra 6.3." The contract below is the seed. Items under "Locked decisions" are decided. Drafts plan how to build and prove them; they do not reopen them.

The Zig CLI is an [axi](https://axi.md): a command-line tool whose first user is a coding agent. Today it follows the opposite convention. Its help says "Stdout carries only the result. Stderr carries progress, paths and errors." A calling agent gets the bare answer on stdout, the session ID and resume command on stderr, and on failure nothing on stdout at all.

This sprint rewrites that promise for the case where Claude Code is the caller. Codex and Antigravity as callers are studied in their own sessions later.

## Planning Lanes

Claude (Fable 5.2, `claude-fable-5-2`) and Codex (Astra 6.3, `gpt-6.3-astra`), both called through `zig/zig-out/bin/agent` as `AGENTS.md` requires. Gemini is off.

## Locked decisions

1. **`agent 'PROMPT'` blocks until the turn ends.** No early return and no detach. Measured on Claude Code 2.1.355: a command that outlives its time limit receives no signal, is moved to the background by Claude Code, and Claude is notified when it exits. So blocking is the natively correct behaviour for Claude.
2. **A turn prints the result, not the event stream.** Stdout is:

   ```
   session: session_3c7f…
   access: full
   resume: agent --resume session_3c7f… --access full 'PROMPT'
   answer:
   <the answer, verbatim, to the end of output>
   ```

   The header lines print as soon as they are known. The answer is not escaped, quoted or truncated, and nothing follows it. Stderr is empty unless `--events` was given.
3. **A failed turn prints the same header, then `error:` and `status:`, on stdout.** `status` is one word from a short fixed list. Proposed: `usage`, `busy`, `idle`, `timeout`, `interrupted`, `cancelled`, `not_found`, `closed`, `failed`. Drafts may adjust the list with reasons.
4. **A termination signal means stop.** Measured: Claude Code sends `SIGTERM` only when the model deliberately stops a command, then kills it about one second later. On `SIGTERM`, `SIGINT` or `SIGHUP`: stop the provider process so it stops spending tokens, mark the turn interrupted, exit. Do not try to recover partial output. A cancelled turn is one whose output nobody wants.
5. **`--json` prints the full JSON object, on success and on failure.** A failure object carries `error` and `status`.
6. **`--output-schema` prints the bare answer on stdout** in the shape asked for, with every other detail on stderr. No envelope. Library callers already get this through `result.output` and `agent.codec.Json(T).decode`.
7. **Exit codes are 0, 1 and 2**: success, failure, usage mistake. Today's 2 (steer or interrupt target is idle) and 3 (`board wait` timed out) become 1 with the reason in `status`.
8. **Lists are trimmed TOON tables by default** (`sessions`, `models`, `roles`, the `board` commands). `--json` keeps every field. The hand-written plain-text layouts go away: two formats, not three.
9. **`agent status ID`** prints session-specific detail for one session as TOON: status (`running` or `idle`), what it was asked, and the answer if it has finished. A minimal version belongs in this sprint. It takes the place of `inspect`.
10. **`--events` is unchanged**: opt-in JSON lines on stderr, for programs that parse events.
11. **One contract for every caller.** Only two things may vary by detected caller: how long `agent` waits before handing back (for Claude: forever) and the wording of hints. Format, field names and commands never vary.

## Not in this sprint

- The home view for bare `agent` and the slim session store: issue #100.
- Plugins for the upstream tools: issue #101.
- Detaching a turn, `agent wait`, and early return. No caller is known to need them yet.
- Codex and Antigravity as callers.
- Go and Rust.
- The Claude turn-end and steering work from issue #98.

## Context

- **State of the worktree.** Branch `claude/agent-harness-issue-98-002d07`, based on `origin/dev` at `7b8daf5`. It carries one uncommitted change: the JSON package was renamed to `codec` and pinned at `bd47104`; `Codec(T)` is now `Json(T)`. That build passes `zig build check` in Debug and ReleaseSafe and real Claude and Codex turns. Plan on top of it.
- **TOON encoder.** `agent.codec.Toon(T).encode(writer, value)` and `encodeWithOptions(writer, value, .{ .absent_as_null = true })`. It writes the TOON form of what `Json(T).encode` writes. Measured on a real ten-session list: 2,862 bytes as JSON, 1,951 as a TOON table of all twelve fields, 1,772 as today's plain text. A table needs every row to have the same keys, so the trimmed list rows need their own small types, separate from the JSON contract types. A string with line breaks is written on one line with escapes, which is why the answer is printed verbatim and not as a TOON field.
- **Where output leaves today** (`zig/src/main.zig`): `Output` (around line 367) writes stderr lines and events; `Output.finished` prints "Posted seq" and "Resume with"; the turn's delivery is around line 2183 (`RunResult` under `--json`, else the bare answer); `main` (line 1158) maps `error.SessionIdle` to exit 2 and `error.WaitTimeout` to exit 3 and prints failures through `explainError`; `discover` (around line 1361) prints `sessions`, `inspect`, `models`, `roles`. `zig/src/inspect.zig` holds `SessionList` and the text formatters.
- **What axi says** (from its `SKILL.md`): stdout carries all structured output the agent consumes, including errors and suggestions; "Never mix progress messages into stdout"; exit codes 0, 1, 2; reject unknown flags with exit 2; mutations are idempotent and no-ops exit 0; long text fields in detail views are truncated to a preview with the total size and a `--full` hint. It says nothing about how to print multi-line text.
- **Caller habits, counted from transcripts on this machine.** Claude Code started 29 turns: 16 in the foreground (15 with a raised time limit) and 13 in the background, with about one status check per five turns. Codex made about two checks per turn. Small sample, pattern-matched.

## Pyramid Index

- L0: Make every command of the Zig `agent` CLI print one ordered, agent-readable document on stdout, proven by real Claude and Codex turns with Claude Code as the caller.
- L1:
  - A turn prints a header and the verbatim answer; a failure prints the same header and a structured error.
  - Lists become trimmed TOON tables, with `--json` for full fields.
  - Exit codes collapse to 0, 1 and 2; a termination signal stops the turn.
  - `agent status ID` gives detail for one session.
  - Proof is live: real models, non-trivial tasks, observed directly.
- L2:
  - [Locked decisions](#locked-decisions) for the contract.
  - [Context](#context) for where the code prints today and what the encoder does.
  - [Success Criteria](#success-criteria) for the proof.
  - [Open Questions](#open-questions) for what drafts must settle.

## Semantic Index

**Available** for the archived Zig prototype. Entrypoint: `inspiration/index/README.md`; topic map: `inspiration/index/topics.md`. The row "Send a prompt, read stdout and find the resume command" routes to `inspiration/index/sources/cli.md` and `sources/session.md`. The owner recalls that the archived version already printed the access level in its resume command. Use the index to check how it shaped its output; do not port it.

The Rust index (`docs/rust-index/README.md`) describes another implementation and is not needed here.

Prior art retrieved by the orchestrator: none beyond the pointers above. Drafting agents should read the `cli.md` route before proposing the printing design.

## Chapter Context

`CHAPTER-0002` - The headless Zig harness (`docs/chapters/CHAPTER-0002-headless-zig-harness.md`), active. Its "Configuration and CLI" section describes the CLI as the path to becoming the distributed `agent` command. This sprint changes that CLI's output contract and belongs there. The chapter text may need one sentence updated where it describes stdout and stderr.

## Recent Sprint Context

- SPRINT-0020: durable Zig sessions for Codex and Claude.
- SPRINT-0021: show what Claude and Codex did and what each turn cost (events and usage).
- SPRINT-0022: choose Claude or Codex by model, role or caller. It introduced caller detection (`AGENT_CALLER`), which this sprint reuses, and resolves access on each turn.

Issue #98 is the open bug list from live validation. This sprint settles two of its items: `--json` prints nothing on failure, and exit code 1 covering too many outcomes. It also settles the closed-stderr abort for ordinary turns, since stderr is no longer written to by default.

## Relevant Codebase Areas

- `zig/src/main.zig`: argument parsing, `Output`, delivery, `explainError`, `main`, `discover`, help text, board command printing.
- `zig/src/inspect.zig`: `SessionList`, session inspection, text formatters.
- `zig/src/board.zig`: board records and the board commands' output.
- `zig/src/store.zig`: `Run`, `Session`, `store.line`.
- `zig/src/process.zig` and the provider modules (`claude.zig`, `codex.zig`, `codex_app_server.zig`, `agy.zig`): where a signal has to stop the provider process.
- `zig/README.md`, `README.md` feature grid, the `help` and `board_help` literals.

## Constraints

- Follow `AGENTS.md`. In particular: work is done only when demonstrated with the real binary, real models and real tokens, observed directly and not through an automated proof; build the working path before edge cases; no speculative features; no defensive machinery; closed tagged unions and simple comptime over frameworks; `std.Io` by default.
- Zig only. Never hold or shape this work for Go or Rust.
- Keep designs simple. A cancelled turn needs no bookkeeping beyond "interrupted".
- Do not add a feature nobody is known to use. If a part of the contract has no caller, say so and leave it out.
- All agent-to-agent calls go through `zig/zig-out/bin/agent`.
- Refer to issue-98 items by a short title, with the ID after it in brackets.

## Success Criteria

Each is shown by running the built binary, with Claude Code as the calling agent where a caller matters.

1. A Claude turn and a Codex turn that each write and run `fib.py` print the header and the correct answer on stdout, with empty stderr, exit 0.
2. Copying the printed `resume` line continues the session, and the model answers a follow-up about the earlier turn.
3. A turn with a multi-paragraph answer containing a code block prints it byte for byte.
4. A forced failure (for example an unknown model, a busy session, and a provider error) prints `error:` and `status:` on stdout, exits 1, and with `--json` prints a JSON failure object.
5. An unknown flag prints `error:` and a `help` line on stdout and exits 2.
6. Stopping a running turn the way Claude Code does (`SIGTERM`) ends the provider process within the one-second window, and the session shows as interrupted.
7. `agent sessions` prints a trimmed TOON table that is smaller than today's plain text for the same sessions; `--json` output is unchanged.
8. `agent status ID` reports `running` during a turn and `idle` with the answer after it.
9. A Claude Code session, told only to "use `agent` to have Codex write and run fib.py", completes the task and reports the answer without reading stderr and without a second command to find the session ID.

## Open Questions

1. Which commands besides a turn print lines on stderr today (session and run paths, "Posted seq", "Closed", steer and interrupt acknowledgements), and where does each go under the new contract?
2. What exactly are the trimmed columns for `sessions`, `models`, `roles` and each `board` command?
3. How is the turn output built so the header can print early and the answer verbatim, without a second hand-rolled format drifting from the TOON encoder?
4. What does `--result-file` contain now: the whole stdout document, or the answer?
5. How does each provider route stop on a signal within one second, and what does the session look like afterwards on each?
6. What is the smallest useful `agent status ID`, given that the slim store (issue #100) is not built yet?
7. Does `inspect` stay as an alias, or go?
8. Which existing tests encode the old contract, and what replaces them?
9. How should the work be split into pull requests so that each one is demonstrable by itself?
10. Is the `status` word list right?
