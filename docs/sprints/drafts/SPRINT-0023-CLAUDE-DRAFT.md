# Sprint 0023 (Claude draft): Every Zig `agent` command prints one document on stdout

Chapter: `CHAPTER-0002` - [The headless Zig harness](../../chapters/CHAPTER-0002-headless-zig-harness.md)

Draft by Claude (Fable 5.2) from [the intent](SPRINT-0023-INTENT.md). Line numbers refer to this worktree: `origin/dev` at `7b8daf5` plus the uncommitted `codec` rename. The locked decisions are taken as given and cited as "decision N". Issue-98 items are cited by title with the ID in brackets.

## Pyramid Index

- **L0** — A coding agent that runs any `agent` command reads one ordered document on stdout and an exit code of 0, 1 or 2. It needs no second command and never reads stderr.
- **L1**
  - A turn prints `session`, `access`, `resume`, then the answer verbatim. A failure prints the same head, then `error` and `status`.
  - A termination signal kills the provider inside Claude Code's one-second window.
  - Lists are trimmed TOON tables. `agent status ID` replaces `inspect`.
  - Four pull requests, each proven with real Fable 5.2 and Astra 6.3 turns.
- **L2** — [Examples](#use-cases) · [Document and layouts](#the-document) · [Where each line goes](#where-each-line-goes) · [Status words](#status-words-and-exit-codes) · [Signals](#stopping-on-a-signal) · [Tables and columns](#lists-and-agent-status-id) · [Work order](#implementation-plan) · [Proof](#definition-of-done) · [Answers to the intent's questions](#open-questions)

## Overview

Today a calling agent gets the bare answer on stdout and everything else on stderr. I ran the current build to confirm the starting point:

- `agent --bogus hi` prints its message on stderr, prints nothing on stdout and exits 1.
- `agent sessions` printed 2,580 bytes of hand-formatted text for 14 sessions. The JSON was 4,155 bytes.
- When a turn is cancelled, the provider's process group gets `SIGTERM` and then up to 2 s before `SIGKILL` (`process.zig:114`). Claude Code kills `agent` after about 1 s. `SIGHUP` is not handled at all.

The sprint moves every command to one stdout document, written by `agent.codec.Toon(T)` and not by hand. It then fits signal handling to the measured window, replaces the three list formats with two, and adds `agent status ID`.

Nothing in the library API changes. `root.zig` exports stay as they are, and library callers keep `result.output`.

## Use Cases

**A turn that works.** `session` and `access` print before the provider starts. `resume` prints when the turn ends.

```
$ agent --model astra 'Write fib.py that prints the first 15 Fibonacci numbers, run it, report the output.'
session: session_3c7f…
access: full
resume: '/home/t/bin/agent' --state-dir '/home/t/.agent' --resume session_3c7f… --access full 'PROMPT'
answer:
fib.py prints 0 through 377, one per line.
```

**Commands that fail.**

| Command | Stdout | Exit |
| --- | --- | --- |
| `agent --bogus hi` | `error: "Unknown option '--bogus'. …"`, `status: usage`, `help: agent --help` | 2 |
| `agent --model nosuch hi` | `error: …`, `status: not_found` | 1 |
| `agent --resume ID hi` while a turn runs | `error: …`, `status: busy` | 1 |
| A provider error after launch | `session`, `access`, `resume` if the session can continue, `error`, `status: failed` | 1 |
| The same with `--json` | `{"status":"failed","error":"…","session_id":"…",…}` | 1 |
| `SIGTERM` during a turn | `session`, `access`, `error`, `status: interrupted` | 1 |

**Lists and status.**

```
$ agent sessions
sessions[2]{id,status,provider,model,created,workdir}:
  session_ebb5…,running,claude,claude-fable-5-2,"2026-12-23T17:36:15Z",/home/t/src/x
  session_0e93…,idle,codex,gpt-6.3-astra,"2026-12-23T17:34:53Z",/home/t/src/x

$ agent status session_0e93…
session: session_0e93…
status: idle
access: full
asked: Write fib.py that prints the first 15 Fibonacci numbers…
resume: '/home/t/bin/agent' --state-dir '/home/t/.agent' --resume session_0e93… --access full 'PROMPT'
answer:
fib.py prints 0 through 377, one per line.
```

## Architecture

### The document

Each command prints one TOON object. A turn and `agent status ID` may end it with a line that reads `answer:`. Everything after that line, to the end of stdout, is the answer. That line is the only text in the contract not produced by the encoder.

I ran the pinned encoder (`zig-pkg/codec-…JXyRZ/src/toon.zig`) on the proposed shapes:

- A struct of `session`, `access` and `resume` encodes as exactly the three lines in decision 2. A root object is `key: value` lines with no wrapper, so two objects written one after the other are still one object.
- A string holding a comma, a colon or a line break is quoted and escaped onto one line. `error` values are usually quoted. The answer never goes through the encoder.
- An empty list prints as `sessions: []`.

A turn is three small CLI-side structs in `main.zig`, each encoded by `Toon(T)` with absent fields left out:

| Struct | Fields | Printed |
| --- | --- | --- |
| `Opening` | `session`, `access` | After the run is admitted and before the provider starts, where `output.announce` is called today (`main.zig:2131`). Flushed at once. |
| `Ending` | `posted`, `warning`, `resume` | When the turn succeeds, followed by `answer:` and the answer bytes. |
| `Failure` | `resume`, `error`, `status`, `help` | When any command fails. |

`resume` prints at the end and not with the opening. Whether a session can continue is known only when the turn is over (`resumable`, `main.zig:2214`), and a resume line that does not work is worse than none. The order in decision 2 is preserved. A caller that loses the tail still has the session ID and can run `agent status ID`.

The `resume` value is today's `command` or `peerCommand` (`main.zig:297-317`) with two changes: `--access LEVEL` is always present, and `'PROMPT'` is appended. It keeps the real executable path and `--state-dir`. Sprint 0022 had to correct a wrong executable in this hint, and `AGENTS.md` notes that the installed `agent` can be a different implementation.

The answer is `result.output` written directly, with one newline added only if it does not already end in one. `posted` carries the board sequence number that `--post-answer` produced.

Three layouts, chosen once from the flags and held as an enum on `Output`:

| Flags | Stdout | Stderr |
| --- | --- | --- |
| none | The document | Empty |
| `--json` | One JSON object at the end, on success and on failure | Empty |
| `--output-schema` without `--json` | The bare answer | `Opening`, then `Ending` or `Failure` |
| `--events` added to any of these | Unchanged | JSON lines as today. With `--output-schema` they replace the head, since `run_started` and `run_finished` already carry the session and the resume command. |

The JSON success object is today's `RunResult` (`main.zig:216-230`), unchanged. The failure object is a second struct, `RunFailure`: `status`, `error`, then the `RunResult` fields that are known, without `output`. A usage mistake prints `{"status":"usage","error":"…","help":"…"}`. `--json` is looked for in argv before parsing, so a mistake in an earlier flag is still reported as JSON.

`--result-file` holds stdout from the answer onward: the answer by default and with `--output-schema`, and the JSON object with `--json`. A file left by an earlier run is removed when the path is resolved (`resultPath`, `main.zig:1786`), so a failed turn cannot leave an old answer behind. Without `--json` a failed turn writes no file. With `--json` it writes the failure object. This follows the fix already decided in "`--json` prints nothing on failure" [V-03].

### Where each line goes

| Today | Source | New place |
| --- | --- | --- |
| `Session …`, `Run …`, `Events …` paths on stderr | `Output.announce`, `main.zig:398` | `session:` and `access:` on stdout. Paths stay in `run_started` under `--events`. |
| `Resume with …` on stderr | `Output.finished`, `main.zig:425` | `resume:` |
| `Posted seq N` on stderr | `main.zig:424` | `posted: N` before `resume:` |
| Provider stderr lines and diagnostics on stderr | `Output.emit`, `.none` branch, `main.zig:375-379` | Not printed. They remain in `events.jsonl` and `--events`. On failure the provider's last message is part of `error:`. |
| `Incomplete events.jsonl` warning | `Sink.warn`, `main.zig:481` | Not printed. `run.json` already records `storage_warning`. |
| Board write failed after the answer | `Seat.warn`, `main.zig:1752` | `warning:` before `resume:` |
| Every failure message on stderr | `main`, `main.zig:1163-1173` | `error:` and `status:` on stdout |
| `Closed ID (release)` and its warning on stderr | `Output.closed`, `main.zig:429` | stdout: `session`, `status: closed`, `release`, `warning` |
| Three `board leave --close` notes on stderr | `closePeer`, `main.zig:1484-1498` | `note:` in the `board leave` document |
| `Posted seq N from NAME` on stdout | `main.zig:1444` | `seq: N`, `from: NAME` |
| `Left board B as NAME (seq N)` on stdout | `main.zig:1470` | `board`, `peer`, `seq` |
| `status: detail` receipt on stdout | `control`, `main.zig:1864-1872` | The same receipt through `Toon(ControlReceipt)` |
| `Created PATH` or `Config already exists at PATH` | `main.zig:1915` | `config: PATH`, `created: true` or `false` |
| `Cannot write --result-file …` after the answer | `main.zig:2205-2211` | A failure document. The answer is not printed. `error` names `agent status ID`, which prints it. |

Not changed: `--help`, `--version`, `--explain` (one JSON object) and the hidden-input prompt of `agent secret set`, which stays on stderr because it is typed at by a person.

### Status words and exit codes

One closed enum, `Status`, in `main.zig`. One function, `statusOf(err)`, next to `explainError` (`main.zig:1064`) maps every error to a word. The exit code is 2 for `usage` and 1 for every other word.

| Word | Meaning | Examples |
| --- | --- | --- |
| `usage` | The command can never work as written. Change the command. | `UnknownOption`, `UnexpectedArgument`, `MissingPrompt`, `InvalidEffort`, `WorkdirConflict` |
| `not_found` | A named session, model, role, board, peer, secret or file does not exist | `UnknownModel`, `MissingRole`, `SessionNotFound`, `PeerNotFound` |
| `busy` | Another process holds the session. Retry later. | `SessionBusy`, `ThreadBusy` |
| `closed` | The session is retired | `SessionClosed`, `SessionClosing`, `ThreadArchived` |
| `idle` | No turn is running | `SessionIdle` (exit 2 today) |
| `timeout` | A wait ran out | `WaitTimeout` (exit 3 today), `IdleTimeout` |
| `interrupted` | The turn was stopped, or an earlier stopped turn is unresolved | `Cancelled`, `TurnInterrupted`, `SessionPending` |
| `failed` | Anything else | `ClaudeFailed`, `CodexFailed`, `ProviderLaunchFailed` |
| `running` | A turn is in progress | Printed only by `sessions` and `status ID` |

Changes to the proposed list, with reasons:

- **`cancelled` is dropped.** Issue 98 used it for "stopped and cannot continue" and `interrupted` for "stopped and can continue". The presence of the `resume:` line already says which, and decision 4 itself calls the signal case interrupted.
- **`running` is added** because decision 9 needs it. `idle`, `closed` and `interrupted` mean the same thing as a failure reason and as a session state, so one list serves both.
- **`--steer` and `--interrupt` keep their receipt words** (`steered`, `interrupted`, `idle`, `unsupported`, `uncertain`, `control.zig:21`). The receipt is the steering contract, which this sprint does not touch. Only the exit code for `idle` changes, from 2 to 1.

The messages in `explainError` that say "Its messages precede this one" (`main.zig:1101-1106`) or point at `agent inspect` (`main.zig:1090`) are rewritten, because nothing precedes the error any more.

Decision 11 allows the wait and the hint wording to vary by caller. This sprint builds neither variation: every caller blocks until the turn ends, and hints are the same `help:` line. No printing code reads the detected caller. The Codex and Antigravity studies add the first use.

### Stopping on a signal

Three changes make the stop fit the window.

1. **`SIGHUP` is handled** like `SIGTERM` in `Signals` (`main.zig:1321-1345`), as decided in "SIGHUP does not close the turn" [V-02]. An inherited ignore stays ignored.
2. **Handlers are installed before the run is admitted**, not inside `execute` (`main.zig:2240`), as decided in "A signal just after admission leaves a run with no end record" [T-05]. A signal after `session:` has printed then always produces a failure document.
3. **The grace between `SIGTERM` and `SIGKILL` to the provider's group drops from 2 s to 400 ms** in `Posix.terminate` (`process.zig:109-126`). It is one constant for every caller of `terminate`. Each of them has already given up on the turn.

The signal handler itself is unchanged. It does an atomic load and one pipe write (`main.zig:1316`).

| Route | How it stops | Session afterwards |
| --- | --- | --- |
| Codex exec, Antigravity | The read loop sees the cancel within 20 ms (`process.zig:180-194`). The deferred `cleanup` kills the group. | The run stays unresolved. `status` is `interrupted`. No `resume:` line. |
| Claude Code | `converse` polls the cancel pipe and returns `Cancelled` (`claude.zig:482`). The deferred `cleanup` (`claude.zig:459`) kills the group. | The same |
| Pi | The loop checks the cancel between steps (`pi.zig:344`) and the HTTP read stops on it (`pi_http.zig:619`). A running shell tool's group is killed by the same `cleanup` (`pi_tools.zig:646`). | The same |
| Codex app-server | The daemon is shared and cannot be killed. `abandon` sends `turn/interrupt` (`codex_app_server.zig:972-985`). When the cause is a signal its wait is cut from 3 s plus 2 s to 500 ms. | The same. Whether the daemon confirmed is said in `error:`. |

The bookkeeping is what a cancel leaves today: `Attempt.fail` with `.unknown` keeps `pending` set (`store.zig:503-506`). Nothing is added. A session with a pending run and no live owner is shown as `interrupted`, and a later `--resume` fails with `status: interrupted` and the advice to start a new session.

This draft does not make a signal-stopped session resumable. See [the first question for the owner](#questions-for-the-owner).

### Lists and `agent status ID`

Each trimmed row is its own small struct beside the JSON type it is cut from, with a function that builds it from the full value. Rows are encoded with `absent_as_null` so a missing model does not break the table. The formatters in `inspect.zig:232-341` and `main.zig:1565-1574` and `1646-1661` are deleted.

| Command | Default output | `--json` |
| --- | --- | --- |
| `sessions` | `sessions[n]{id,status,provider,model,created,workdir}` | `SessionList`, with `status` added to each summary |
| `models` | `models[n]{family,version,id,provider,default}`, one row per version | `ModelList`, unchanged |
| `roles` | `roles[n]{name,model,effort,access}` | `RoleList`, unchanged |
| `board list` | `boards[n]: a,b` | Unchanged |
| `board read`, `board wait` | `messages[n]{seq,from,to,kind,text}`, then `cursor: N` | Unchanged lines |
| `board read --all-events` | Every record through the encoder, which writes mixed records as a list, then `cursor: N` | Unchanged lines |
| `board status` | `board`, `head_seq`, `peers[n]{name,state,last_outcome,provider,model,session_id}` | `BoardStatus`, unchanged |
| `board post`, `board leave` | See [the table above](#where-each-line-goes) | `post` unchanged. `leave` gains `--json` and prints its stored record, as decided in "`board leave` rejects `--json`" [P2-25]. |
| `secret list` | `secrets[n]{name,kind}` | Unchanged |
| `--close ID` | See the table above | The `session_closed` object, as decided in "`--close ID --json` is refused" [P2-03] |

`default` in `models` marks the version that the bare family name selects now, after pins. `created` is UTC to the second. In `board read`, a broadcast shows `to` as `all`.

Estimated with a script that follows the TOON quoting rules, on this machine's data: the six-column `sessions` table is about 2,270 bytes against 2,580 for today's text, and the five-column `models` table is about 1,820 against 2,194. The sprint measures the real encoder output.

**Telling running from stopped.** `status` needs to know whether a process still owns a pending run. The decided fix in "`sessions` and `inspect` cannot tell running from crashed" [V-13] is used as written: `store.ownerLive` opens `owner.lock` read-only, tries a shared lock and releases it at once. It is called only when `pending` is set.

| Session record | `status` |
| --- | --- |
| Not open | `closed` |
| No pending run | `idle` |
| Pending run, lock held | `running` |
| Pending run, lock free | `interrupted` |

**`agent status ID`** prints `session`, `status`, `access` of the latest run, `asked`, `resume` when the session can continue, `error` when the latest run failed, and then `answer:` with the answer when the latest run has one. `asked` is the first 200 bytes of the prompt, cut on a character boundary, with `asked_bytes` added when it was cut. After a finished turn this is the turn's own document plus two lines, so a caller that lost a background turn's output recovers it with one command. It shows no progress for a running turn, no run history and no file paths. `--json` prints today's `SessionInspection` with `status` added, and `prompt` and `output` added to `latest_run`.

`inspect` is removed with no alias.

### Zig design notes

- **Ownership.** `main` owns the stdout and stderr buffers on its stack for the whole invocation, as it does for stderr today (`main.zig:1159-1161`). `Output` borrows both writers. Header strings live in the invocation arena. The answer is written from `result.output` before `result.deinit` (`main.zig:2170`).
- **Errors.** One switch from error to `Status`, and the exit code from the status. No new error variants.
- **Closed choices.** `Status` and the layout are enums handled by `switch`. Row types are plain structs. No interface types.
- **Concurrency and cancellation.** No new threads or tasks. The cancel pipe and the provider poll loops are reused.
- **OS calls.** The shared lock goes through `Io.File.tryLock(io, .shared)` (`/usr/lib/zig/std/Io/File.zig:652`). `SIGHUP` goes through the same `std.posix.sigaction` call as the other two signals.

## Implementation Plan

Each phase is one pull request into `dev`, proven by itself with the built binary and real models before it is opened. Help text and `zig/README.md` change in the same pull request as the behaviour they describe.

### Phase 1: a turn prints one document

Files: `zig/src/main.zig`, `zig/README.md`.

- Add `Status`, `statusOf`, `Opening`, `Ending`, `Failure` and `RunFailure`. Give `Output` the stdout writer and the layout.
- Print `Opening` where `announce` is called. Replace the delivery block (`main.zig:2183-2211`) with `Ending` plus the answer. Remove the `.none` branch of `Output.emit`.
- Route every failure through one printer in `main` (`main.zig:1158-1175`). Derive the exit code from the status.
- Keep the provider's last failure message, or its last stderr line when there is none, in `Sink` (`main.zig:502-510`) and add it to `error:`.
- Change `command` and `handoff` to always print the access level and the `'PROMPT'` placeholder.
- Move `--close`, `--steer`, `--interrupt` and `--create-config` to their new output. Accept `--close ID --json`.
- Make `--result-file` hold the answer and remove a stale file when the path is resolved.
- Rewrite the Output and Exit status sections of `help` (`main.zig:93-110`).
- Proof: success criteria 1 to 5.

### Phase 2: a signal stops the turn

Files: `zig/src/main.zig`, `zig/src/process.zig`, `zig/src/codex_app_server.zig`, `zig/README.md`.

- Add `SIGHUP` to `Signals` and install it before `beginWithMeta` (`main.zig:2112`).
- Lower the grace in `Posix.terminate`. Give `CodexAppServer`'s `stop` a shorter budget when the cause is a cancel.
- First measure, on Claude Code 2.1.355 and Codex exec, how long each provider takes to exit after `SIGTERM` during a tool call. Choose the grace from that.
- Observe what Claude Code sends after its one second, to which processes, and whether it captures output written in that second.
- Proof: success criterion 6, with `SIGTERM`, `SIGINT` and `SIGHUP`, on both routes.

### Phase 3: lists and `status`

Files: `zig/src/inspect.zig`, `zig/src/store.zig`, `zig/src/main.zig`, `zig/README.md`.

- Add `store.ownerLive` and the `status` derivation. Add `status` to `SessionSummary`.
- Add the row types. Replace the formatters in `discover` (`main.zig:1360-1393`), `runBoard` (`main.zig:1405-1474`) and `runSecret` (`main.zig:1507-1549`).
- Replace the `inspect` verb (`main.zig:565`, `841-845`, `935-936`) with `status`. Keep the prompt and the output in `Latest` (`inspect.zig:433-457`).
- `board wait` on timeout prints a failure document with `status: timeout` and exits 1. Update `board_help` (`main.zig:139`).
- Let `board leave` take `--json` (`appliesTo`, `main.zig:644`).
- Proof: success criteria 7 and 8.

### Phase 4: Claude Code as the caller

Files: `zig/src/main.zig` (help only), `README.md`, `docs/chapters/CHAPTER-0002-headless-zig-harness.md`, `docs/sprints/SPRINT-0023-EVIDENCE.md`, `docs/sprints/ledger.yaml`.

- Run success criterion 9 from a fresh Claude Code session. Read its transcript. Fix whatever made it run a second command or read stderr. That is most likely help wording.
- Repeat criterion 6 by having that Claude Code session stop a background turn with its own stop tool.
- Replace the chapter sentence "Print the answer on stdout and diagnostics, session ID, and continuation command on stderr" (chapter line 47) with one that describes the stdout document.
- Update the README feature grid and record the evidence.

### Tests that encode the old contract

| Test | Change |
| --- | --- |
| "stderr tiers filter events and shorten only tool output" (`main.zig:438`) | The no-events case expects no output |
| "session handoff quotes paths and repeats restricted access" (`main.zig:319`) and "a board turn hands off by peer name" (`main.zig:335`) | Expect `--access` on every level and the placeholder |
| "commands, prompts and option values are told apart" (`main.zig:1014`) | `inspect` becomes `status` |
| "formatters print the key fields" (`inspect.zig:1080`) | Replaced: each trimmed list encodes as one table with the declared columns, including rows with no model |
| "a run result omits absent fields…" (`main.zig:232`) | Kept. A twin covers `RunFailure`. |

New unit tests where an obvious one exists: `statusOf` over the errors in the table, a turn document whose answer contains blank lines, a code fence and a line reading `answer:`, and `ownerLive` with a held and a released lock. None of them counts as proof.

## Files Summary

| File | Change |
| --- | --- |
| `zig/src/main.zig` | `Output`, the turn and failure documents, `Status`, exit codes, `Signals`, list and board printing, help |
| `zig/src/inspect.zig` | Trimmed row types, `status`, the status view's data. Formatters removed. |
| `zig/src/store.zig` | `ownerLive` |
| `zig/src/process.zig` | The termination grace |
| `zig/src/codex_app_server.zig` | A shorter stop when the cause is a signal |
| `zig/README.md`, `README.md` | Output contract, exit codes, `status`, signals, feature grid |
| `docs/chapters/CHAPTER-0002-headless-zig-harness.md` | One sentence |
| `docs/sprints/SPRINT-0023-EVIDENCE.md` | Commands, versions, session IDs and what was observed |

`claude.zig`, `codex.zig`, `agy.zig`, `pi.zig`, `board.zig`, `control.zig` and `root.zig` are not expected to change.

## Definition of Done

On Bob, drive the built `zig/zig-out/bin/agent` by hand in a scratch Git project under `~/.cache`, with its own `--state-dir`. Use Fable 5.2 (`claude-fable-5-2`) and Astra 6.3 (`gpt-6.3-astra`). Do not script the demonstration. Read each result directly.

1. **A turn.** On each model, ask for `fib.py` to be written and run. Stdout is the head and the correct answer. Stderr is empty (`2>err`, then `wc -c err` prints 0). Exit 0. The file exists and prints the numbers.
2. **Resume.** Copy the `resume` line, replace `PROMPT` and run it. The model answers a question about the earlier turn.
3. **Byte for byte.** Ask for several paragraphs with a code block. Compare the bytes after `answer:` with `output` in that run's `run.json`. They differ by at most one final newline.
4. **Failures.** An unknown model, a `--resume` of a session whose turn is running, and a provider error (a Claude model ID that does not exist) each print `error:` and `status:` on stdout and exit 1. Repeat each with `--json` and read the failure object.
5. **Usage.** `agent --bogus hi` prints `error:`, `status: usage` and `help:` on stdout and exits 2.
6. **Stop.** Start a turn that runs a long shell command. Send `SIGTERM`. `agent` exits 1 in under a second with `status: interrupted`, `pgrep` finds no provider or tool process, and `agent status ID` shows `interrupted`. Repeat with `SIGINT` and `SIGHUP`, on both routes. Then have a Claude Code session stop a background turn with its own tool and check the same things.
7. **Lists.** `agent sessions` prints one table, smaller in bytes than the previous build's text for the same state directory. `sessions --json` has every former field plus `status`. Read `models`, `roles` and each `board` command once.
8. **Status.** `agent status ID` prints `running` during a turn, and `idle` with the answer after it.
9. **Claude Code as the caller.** A fresh Claude Code session is told only: use `agent` to have Codex write and run `fib.py`. It reports the right answer. Its transcript shows no read of stderr and no second command to find the session ID.
10. **Options.** One turn with `--output-schema` prints only the JSON answer on stdout and the head on stderr. One turn with `--events` still prints its JSON lines on stderr. One turn with `--result-file` leaves the answer alone in the file.

Record commands, versions, session IDs and discrepancies in the evidence file. Keep `just zig-watch` running and run `just zig-check` in Debug and ReleaseSafe before each pull request. The live runs establish completion.

## Risks & Mitigations

| Risk | Mitigation |
| --- | --- |
| The encoder quotes a `resume` value that contains a comma or a colon, so the copied line is one quoted word | Paths with those characters are rare. Record it as a known limit. Do not hand-write the line. |
| 400 ms is too short for a provider to save its transcript | Measure provider exit times in Phase 2 before fixing the number. The session is not continued after a signal in any case. |
| Claude Code may not capture what `agent` prints after `SIGTERM` | Observe it in Phase 2. Decision 4 says nobody wants that output. The run record and `agent status ID` still show `interrupted`. |
| Provider warnings no longer reach the terminal, so a sign-in problem could look like a bare failure | The provider's last message goes into `error:`. Criterion 4 includes a real provider error. |
| The lock probe makes a `--close` that runs at the same instant see `busy` | It probes only when a run is pending and holds the lock for one system call. The error says to retry. |
| A long answer is cut by the caller's own output limit, not by `agent` | `--result-file` holds the whole answer, and the help says so. Confirm Claude Code's limit in Phase 4. |
| Between pull requests `dev` has the new turn output and the old list output | No release is cut between them. Each pull request updates the help for what it changed. |
| A silent tool call longer than `--idle-timeout` still ends a turn, so "blocks until the turn ends" has that exception | It is "A long silent tool call counts as provider silence" [D-01], which stays on issue 98. The failure says `status: timeout`. |

## Dependencies

- Bob, Zig 0.17.1, the `codec` package pinned at `bd47104` with `Toon(T)`. The uncommitted rename in this worktree lands first.
- Claude Code 2.1.355 and the Codex CLI, signed in, with Fable 5.2 and Astra 6.3 available.
- Issue 98 for the decided fixes this sprint uses. Issue 100 (home view and slim store) and issue 101 (plugins) follow and are not started.

Issue-98 items this sprint settles: "`--json` prints nothing on failure" [V-03], "Exit code 1 covers too many outcomes" [D-05], "SIGHUP does not close the turn" [V-02], "A signal just after admission leaves a run with no end record" [T-05], "`--close ID --json` is refused" [P2-03] and the `board leave` half of "`board leave` rejects `--json`" [P2-25]. It settles "A closed stderr reader aborts the turn" [V-14] for turns without `--events` only. It uses the liveness check from "`sessions` and `inspect` cannot tell running from crashed" [V-13] and replaces the fix in "`inspect` shows only the latest run" [P2-23]. "`board wait --json` prints nothing on timeout" [T-04] now prints a failure object, without the cursor its fix proposed, because the caller's `--after` is still valid.

## Open Questions

### Answers to the intent's questions

1. **Which commands print on stderr, and where does each line go?** Each line and its new place is in [Where each line goes](#where-each-line-goes). After this sprint only `--events`, `--output-schema` and the `secret set` prompt write to stderr.
2. **Trimmed columns.** Listed in [Lists and `agent status ID`](#lists-and-agent-status-id).
3. **Printing the head early without a second format.** Three small structs, each written by `Toon(T)`, printed at two moments. The single fixed line `answer:` ends the encoded part. See [The document](#the-document).
4. **`--result-file`.** The answer, or the JSON object with `--json`. A stale file is removed before the turn.
5. **Stopping within one second, and the session afterwards.** One shorter kill grace for every subprocess route, and a bounded `turn/interrupt` for the app-server. The session keeps today's unresolved run and shows as `interrupted`. See [Stopping on a signal](#stopping-on-a-signal).
6. **The smallest useful `status ID`.** State, what was asked, and the last answer or error, read from the existing `session.json` and latest `run.json` with one lock probe. No new stored fields.
7. **`inspect`.** It goes, with no alias. Its JSON becomes `status ID --json`.
8. **Tests.** Five tests change, listed under [Tests that encode the old contract](#tests-that-encode-the-old-contract).
9. **Pull requests.** Four: the turn document with failures and exit codes, the signal stop, lists with `status`, and the Claude Code caller proof with records.
10. **The `status` list.** Nine words. `cancelled` is dropped and `running` is added. See [Status words and exit codes](#status-words-and-exit-codes).

### Questions for the owner

1. **Should a session stopped by a signal take another turn?** "Only `--interrupt` keeps a session resumable" [D-03] decided yes for Claude and the app-server, by sending a graceful interrupt and waiting up to 3 s. That was decided before the one-second window was measured, and it does not fit inside it. This draft kills and leaves the session unresolved. The alternative is to try the interrupt for about 500 ms and then kill. It belongs with the Claude turn-end work that this sprint excludes. I recommend deciding it there and narrowing D-03 to idle timeouts until then.
2. **May `sessions --json` gain one field?** Criterion 7 says the JSON is unchanged, and decision 8 says JSON keeps every field. The table has a `status` column that needs the lock probe, so JSON needs it too. This draft adds `status` and changes nothing else. It also means V-13's planned `activity` field with the word `unresolved` becomes `status` with `interrupted`.
3. **Is the full executable path right in `resume:`?** Decision 2 shows bare `agent`. This draft keeps the quoted path and `--state-dir`, because a bare `agent` can be another implementation on a development machine.
4. **Should `--explain` also print TOON by default?** It is not in decision 8's list and no caller has asked, so this draft leaves it as JSON.
