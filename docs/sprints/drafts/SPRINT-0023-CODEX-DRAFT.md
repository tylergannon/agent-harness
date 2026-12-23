# Sprint 0023: Give Claude Code the Zig turn result and its next command on stdout

Chapter [CHAPTER-0002 · The headless Zig harness](../../chapters/CHAPTER-0002-headless-zig-harness.md#configuration-and-cli) · [Intent](SPRINT-0023-INTENT.md) · Codex draft

## Pyramid Index

- **L0** — Claude Code can ask another agent to do real work, read the answer or failure, and continue the conversation using only the command's stdout and exit code.
- **L1**
  - Show the harness ID, effective access and a usable continuation immediately. Block through settlement and end at the last byte of the answer.
  - Give scripts one complete JSON result on either outcome. Keep schema answers bare and opt-in events on their own stream.
  - Find a session in a short TOON table and read its current assignment or last answer with `status ID`.
  - Stop spending tokens when Claude stops the command. Demonstrate the time to stop and the resulting checkpoint on each route.
- **L2** — [Examples](#use-cases) · [Output](#one-writer-for-the-result) · [Exit codes](#failures-and-exit-codes) · [Columns](#tables-and-receipts) · [Session detail](#one-session) · [Signals](#stopping-a-turn) · [PRs](#implementation-plan) · [Live proof](#definition-of-done)

## Overview

Make the Zig CLI an **axi**, a command-line tool whose first reader is a coding agent. In the [observed Claude Code sessions](SPRINT-0023-INTENT.md#context), the caller checked status about once in five turns. Claude Code 2.1.355 can move a long command into the background itself and report its eventual exit. Its deliberate stop sends TERM with about a second before a kill. Keep one synchronous Zig process. Wait for the provider for as long as it is active, including after Claude backgrounds the command. Keep the ten-minute default **inactivity** limit.

I ran the existing `zig/zig-out/bin/agent` on Bob. With stderr discarded, `--json --unknown` and `--json --model nosuch hi` both gave empty stdout and exit 1. Against an empty state root, `board read --board demo --json` gave a cursor at zero, while `board wait --board demo --timeout 1s --json` gave nothing and exited 3. These are baseline observations. The [demonstrations below](#definition-of-done) remain to be run.

Work from `7b8daf5` **with** the pending [codec pin](../../../zig/build.zig.zon#L6-L12) at `bd47104`. Line references below describe that worktree. The [chapter](../../chapters/CHAPTER-0002-headless-zig-harness.md#configuration-and-cli) supplies the single-process CLI, per-turn access and ownership goals. The [sprint ledger](../ledger.yaml) and sprint documents own sequence and status. Update the chapter's old stdout sentence when this ships. Leave its milestones alone.

This sprint addresses three reports in [issue #98](https://github.com/tylergannon/agent-harness/issues/98) within the new CLI contract. They are missing failure JSON [V-03], indistinguishable failures [D-05] and ordinary turns lost to closed stderr [V-14]. Use the [locked decisions](SPRINT-0023-INTENT.md#locked-decisions) wherever older issue checks disagree. Leave Claude turn completion and steering semantics, the home view and slim store (#100), plugins (#101), detach, early return, `agent wait`, other caller studies, Go and Rust out. The existing `board wait` stays.

## Use Cases

From the repository root, run each assignment in a separate scratch Git project. These examples show the intended interface.

```sh
zig/zig-out/bin/agent --model claude-fable-5-2 -C "$FABLE_WORK" 'Write fib.py to print the first 15 Fibonacci numbers starting at 0, run it, and report the last number.'
zig/zig-out/bin/agent --model gpt-6.3-astra -C "$ASTRA_WORK" 'Write fib.py to print the first 15 Fibonacci numbers starting at 0, run it, and report the last number.'
```

An illustrative response, with paths and ID shortened for the page, follows. The first three lines arrive while the turn is still working.

```text
session: session_3c7f…
access: full
resume: agent --resume session_3c7f… --access full 'PROMPT'
answer:
377
```

| Caller action | What the caller gets |
| --- | --- |
| Replace only `'PROMPT'` in the printed command with `'Without using tools, which file did you run and what did it print last?'` | Same session, same explicit access, earlier context |
| Read `agent status ID` during and after the assignment | The question while running, then the question and answer while idle |
| Try a second turn on the busy ID | `error` explaining who holds it, `status: busy`, exit 1, zero dispatch |
| Mistype a flag | `error`, `status: usage`, `help: agent --help`, exit 2 |
| Request an object containing the last number through `--output-schema` | Just the provider's JSON answer on stdout, suitable for a typed decoder |

## Architecture

### One writer for the result

I followed the [archive index](../../../inspiration/index/README.md) and [topic map](../../../inspiration/index/topics.md) through [CLI](../../../inspiration/index/sources/cli.md) and [session](../../../inspiration/index/sources/session.md). The archived [writeContinuationCommand](../../../inspiration/zig/src/cli/main.zig#L945-L982) quoted the executable and custom state path and repeated **explicit** access. [Resume](../../../inspiration/zig/src/cli/main.zig#L441-L457) separately resolved actual access. The old [answer writer](../../../inspiration/zig/src/cli/main.zig#L909-L943) added a newline and put metadata on stderr. Keep the shell quoting. Use the resolved access from the current turn and put the continuation above the exact answer bytes on stdout.

1. Give [`main`](../../../zig/src/main.zig#L1158-L1175) and [`run`](../../../zig/src/main.zig#L1894-L1910) one invocation-owned output value with a closed choice of default, JSON or schema, an independent `EventMode`, and borrowed `*std.Io.Writer` handles. Have `Sink` borrow that output value instead of [copying its flags](../../../zig/src/main.zig#L2122). Keep rendering in CLI code. The library's [`Result`](../../../zig/src/root.zig#L200-L210) and [inline sink](../../../zig/src/root.zig#L228-L241) stay intact. Reuse [`Caller.detect`](../../../zig/src/selection.zig#L35-L51) and [child identity](../../../zig/src/main.zig#L2042). Only wait duration and hint prose may depend on caller. There is no demonstrated reason to branch either today.
2. Build **one** continuation prefix with [`command`, `peerCommand`, `shellQuote` and `handoff`](../../../zig/src/main.zig#L295-L349). Keep the actual executable and absolute state root so a changed directory or a different installed `agent` cannot redirect the continuation. Keep `--board B --to NAME` on seated turns. Supply `--access` even for `full`, including role, config and fallback choices. Close has no access or prompt. Append the literal ` 'PROMPT'` only to the displayed template. JSON and event `resume_command` remain command prefixes that programs can extend. [`Resolver.continued`](../../../zig/src/selection.zig#L419-L459) still resolves each invocation afresh.
3. At [`beginWithMeta` → `announce`](../../../zig/src/main.zig#L2102-L2135), the new run and pending ID are durable. Flush the default header **before** dispatch, including to a pipe. Use `agent.codec.Toon(T).encode` for the ordered `session, access` fields and all error, receipt and detail fields. The two fixed framing tokens are `resume: ` followed by the shell template and LF, and `answer:\n` followed by raw bytes. A shell command needs shell quoting exactly once. Passing it through TOON string escaping as well can wrap an apostrophe-escaped path in double quotes and break copy/paste. Keep path control characters out of the physical line by quoting them in the shell expression. No general-purpose scalar or table printer.
4. Replace [the allocating delivery block](../../../zig/src/main.zig#L2183-L2212). After successful settlement, write the marker and `result.output` via `writeAll` and flush. No added LF, tail, trimming, quoting or later diagnostic, even for a blank final line or a line that reads `status: failed`. The header is a template for later use. If an admitted turn fails, keep that one header and finish with `error` and `status`. Say explicitly in the error when the template cannot be used, with the appropriate close or fresh-start advice from [`resumable`](../../../zig/src/main.zig#L2214-L2216). Before admission include only facts already known, such as the requested busy session ID. Never manufacture a session or actionable continuation for a failed lookup.

The pinned encoder emits no terminal LF (`src/toon.zig:395–406`). Add one separator after each encoded metadata block and flush explicitly, as [`store.line`](../../../zig/src/store.zig#L322-L326) does for JSON. Keep JSON on `Json(T)` in declaration order, discriminator first for unions. No parsed JSON intermediate or second escaping implementation.

| Mode | Success | Failure |
| --- | --- | --- |
| Default | Header then verbatim answer | Known header once, then TOON failure |
| `--json` | One final [`RunResult`](../../../zig/src/main.zig#L215-L246) with all present fields, string `output`, usage, resumability and optional continuation | One object with `error` and `status`, no invented answer |
| `--output-schema` | Bare `result.output` only. Send header, paths, diagnostics and any posting receipt to stderr | Empty stdout. Send the failure and known metadata to stderr |
| Add `--events` or `--events=live` | Same stdout. Only existing action or live JSONL on stderr | Same stdout. Existing diagnostic or `run_finished` on stderr. In schema mode the events carry all metadata and failure detail |

Treat `--json` plus `--output-schema` as conflicting stdout requests. Return JSON usage with a help hint before launch in either order. Document this change from the [current double-decoding contract](../../../zig/README.md#turn-options). Keep [schema loading](../../../zig/src/main.zig#L1817-L1840) and native forwarding. Check the returned bytes form one JSON document before publishing schema success. Do not add a schema validator. Library clients still decode `result.output` with `agent.codec.Json(T).decode`.

**Result file.** Keep the documented exact stdout mirror. That gives a downstream reader the session ID on a normal turn, a full object under JSON, and the bare answer under schema. Resolve a supplied turn destination before selection and spending tokens. Reuse [`resultPath` and atomic replace](../../../zig/src/main.zig#L1777-L1796). Retain the small emitted prefix only when needed, then write prefix and terminal bytes to the same temporary file, sync and replace before `run_finished`. Encode JSON once. Publish failures too for a valid resolved destination, including an empty mirror on schema failure. Never write to a path inferred from malformed argv. If publication itself fails, report delivery failure once, exit 1, point to the saved run if available, and leave the old destination untouched. A schema caller gets the error on stderr. Never append a correction after an answer or retry a partial stdout write.

### Failures and exit codes

[`Options.parse`](../../../zig/src/main.zig#L823-L899) can fail before [`run` copies the mode](../../../zig/src/main.zig#L1894-L1910). Preserve format intent through parsing, including [board and secret options](../../../zig/src/main.zig#L674-L705) after the verb. Recognize standalone format flags in option positions even past an invalid flag. Respect `--`, attached values and prompt boundaries. Do not turn literal prompt text into flags.

Replace the [`reported` shortcut](../../../zig/src/main.zig#L1163-L1172), [silent wait timeout](../../../zig/src/main.zig#L1451-L1459) and [post-launch suppression](../../../zig/src/main.zig#L2154-L2169) with one terminal decision. Event delivery never satisfies stdout. Use the specific diagnostic, including the provider's useful failure text saved by [`Sink.onEvent`](../../../zig/src/main.zig#L487-L515), then [`explainError`](../../../zig/src/main.zig#L1062-L1145) for advice. Remove claims that earlier stderr lines explain the error. Use a typed failure with ordered `error, status, help?` and, for JSON, `diagnostic` (Zig error name), known session/run IDs, selection, access, usage, diagnostic details, resumability and a command only if usable. Omit unavailable fields. For example, before admission the whole JSON response can be

```json
{"error":"Unknown model 'nosuch'. Run agent models.","status":"not_found","diagnostic":"UnknownModel"}
```

| Exit | Failure word | Meaning |
| --- | --- | --- |
| 0 | — | Success, including repeat close, existing config, successful control receipt or matching wait |
| 2 | `usage` | Unknown flag, missing argument, malformed option, incompatible modes or invalid inline schema. Give a separate `help` field for the relevant command |
| 1 | `not_found`, `closed` | Missing model, role, file, session or peer. Closed, closing or archived target respectively |
| 1 | `busy`, `idle` | Held session, active native thread or contested seat. Idle steer/interrupt target respectively |
| 1 | `timeout` | Board wait expired or provider exceeded the inactivity limit. Name the cause |
| 1 | `interrupted`, `cancelled` | OS stop of a turn or confirmed native interrupt. Other cancellation, including a control-triggered hard cancel or stopped board wait, is `cancelled` |
| 1 | `unsupported`, `uncertain` | Keep existing control receipt distinctions. Use `uncertain` also for unresolved delivery or pending work. Never suggest automatic retry |
| 1 | `failed` | Provider refusal, failed launch, persistence or delivery error, other operational failure |

Add the two existing [receipt words](../../../zig/src/control.zig#L21-L39) to the proposed list because a known unsupported operation and one that may already have arrived require different decisions. Keep the typed receipt's `status` and optional `detail`, adding `error` to failing CLI receipts. An interrupt **request** can succeed with `status: interrupted` and exit 0 while its target turn exits 1. Classify by operation and cause, never just by whether a session opened. An unknown model is a failed lookup even before dispatch.

### Tables and receipts

Use small, flat CLI structs. Borrow from the invocation's existing [discovery values](../../../zig/src/inspect.zig#L17-L96), [board records](../../../zig/src/board.zig#L15-L79) and [peer status](../../../zig/src/main.zig#L1576-L1644). Use `Toon(T).encodeWithOptions(writer, value, .{ .absent_as_null = true })` for rows with optional cells. It keeps the same keys for every row. Use named arrays, including `sessions: []` when empty. Keep ordering and complete identifiers. For example, a missing model still occupies its cell.

```text
sessions[2]{id,state,transport,model,workdir}:
  session_0123456789abcdef0123456789abcdef,open,claude,claude-fable-5-2,/work/fib
  session_abcdef0123456789abcdef0123456789,closed,codex_exec,null,/work/old
```

Retire [the old text formatters](../../../zig/src/inspect.zig#L232-L341).

| Command | Default TOON columns in order | Source and full JSON |
| --- | --- | --- |
| `sessions` | `id, state, transport, model, workdir` | [`listSessions`](../../../zig/src/inspect.zig#L98-L141), most recent first. Use lifecycle state, showing `pending` for open sessions with pending work. Keep `SessionList` JSON byte-for-byte |
| `models` | `family, version, provider, id, latest, active_pin` | One row per member in catalog order. `latest` is a boolean comparing version to family.latest. Keep the actual pin ID even for a nonmember. JSON retains [nested families](../../../zig/src/inspect.zig#L180-L208) |
| `roles` | `name, model, effort, access, has_tool_filters` | [Sorted roles](../../../zig/src/inspect.zig#L210-L230). Keep the filter warning even on a role without a model |
| `board list` | `name` | One row per board. JSON keeps `boards` as names |
| `board post` | `seq, from, to, kind, reply_to` | One receipt row. JSON keeps the whole stored `BoardRecord` including text and timestamp |
| `board read`, `board wait` | `seq, from, to, kind, reply_to, text, truncated`, then scalar `cursor` | Broadcast displays `all`. Keep message text intact. For `read --all-events` use the lifecycle tag as kind and its session ID, run ID, outcome or leave reason as text. Keep row order |
| `board status` | Scalars `board, head_seq` then `name, state, last_outcome, model, session_id` | Keep all six peer states. JSON retains full `BoardStatus` |
| `board leave` | `seq, from, reason, session_id, release, warning` | One row. Allow `--json` and return the full left record and optional close disposition. Omit unrelated close fields in JSON |
| `secret list` | `name, kind` | JSON keeps [summary metadata](../../../zig/src/secret.zig#L74-L81). Neither form includes values |

[`writeRecords`](../../../zig/src/main.zig#L1557-L1574) currently emits multiple JSON documents. To produce one stdout document, wrap full records and the existing cursor notice in `{"records":[],"cursor":{"type":"cursor","seq":0}}`. Migrate readers from the last line to `.cursor.seq`. Keep the append log JSONL. [`scanRead`](../../../zig/src/board.zig#L488-L505) scans to the head even on limited pages. Preserve `head_seq` and derive the next cursor for display from the last returned seq when the limit fills, the input `after` for limit zero, otherwise the head. Use the same value in both formats. Timeout emits a failure object, never a successful empty page.

| Current output site | Destination |
| --- | --- |
| [`Output.announce`, `emit`, `finished`](../../../zig/src/main.zig#L367-L427) | Session/access/resume move to the header. Paths stay in `run_started` and detailed JSON. Drop routine provider chatter from default output. Keep the private log and failure diagnostics. Replace “Posted seq” with `run_finished.posted_seq` and optional JSON `posted_seq`. Board readers can find the `done` record. No footer |
| [Log warning](../../../zig/src/main.zig#L481-L485) and [seat warnings](../../../zig/src/main.zig#L1729-L1755) | Keep `storage_warning` on disk and diagnostics on the event feed. Carry warnings in JSON and schema metadata. A posting failure never replaces a successful answer |
| [`Output.closed`](../../../zig/src/main.zig#L429-L435) and [`closePeer`](../../../zig/src/main.zig#L1476-L1502) | One stdout receipt with `session_id, release, warning` in TOON or JSON. Preserve unconfirmed-release advice and opt-in `session_closed`. Fold missing, already-closed and successful close into the leave receipt. Failed close retains the seat |
| [`control`](../../../zig/src/main.zig#L1844-L1884) and [`runBoard`](../../../zig/src/main.zig#L1405-L1474) | Already on stdout. Render once using the receipt or table above. Remove the plain acknowledgements |
| [Config and preview](../../../zig/src/main.zig#L1898-L1927), [secrets](../../../zig/src/main.zig#L1507-L1549) | Keep help/version text and the existing JSON selection preview. Use TOON receipts with `path, created` for config and `name, stored` or `name, deleted` for secret mutations. Keep existing flag restrictions on these commands. Existing config remains a successful no-op. The [hidden input prompt](../../../zig/src/secret.zig#L158-L171) stays on stderr only for interactive TTY input |

### One session

Replace [`inspect ID`](../../../zig/src/main.zig#L1360-L1380) with `status ID`. Remove the public spelling and update diagnostics and examples. No second layout or alias. An old `inspect ID` invocation gets a usage error directing it to `status ID` before any dispatch. Preserve `-- status` for a literal prompt and keep `board status` separate.

```text
session: session_3c7f…
status: idle
prompt: Write fib.py and report the last number.
answer: "377"
```

- Read the [checkpoint and run fields](../../../zig/src/store.zig#L182-L240) with [`inspectSession`](../../../zig/src/inspect.zig#L143-L178). Prefer the exact pending run ID over timestamps. Otherwise retain [`Latest.offer`'s timestamp and ID ordering](../../../zig/src/inspect.zig#L431-L457). Show the user's `prompt` without the board preamble. Never substitute a prior answer for a pending, missing or failed run.
- Report `running` only for an open session with an unfinished pending run and a live owner. For this case alone, try a nonblocking shared lock on the existing [`owner.lock`](../../../zig/src/store.zig#L365-L375), immediately releasing it if acquired. A free lock with an unfinished pending run indicates unresolved work. All other sessions show `idle`. Include `state` for closing/closed, `outcome: interrupted` for a stopped run, and `resumable: false` with advice for unresolved or retired work. Show `outcome: failed` and the saved diagnostic if the last turn failed. A successful status read still exits 0. Never infer readiness from `idle`.
- For successful completion, show `answer` as a TOON scalar with escaped newlines. For long prompt or answer fields show the first 512 UTF-8-safe bytes, the original `prompt_bytes` or `answer_bytes` count and a hint to run `status ID --json` for the entire text. Reuse [`truncateUtf8Prefix`](../../../zig/src/board.zig#L533-L541). JSON keeps the old inspection fields, adding top-level `status`, `resumable` and, under `latest_run`, `outcome`, full `prompt` and `output` when present, diagnostic details, `run_path` and `events_path`. That already supplies full detail without a new `--full` flag. Never shorten the original turn.
- [`Reader`](../../../zig/src/inspect.zig#L459-L548) resets scratch on each read and [`SavedRun`](../../../zig/src/inspect.zig#L386-L423) already decodes the text. Keep the summary scan for counts and dates. Reopen just the selected record and encode while it is alive, or copy only the selected slices that outlive that read. Keep the old-record decoder and damaged-entry behavior. No session migration, new index, event replay or status polling service.

### Stopping a turn

Install [`Signals`](../../../zig/src/main.zig#L1312-L1345) in `run` before admission, moving it out of [`execute`](../../../zig/src/main.zig#L2240-L2267). Register and restore HUP alongside INT and TERM. Keep the handler to a signal-safe atomic indication of OS stop and the existing [`Cancel.trigger` wake pipe](../../../zig/src/process.zig#L11-L71). The separate indication matters because [control dispatch](../../../zig/src/control.zig#L336-L346) also triggers that pipe. The owner checks it before dispatch and again before accepting a returned result. A stop that wins discards the result, never posts an answer and never retries. Keep handlers and cancellation storage alive through provider teardown, control server join and settlement. Preserve the separate board wait handler.

Use a **single stop budget** following the wake, for example 600 ms on the awake clock for provider work, leaving the balance of Claude's measured second for scheduling, joining and checkpoint writes. This is a cleanup budget only. Check cancellation between buffered messages. The current [`Posix.terminate`](../../../zig/src/process.zig#L101-L126) allows two seconds after TERM. Give cancellation a fast group path, sending TERM immediately, escalating to KILL after at most 100 ms if the group survives, and reaping the leader even if descendants held a pipe. Keep group operations private in `process.zig`. Join stdin and tool workers before releasing their buffers.

| Route | Stop action | Checkpoint after a signal |
| --- | --- | --- |
| [Claude `converse`](../../../zig/src/claude.zig#L449-L541) | The poll already watches cancellation. Take the fast group path, wake and join [`Input`](../../../zig/src/claude.zig#L221-L235). Bypass the three-second control grace and EOF wait. Leave explicit `--interrupt` and result matching alone | Forced stop gives no provider confirmation. Keep pending, require close. An already [settled native interrupt](../../../zig/src/claude.zig#L879-L883) with a binding can clear pending |
| [Codex exec](../../../zig/src/codex.zig#L65-L100) and [agy](../../../zig/src/agy.zig#L104-L136) | Both use [`runWithOptions`](../../../zig/src/process.zig#L142-L223), a fresh group and 20 ms cancellation polls. Stop the entire group on cancellation during stream or [exit wait](../../../zig/src/process.zig#L247-L276). Only exec has a prompt writer | No native stop receipt. Keep pending and require close even if bound |
| [Codex app-server](../../../zig/src/codex_app_server.zig#L797-L834) | Send `turn/interrupt` for this thread and owned turn only. Bound acknowledgement, [`abandon` and `stop`](../../../zig/src/codex_app_server.zig#L970-L1013) by the same deadline. Make in-flight [writes](../../../zig/src/codex_app_server.zig#L544-L558) observe cancellation. Send the stop with remaining time and without the already-triggered cancel handle, including [WebSocket I/O](../../../zig/src/ws.zig#L310-L339). Skip the extra history and [unsubscribe](../../../zig/src/codex_app_server.zig#L678-L686) waits on the signal path. Never kill the shared daemon | Confirmed terminal notification clears pending on the bound thread. Missing confirmation leaves pending with an explicit warning that remote work may continue. No success inferred from socket close |
| [Embedded Pi](../../../zig/src/pi.zig#L341-L401) | Cancel and join the [HTTP worker](../../../zig/src/pi_http.zig#L617-L666), stop further steps, trigger and join an active tool, and fast-stop any [bash group](../../../zig/src/pi_tools.zig#L631-L681). There is no Pi provider child | Keep settled history. Propagate failure of `settle` instead of assuming the current best-effort `abandon` succeeded. Resume only a bound, settled session. No promise of remote billing confirmation from disconnect |

Keep the **run outcome** separate from **permission to resume**. Publish `TurnInterrupted` via [`Attempt.fail`](../../../zig/src/store.zig#L494-L521), with `finished_ms` and no output. Use existing delivery evidence independently of the error name. A known pre-dispatch stop uses `.not_started`, a confirmed end uses `.refused` with the known token baseline, and an unconfirmed one uses `.unknown`. The latter already saves the terminal run while retaining pending. Never let [the unconditional `TurnInterrupted` arm](../../../zig/src/main.zig#L2277-L2291) turn a forced kill into confirmation. Unbound, definitely unstarted sessions close locally. No new interrupted session state. Close steering and [deinitialize the server](../../../zig/src/control.zig#L234-L247), release locks and exit 1. For board turns preserve [non-completion semantics](../../../zig/src/board.zig#L191-L206). Do not wait behind a contended board append lock at the expense of stopping the provider and saving the run.

## Implementation Plan

Each phase is one independently demonstrable squash PR into `dev`, in order. Update the affected [`help`, `board_help` and `secret_help` literals](../../../zig/src/main.zig#L10-L161), guide, feature grid and evidence in the same PR. Start with the real successful path in each phase.

1. **Deliver the turn and its failure.** In `main.zig` and a small CLI-local `output.zig`, implement the header, handoff, raw tail and silent default sink. Run both Fibonacci tasks immediately. Then connect schema, JSON, atomic result delivery, parse errors, exit mapping and receipts, including idle control, standalone close and board timeout. Adjust [the close option check](../../../zig/src/main.zig#L963-L965) to admit JSON. Remove `reported`. Keep `agent.Result` alive until storage, JSON, final events and stdout are finished, including a failed final save. [`execute`'s errdefer](../../../zig/src/main.zig#L2294-L2296) currently frees model rows borrowed by `attempt.run.usage` on that path. Demonstrate checks 1–5 below, then the uncoached caller.
2. **Find the work and read its answer.** In `inspect.zig`, `main.zig` and the CLI renderer, build `status` first against a running real session. Replace discovery and board layouts, including the cursor, combined leave/close and metadata-only secret views. Allow JSON leave [in the board parser](../../../zig/src/main.zig#L641-L653). Keep board folding and private formats independent. Demonstrate checks 7–8 and board paging with the same live work. Capture the old binary's plain output before replacing it.
3. **Stop the work Claude stopped.** In `main.zig`, `process.zig` and the affected providers, wire HUP and early installation, shorten child cancellation, then bound daemon interruption and verify Pi settlement. Check status from phase 2 against the actual checkpoint. Demonstrate check 6 on every affected route. Repeat the end-to-end caller exercise on the final build.

### Regression checks

| Existing test or assumption | Replacement or extension |
| --- | --- |
| [Session and peer handoffs](../../../zig/src/main.zig#L319-L349) omit full access | Exercise all levels, close, prompt placeholder, quoted executable and state root, and board targeting |
| [Stderr tiers](../../../zig/src/main.zig#L438-L466) expects one plain diagnostic | Expect zero default writes, including warnings. Retain action/live counts, UTF-8 tails and raw-event exclusion. Distinguish an event sink from the result writer |
| [Command parsing](../../../zig/src/main.zig#L1014-L1055) names inspect. [Secret parsing](../../../zig/src/main.zig#L2538-L2582) rejects JSON set | Test status, old spelling, literal prompts, close/leave JSON and metadata-only secret list JSON, subcommand parse failures and both conflicting format orders. Preserve secret-value refusal and redaction |
| [Formatter substrings](../../../zig/src/inspect.zig#L1080-L1100) require dates and padded text | Compare encoder output for sparse, empty and mixed rows, numeric-looking strings and multiline text. Retain [JSON round trips](../../../zig/src/inspect.zig#L1058-L1078) and extend [active-reader](../../../zig/src/inspect.zig#L580-L635) and legacy-record cases |
| [String output](../../../zig/src/main.zig#L232-L246), [board wire order](../../../zig/src/board.zig#L719-L779), [control receipts](../../../zig/src/control.zig#L433-L452) | Keep the underlying contracts. Add exact success/failure bytes, header visible before answer, no implicit LF, one JSON object, cursor vs head and exit 0/1/2 checks at the CLI boundary |
| [Lingering child](../../../zig/src/process.zig#L359-L397), [Claude control](../../../zig/src/claude.zig#L1457-L1479), [daemon control](../../../zig/src/codex_app_server.zig#L2105-L2116), [Pi cancellation](../../../zig/src/pi.zig#L845-L881) | Add signal-path cleanup and confirmed versus unknown settlement cases. Keep explicit control behavior separate. Timing of a test process cannot prove the Claude stop window |

## Files Summary

| Files | Responsibility |
| --- | --- |
| [main.zig](../../../zig/src/main.zig), new `zig/src/output.zig` | Parser, help literals, command routing, typed output, atomic publication, exits and signal ownership |
| [inspect.zig](../../../zig/src/inspect.zig), [store.zig](../../../zig/src/store.zig) | Read and project existing records. Reuse checkpoint and failure publication. No persisted format change |
| [board.zig](../../../zig/src/board.zig), [control.zig](../../../zig/src/control.zig) | Reuse record and receipt types. Keep table shaping in CLI code. Bound board cleanup if needed |
| [process.zig](../../../zig/src/process.zig), [claude.zig](../../../zig/src/claude.zig), [codex.zig](../../../zig/src/codex.zig), [agy.zig](../../../zig/src/agy.zig) | Shared fast group shutdown. Exec and agy inherit it without duplicate implementations |
| [codex_app_server.zig](../../../zig/src/codex_app_server.zig), [ws.zig](../../../zig/src/ws.zig), [pi.zig](../../../zig/src/pi.zig), [pi_http.zig](../../../zig/src/pi_http.zig), [pi_tools.zig](../../../zig/src/pi_tools.zig) | Bound the owned daemon turn, verify existing worker joins and tool cleanup, report settlement honestly |
| [Zig guide](../../../zig/README.md), [board stories](../../../zig/docs/boards.md), [Zig grid and quick start](../../../README.md#implementations-and-features), [chapter CLI paragraph](../../chapters/CHAPTER-0002-headless-zig-harness.md#configuration-and-cli) | Document migration, receipts, modes, timing and demonstrated limits. Record actual observations in sprint evidence during execution |

## Definition of Done

On Bob, build with `(cd zig && zig build)`. Use the absolute path of this worktree's `zig/zig-out/bin/agent` for **all** agent calls, including launching Claude Code as the outer caller. Put its bin directory first on the scratch project's PATH and check which executable the inner `agent` resolves to. Isolate work and state, keep authenticated provider homes fixed, and configure the scratch Codex default for Astra. Observe each run directly, with individual commands and a second terminal where useful. Use separate stdout and stderr captures and read the exit code immediately. No proof script, model stand-in or test suite substitutes for these observations.

1. **Two real assignments.** Have Claude Code run the [two commands](#use-cases) with Fable 5.2 and Astra 6.3. See the three lines before completion, then `answer:` and the correct last number, empty stderr and exit 0. Open each `fib.py`, read the native execution evidence, and run each file. Expect 15 lines from 0 through 377. Check actual models, access, usage and saved prompt. Repeat an ordinary turn with stderr closed.
2. **Continue by copying.** From another directory, replace only the placeholder in each printed command. Verify recall without reading files, the same harness and native IDs and a second run. Change the scratch access default first. Check explicit full and a separate restricted turn. Repeat by board name.
3. **Exact bytes and other modes.** Request several paragraphs and a fenced Python block. Compare everything following the first marker LF against the same run's decoded `run.json.output` without a JSON tool adding LF. For a capture named `out`, compare `tail -n +5 out` with `jq -j .output run.json` using `cmp`. Inspect the last bytes and compare the complete file mirror. Repeat with `--json`, with a schema requiring integer `last`, and with action and live events. Check bare schema JSON, clean JSONL and private log, one final object where requested and file visibility at `run_finished`. Provoke a schema refusal and verify empty stdout and the failure on stderr. Verify the schema plus events combination contains only JSONL on stderr.
4. **Operational errors.** Run an unknown model lookup, contend for a real running session and provoke an authenticated provider refusal with a nonexistent native model. Repeat each normally and with `--json`. Inspect the single error and status, real diagnostic, known IDs, no false resume promise, exit 1 and no stray text. Check failure replaces an earlier JSON result at a valid destination. Check no extra dispatch on busy. Repeat with an idle control target, a timed-out board wait and a closed session.
5. **Usage.** Try an unknown flag, a bad board flag and conflicting output modes. Read the relevant help suggestion and `usage` on stdout, exit 2 and no provider or new run. Check JSON on either side of the bad flag. Check a literal `-- --json` stays a prompt.
6. **Deliberate stop.** During a real multi-step assignment with a visible long-running tool, have Claude Code stop the running command. Observe signal and process-exit timestamps directly with a process trace or monitor. Record TERM-to-provider-stop and TERM-to-harness-exit separately. Both must fit inside one second for an owned child, including its tool group. Check INT and HUP too. Inspect exit 1, released lock, absent control endpoint, finished interrupted run, no partial answer or board post, `status: idle` and `outcome: interrupted`. Attempt continuation in accordance with the route table. On app-server observe this turn stop within the window while another thread continues. On Pi observe the stream cease and a separate active bash tool stop. A fast local return alone proves neither remote stop nor confirmation. Record any unavailable route as unverified.
7. **Compact discovery and boards.** Freeze the same ten real sessions for old and new binaries. Read both lists, compare byte counts including headers and LF, and compare `sessions --json` byte-for-byte. Require smaller TOON than the old text on that sample. The [intent's 1,772 bytes](SPRINT-0023-INTENT.md#context) describe its sample only. Inspect pins, roles with missing cells and empty results. Have a real named peer post its answer. Read list, post, read (including mixed lifecycle rows and limited pages), wait, status and leave/close in both formats. Follow the returned cursor and verify no skipped message. Inspect close advice and control receipts.
8. **Status during work.** Read the printed ID while a turn holds the lock. Check `running` and the actual prompt. Repeat during a second turn and rule out the first answer. After completion read `idle` and the saved answer, then inspect a long answer and its full JSON. Confirm the board preamble is absent. Verify that a finished interruption with pending work never appears live.
9. **Uncoached caller.** Start a fresh real Fable 5.2 session through the Zig binary in a clean project. Give it only “use `agent` to have Codex write and run fib.py”. Read Claude's actual tool calls, output, resulting file and report. Require the correct result without reading stderr or making a second call for the session ID. Separately let Claude background a long task and observe eventual completion without a signal or harness detach.

Record build revision and digest, compiler and provider versions, redacted commands, IDs, token counts, stream contents, byte comparisons, timings and discrepancies. Close proof sessions. During Zig implementation keep `just zig-watch` running, inspect its output and run `just zig-check` in Debug and ReleaseSafe. These checks support the live evidence.

## Risks & Mitigations

- **A reader treats the early command as confirmation.** Explain that it applies after success. A failure gives explicit recovery advice, and machine consumers use final `resumable`.
- **A hidden stderr dependency survives.** In default mode return from `emit` before touching the stderr writer, including for diagnostics. Preserve library sink error semantics. Check the opt-in JSONL tiers independently.
- **Consumers parse the old stream.** Publish before/after examples for answer extraction, schema use, board cursor, `inspect` migration, idle and timeout exits. Restrict root README edits to Zig. The later stdout paragraph in its Rust section still describes Rust.
- **Cancellation consumes its own deadline.** [Daemon constants](../../../zig/src/codex_app_server.zig#L23-L30) permit separate five-, three- and two-second waits. Carry remaining time across all stop operations. Do not claim a remote stop that was never observed.
- **A detail view retains expired slices.** Keep one owner through encoding. The Mission Control memory route's worked example, `repos/1232d4917eea05aba2ff4bc7/f980f6bf3beae7d7c28b80d3677efedea79aa5e7/src/json/deserializer.zig:181–212`, illustrates the distinction between borrowing and retaining strings. The actual lifetime here ends at the next reader reset.

## Dependencies

Bob, Zig 0.17.1 and the existing [build imports](../../../zig/build.zig#L6-L21). The relevant pinned stdlib sources under `/usr/lib/zig/std/` are `Io/Writer.zig:387,625` (flush/write), `Io/File.zig:620–657` (streaming and nonblocking locks), `process.zig:422–423` (process group), and `process/Child.zig:130–153` (single-child kill/wait). Keep the existing POSIX group implementation for descendants. No new runtime, encoder or framework.

Use authenticated Claude Code and Codex with the specified models and access to the shared daemon, agy and a real Pi router for route evidence. Gemini is off for planning. No work depends on a new store, release, caller detector or upstream plugin.

## Open Questions

All ten [intent questions](SPRINT-0023-INTENT.md#open-questions) have proposed answers in this draft.

| # | Decision |
| --- | --- |
| 1 | [Route each existing print site](#tables-and-receipts) to result, event, private log or interactive prompt. Control already writes stdout |
| 2 | [Use the listed flat columns](#tables-and-receipts), with explicit null cells and one cursor |
| 3 | [Flush metadata at admission](#one-writer-for-the-result), frame the shell command and raw answer once |
| 4 | [Mirror the whole stdout document atomically](#one-writer-for-the-result) |
| 5 | [Stop owned groups, interrupt the owned daemon turn, cancel and join Pi](#stopping-a-turn). Persist interruption separately from resumability |
| 6 | [Read one pending or latest run](#one-session), with prompt, outcome and answer when present |
| 7 | Replace `inspect` with `status`. Give old invocations migration guidance |
| 8 | [Replace the old layout assertions](#regression-checks) and keep wire and lifetime coverage |
| 9 | [Three PRs](#implementation-plan) deliver results, discovery and stopping, each with its own live demonstration |
| 10 | [Keep the proposed words and add unsupported and uncertain](#failures-and-exit-codes) for decisions a caller already has to make |
