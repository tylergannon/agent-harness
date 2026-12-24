# Go harness behavior and Zig design goals

**A session can span many turns and processes.** A successful command can leave a conversation open for a different process. A failed command can leave a valid conversation, an unresolved assignment, or no conversation at all. Go records what it knows about each case and can block continuation when the outcome is uncertain. At the revision examined here, Zig could run turns and continue native conversations. Its largest gaps were session ownership, provider control and observation.

**How to use this map.** The first section records live observations. The technical sections describe Go at the pinned revision, including its flaws. For Zig, start with [capabilities worth carrying forward](#capabilities-worth-carrying-forward). The separate list of [defects, heuristics and policy choices](#go-behavior-to-leave-behind-or-decide-independently) explains which behaviors to avoid or reconsider.

[Evidence](#live-observations) · [Entry points](#two-entry-points-five-routes) · [Lifecycle](#how-a-turn-becomes-resumable) · [Selection](#how-a-fresh-request-is-routed) · [Permissions](#what-access-actually-means) · [Results](#what-counts-as-an-answer) · [Events](#what-a-consumer-can-observe) · [Providers](#provider-mechanics) · [Zig implications](#what-this-means-for-zig)

## Live observations

I built `go/cmd/agent` from [e6fbef1](https://github.com/tylergannon/agent-harness/tree/e6fbef1e3897849250434ab44227f78f8d1a25c3/go) with Go 1.27.4 on Linux, under a separate executable name. The installed `agent` was left alone. The source links below pin that revision. I compared it with [go/v0.6.0](https://github.com/tylergannon/agent-harness/tree/go/v0.6.0/go). The relevant changes are in catalog generation and the relocation of the same Antigravity families. The CLI lifecycle, provider turn logic and result validator match.

**Evidence boundary.** The observations in this section come from manual use of the built program and an interactive client of the Go library. The remaining sections trace the implementation, including branches I did not induce. The two implementation PRs linked below and the [pinned Zig source](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/zig/src/root.zig) establish the Zig comparison. I did not rerun Zig, simulate a provider, or count tests as demonstrations.

I used a scratch Git directory with a four-row CSV, red 7 and 8, blue 9 and 4. The combined total is 28, the difference is 2, and the row average is 7. Each continuation omitted the tag given in the first turn. The CLI used a private state root outside the project.

| Route | Direct observation |
| --- | --- |
| Codex exec, `gpt-6.2-sol`, CLI 0.177.3 | In plan mode it read the CSV, reported 15 and 13, and proposed a sentence. A new process received only the harness ID, state root, new mode, schema and prompt. It created `codex-report.txt` with the sentence and original tag. The answer was `{"tag":"wren-67","total":28}`. Passing the family shorthand `sol` as an explicit resume override was rejected because the saved model was the resolved ID. |
| Claude Code, `claude-sonnet-5-5`, CLI 2.1.346 | The read tool ran in plan mode. A second CLI trying to close the active session got a busy error. A later process resumed in run mode, created `claude-report.txt` and returned `{"tag":"lark-48","total":28}`. I read both reports. Claude's second result had separate Sonnet and Haiku costs and counters. |
| Codex app-server, `gpt-6.2-sol` | It read the file, reported a 2-unit lead and suggested a bar chart. The result had null usage. Two step ends contained counters. |
| Antigravity, `gemini-4-neon-low` | It used a tool, identified the 2-unit lead and proposed a chart. Usage was in step events. I observed a tool step and a later answer step with 64 text deltas. |
| Pi, `diffusion/deepseek-4.1-flash` | Offline selection succeeded. Creation failed for missing `DIFFUSION_API_KEY`. The run recorded the error and the session was closed with no pending run. **No Pi inference was demonstrated.** |

### Interruption and continuation

On the third dispatched Codex exec turn I requested a switch back to plan with a three-second operation limit. I saw `thread.started`, `turn.started` and commentary in the event file. No completed answer followed.

| Record | After the interruption | After explicit close |
| --- | --- | --- |
| Run | Finished with a deadline error, null output and `Uncertain=true` | Still present |
| Session | Confirmed `Mode=run`, requested `PendingMode=plan`, nonempty `PendingRun` | `Closed=true`, `ReleaseUnconfirmed=true`, pending evidence preserved |
| Next command | A new prompt was rejected before dispatch | Repeat close succeeded and repeated the warning |

Both Codex rollouts appeared in the native archive. The interrupted session still carried the warning. **Archival and proof that prior work stopped are different facts.** Claude and Antigravity closed locally. A later Claude resume was rejected.

### What steering and forking meant in use

I invoked the public adapter operations individually in an interactive Go client. The CLI has no steer or fork command.

| Operation | Codex app-server | Claude SDK |
| --- | --- | --- |
| Steer before a turn | `false, nil` | `false, nil` |
| Change a long report to one line after a tool read | `true, nil`. The answer changed to “finch-41 — 28”. | `true, nil`. The returned answer was still the long plan. A successful stream send did not establish that the returned generation incorporated it. |
| Fork and ask the child about the preceding answer | The child gave `finch-41/east`, 28 and average 7. | The child recalled `tern-58` and 28, and added `/north`. |
| Ask the original again | `finch-41` | `tern-58 28` |

I closed both parents and both children. I did not induce an app-server disconnect, SDK orphan replay, OS-level parent death, or exercise Windows, Pi tool execution or Antigravity steering. Those paths below are source findings.

### A counterexample to copying Go

The first exec turn recorded 110 output tokens. The second recorded 274. The native rollout showed successive cumulative counts of 50, 110, 252 and 274 and corresponding call counts of 50, 60, 142 and 22. The resumed turn added **164**. Adding the two Go reports would produce 384 for a session that used 274. The [exec mapper](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/internal/codexexec/turn.go#L184-L216) accepts the snapshot as turn usage. [Zig's distinction between session totals and deltas](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/zig/src/codex.zig#L119-L138) is worth keeping.

I also ran configuration creation twice in a temporary home and observed preservation on the second call. Offline explanation resolved a role with an effort override, a versioned Claude shorthand, a custom Pi endpoint and legacy Codex sandbox routing. It rejected the historical unpinned `flash` alias.

## Two entry points, five routes

The [public Go API](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/harness.go) lets a caller own several sessions through one provider adapter. A caller chooses the provider and passes a model, effort and directory. It can block in `RunTurn` while another goroutine steers or cancels. The [CLI](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/cmd/agent/provider.go) adds durable ownership to that API. It selects an adapter, acquires a session lock, invokes one operation, saves the result and exits.

| Route | Native identity and lifetime | Steer during a turn | Fork | What close does |
| --- | --- | --- | --- | --- |
| Fresh CLI `codex` | Internal exec adapter, one process per turn. Thread UUID from JSONL, rollout under saved Codex home. | Always false | Unsupported | Archive exact ID via CLI |
| CLI `codex-app-server` or library `codex.New` | Shared daemon thread. Many sessions can share one client connection. | Target current turn or acknowledge paused recovery | Native thread fork | Request archive and release routing |
| `claude` | UUID reserved locally. A fresh SDK process per turn uses Claude's persisted history. | Send into active stream | Reserve child now, fork parent on first child turn | Cancel and wait if active, forget local session |
| `agy` | Local session ID plus a conversation ID learned from the first visible print turn | Queue, interrupt and continue inside the original call | Explicitly unsupported | Cancel, reap and forget locally |
| `pi` | In-process agent with local and native IDs, history file and storage root | Queue and wait for delivery or settlement | Independent snapshot of a complete prefix | Dispose and remove temporary storage, preserve retained storage |

**Important API distinction.** Importing `go/codex` gets the app-server. The direct exec implementation is under `internal/`. Four public provider packages return adapters that implement the five-method interface. The CLI's private extension adds `SaveSession`, `LoadSession` and `DetachSession`. It does not expose every library operation as a command. `modelcatalog` is a separate public package. There is no Go workflow scheduler, fan-out API, replay engine or general automatic re-ask loop in this module.

**Concurrency differs by layer.** The CLI refuses a second operation on a busy ID. Inside the library, Claude and app-server reject overlapping turns, while Pi and Antigravity serialize calls with a per-session lock. Direct exec is a single-session worker. The caller controls a library turn's context. Closing an active library session can initiate cancellation even though a competing CLI close cannot acquire ownership.

## How a turn becomes resumable

Three IDs matter before looking at event IDs. A harness `session_…` identifies a saved conversation and its settings. A `run_…` identifies one attempted invocation. The provider has its own conversation or thread identity. An app-server thread also has native turn IDs. None of these can stand in for all the others.

### State on disk

The [command](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/cmd/agent/main.go#L129-L210) accepts one nonblank prompt for create or resume, and no prompt for close. It chooses the state root by `--state-dir`, then `AGENT_STATE_DIR`, then `~/.agent`. The configuration path stays in the user's home. [The records](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/cmd/agent/session.go#L23-L72) contain private work data.

| Path below state root | Contents and use |
| --- | --- |
| `sessions/<session>/session.json` | Harness ID, provider, actual transport, resolved model, effort, canonical workspace, legacy permissions or common mode, router, native arguments, pending run and mode, closing, closed and release status |
| `sessions/<session>/native.json` | Provider-specific continuation checkpoint. It may describe a reservation before a real conversation exists. Exec first writes it when the thread binds. |
| `sessions/<session>/owner.lock` | Exclusive operation ownership. The file's existence alone says nothing about who holds the lock. |
| `sessions/<session>/gimbal-pi-…/` | Retained Pi agent settings and native session history |
| `runs/<run>/run.json` | Session, original prompt, requested mode, optional schema, start and finish times, result, invalid bytes represented as text when necessary, error, uncertainty and separate detach error |
| `runs/<run>/events.jsonl` | Append-in-time event stream opened after native create or load. An early failure can have a run record without an event file. |

[Checkpoint writes](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/internal/checkpoint/file.go) use private temporary files, sync and rename. The event stream is written incrementally. It is an observation log. Recovery reads native state and checkpoints, never a reconstruction of prompts from this log.

### Order of operations

1. **Admit.** [Fresh creation](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/cmd/agent/session.go#L74-L194) resolves the selection, canonicalizes a real directory through symlinks, assigns an ID and acquires the lock. Resume reads the saved selection under lock. It rejects closed, closing and unresolved sessions. Explicit provider, model and effort must match saved strings. A repeated workdir must resolve to the same place. Roles, router changes, native arguments and legacy overrides cannot reselect a resumed session.
2. **Mark the attempt.** Write the initial run record and publish its ID as pending in the session before executing. Record the requested mode separately from the confirmed mode. Report the ID, state and run paths to stderr. Fresh dispatch also prints selection provenance.
3. **Bind.** [Create or load the native handle](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/cmd/agent/session.go#L381-L427). Arrange bounded detach and save the fresh reservation. Open the event stream. Send the prompt once. Plan adds a planning instruction to the native prompt while retaining the user's original prompt in the record.
4. **Observe and settle.** Serialize events as they arrive. Save the native handle again even if the turn context was cancelled. Detach releases this process's resources while preserving continuation. Record any detach error separately. Write the finished run before clearing a usable session's pending marker.
5. **Deliver.** [Successful stdout](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/cmd/agent/session.go#L223-L289) is decoded prose or the validated JSON value, ending with a newline. Diagnostics stay on stderr. When continuation is available the command includes the actual executable if necessary, absolute custom state root and harness ID, quoted for POSIX or PowerShell. A failed turn can still print a continuation.
6. **Retire.** [Close](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/cmd/agent/session.go#L346-L379) persists `Closing` first. It loads for release, invokes provider close and seals `Closed` on success. A failed release can leave it closing, eligible for another close. Missing native state or incomplete or uncertain pending evidence can produce `ReleaseUnconfirmed`. Repeated close is safe. History stays on disk.

### The decision after a turn

These are the ordinary branches in [runTurn](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/cmd/agent/session.go#L291-L344) and [execute](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/cmd/agent/session.go#L381-L427). The outcome of the answer and the ability to continue are separate.

| What happened | Answer and continuation |
| --- | --- |
| Successful turn and native save | Return answer, confirm requested mode, clear pending |
| `ErrInvalidOutput` and native save | The CLI rejects the answer and retains the attempt and any usage. Go still commits the requested mode and allows resume. That transition is a Go policy choice. An invalid answer alone cannot establish what permissions were applied or which effects occurred. |
| Definite create failure | Close the fresh local record. A definite load failure on an existing session can leave it available for a corrected attempt. |
| Ordinary failure during a fresh first turn | Leave pending even if a reservation exists. Go blocks another prompt because lazy allocation may never have produced a conversation. |
| Ordinary error during a resumed turn, successful save | Normally clear pending and keep the previously confirmed mode. This relies on the adapter classifying uncertainty correctly. |
| `DeliveryUncertain` or failed post-turn native save | Keep pending. No automatic resubmission. A later CLI resume is refused. The user can inspect the run and close the session. |
| Successful answer with detach failure alone | Preserve the answer and record the cleanup diagnostic independently. |

An outstanding `PendingRun` can exist without `Uncertain=true`. Only the typed uncertainty error sets that run flag. Conversely, a recorded finish time means the **worker** finished reporting, which does not prove the remote work stopped. `DeliveryUncertain.Accepted` distinguishes a seen acknowledgment from a request ID alone. The CLI records the uncertainty flag and error string, without a dedicated accepted field.

### Who owns cancellation

[The foreground program](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/cmd/agent/process.go) starts a dedicated turn worker and holds the only writer of a pipe. EOF cancels the worker if the parent exits. Interrupt, TERM and HUP request cancellation. Signal handlers are restored so another signal can force exit. Go's CLI imposes a positive operation timeout, default 20 minutes. Detach gets a separate 20-second cleanup context. The library accepts caller contexts.

- [Unix](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/internal/sessionlock/lease_unix.go) uses nonblocking exclusive locking. Dedicated children can inherit the lock. On success or classified invalid output, the worker unlocks explicitly so a deliberate background service need not block the next turn. After an unconfirmed exit an inheriting child can keep the session busy.
- [Windows](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/internal/sessionlock/lease_windows.go) opens a nonshared handle and uses a job object for the worker and children, disarming kill-on-close after completion.
- The shared Codex daemon is excluded from both forms of child ownership. The adapter can unsubscribe, interrupt one turn or archive one thread. Other daemon clients keep running.

## How a fresh request is routed

[User configuration](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/cmd/agent/config.go) is strict JSON at `~/.agent/config.json`. Setup publishes an editable starter without replacing an existing file. Reading a missing file yields empty settings, so a direct model can still work. The starter is not an automatic fallback. Keys are `default`, `providers`, `callers`, `roles`, `aliases`, `router` and `routers`. A Go role requires a model and can add effort. Role access and role tool filters are outside this Go format.

| Decision | Implemented rule |
| --- | --- |
| Model | Explicit model → named role's model → explicitly selected provider's configured model → recognized caller's default → global default. An explicit provider without a configured default at that step errors. A named role must exist even if its model is overridden. |
| Provider | A router selects Pi. An explicit route constrains recognized aliases. Otherwise infer from the family or a native prefix such as `claude-`, `gemini-`, `diffusion/`, `gpt-`, or o1/o3/o4. Explicit providers can take other native IDs. App-server accepts Codex aliases. |
| Caller | Recognized `AGENT_CALLER` wins. Otherwise use Claude and Codex native markers. Both markers together fall back to the global default. Only Claude and Codex have configurable caller defaults. Workers propagate the actual provider, map app-server to Codex and clear the nesting marker `CLAUDECODE` for Claude. |
| Version and pin | The [offline catalog](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/modelcatalog/catalog.go) supports listing families and members, numeric version comparison, latest or explicit versions, shorthand and native-ID resolution. Pins replace unversioned families, including the short Claude-prefixed spelling. They must target native IDs of the correct provider. Historical unversioned Antigravity families without a current target are rejected. |
| Effort | Explicit effort overrides role effort separately from the model. Codex accepts none, minimal, low, medium, high, xhigh and max. Claude and Antigravity accept low through max. An Antigravity ID with an effort suffix cannot take a conflicting effort. Pi rejects explicit nonempty effort. Native model support can still differ. |
| Provenance | [Selection](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/cmd/agent/selection.go) reports provider, transport, native model, effort, source and applicable role, caller, mode, effort source and router. `--explain` builds the selection without opening a conversation or checking entitlement. Fresh stderr shows it before forwarded native arguments take effect. |

## What access actually means

A fresh common session defaults to unattended run. Plan combines a prompt prefix with provider controls. A later turn can request a change in the same conversation. The last confirmed choice carries forward. The precise capability restrictions vary by route.

| Route | Run | Plan |
| --- | --- | --- |
| [Exec](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/internal/codexexec/turn.go#L17-L49) | Full access, approval never | Read-only sandbox, approval never, ignore user configuration and rules, disable hooks, apps, plugins, agent delegation, browsers, image generation, MCP dependency installation, MCP servers and search |
| [App-server](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/codex/policy.go) | Full access | Read-only. Both modes stabilize the tool inventory across a loaded thread by disabling configured MCP servers, plugins, hooks, agents, browser and search features. The sandbox also travels on the turn. |
| [Claude](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/claude/claude.go#L180-L254) | Bypass permissions with project/local settings and strict MCP configuration | Plan permission, only Read, Glob and Grep, no settings sources, hooks or slash commands, strict MCP. Common settings disable Claude's sandbox in both modes. Inspection rests on tool restriction. |
| [Antigravity](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/agy/policy.go) | Skip permissions | Request review, allow reads and deny writes, commands, unsandboxed operations, MCP and URL operations. Both modes normally supply a stable main agent with coding and finish tools, no inherited MCP or customizations, and slash commands disabled. |
| [Pi](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/pi/adapter.go#L59-L74) | read, bash, edit, write | read, grep, find, ls. Reapply the requested tools after restoring history. Bash runs with process access. |

**Other access paths.** [Forwarded arguments](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/cmd/agent/mode.go) are fresh, run-only exec or Antigravity arguments, split with quoting but without shell expansion. They persist and preclude switching to plan. Selectors that could replace the conversation are restricted. Antigravity skips the generated main agent when extras are supplied.

[Legacy controls](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/cmd/agent/provider.go) still select fixed permissions. A legacy `codex` checkpoint without a transport and a fresh `--codex-sandbox` use app-server. Its library also exposes workspace-write with the workdir as writable root and networking disabled. Claude supports native permission modes, text-only operation and library opt-in to user configuration. Pi distinguishes nil defaults, an empty tool list and an explicit allowlist. Antigravity exposes independent mode, sandbox and approval controls. Legacy flags cannot be mixed with common mode or forwarded arguments. These are Go compatibility paths only.

## What counts as an answer

The [result validator](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/result.go) checks a native adapter's proposed successful result once, preserving its bytes. Output must be a single valid UTF-8 JSON value with unique object names. Without a schema the library returns a JSON **string** and the CLI decodes it. With a schema the CLI precompiles the inline document before dispatch. The adapter validates the extracted value against the caller's schema locally, preserving numbers for validation. Malformed schemas and invalid answers are different failures.

Provider parsing precedes validation. A provider that has already decoded and re-encoded a value may have lost details of the original spelling. The validator can check only what reaches it. On invalid answers the adapter can return the attempted result alongside `ErrInvalidOutput`. The CLI preserves malformed unembeddable output in a separate text field. The module does not blindly ask the agent to do the work again.

| Route | Source of a terminal answer | What deserves scrutiny |
| --- | --- | --- |
| Exec | Successful exit, complete newline-delimited protocol, correct thread, started and completed turn, a completed agent message, and evidence the native rollout exists and advanced on resume | Uses the last completed agent message without preferring an explicit final phase. File size or modification time is a progress heuristic. |
| App-server | Matching thread and turn, terminal completed status and nonblank agent message. Prefers explicit final phase, otherwise orders messages by first appearance. Native history can supply a lost answer. | Completion is independent of rendering the transcript. An interrupted or failed turn has its own outcome. |
| Claude | Matching session, initialization and requesting status for the new prompt, then a qualifying success. Plain text skips explicit background or deferred-tool yields. Structured turns use a private waiting/completed envelope. | An old success, provisional value or first result frame need not answer this prompt. The exact envelope and invalid sentinel are Go mechanisms. |
| Antigravity | Matching required init and result identities, `SUCCESS`, then response text or native `structured_output` | A successful result can coexist with an unfinished diagnostic step. Missing structured output is invalid. |
| Pi | Settled assistant, no provider error, nonempty text. Schema is appended to the prompt and candidate JSON is extracted from the answer before validation. | Fence removal and first-to-last bracket slicing can change the candidate. This is best-effort extraction. |

## What a consumer can observe

[Event](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/harness.go#L44-L96) has a type, JSON data, optional ID, timestamp and metadata. Provider-specific `NativeRef` is available to the in-process callback and deliberately excluded from serialized JSON. The Go CLI saves events in the run directory. It has no public live-event flag. Reading a saved log is not equivalent to subscribing in process.

A turn may span multiple assistant steps, each with multiple text or reasoning parts and tool calls. A tool can finish after the assistant stops streaming. The last step, last visible text, last native message and validated turn result can all differ.

| Family | Meaning and coverage |
| --- | --- |
| Exec native frames | The whole JSONL object becomes event data, retaining its native type, e.g. `thread.started`, `turn.started`, `item.started`, `item.completed`, `turn.completed`, failure and error frames. Capped stderr becomes `codex.exec.diagnostic` after wait. There is no common step projection here. |
| `session.step.*` | Started, streamed, ended or failed where supported. Carry assistant identity, model, finish information and step usage. Pi maps message start and end. Antigravity treats agent responses and tool steps separately. A streamed step can still be awaiting tool outcomes. |
| `session.text.*`, `session.reasoning.*` | Start, delta and end by part ordinal when available. Claude and app-server handle reasoning. Pi's public projection emits text even though the internal decoder understands more. Antigravity emits text when its step updates contain deltas. |
| `session.tool.input.*`, `session.tool.*` | Name and call ID, argument boundaries, Claude argument deltas, parsed call, progress where available, result or error. Command output, file changes, MCP, collaboration and other native tools can appear here. Tool failure alone need not fail a turn. |
| Nested work | App-server isolates child projectors and attaches child events to the spawning tool. Claude attaches recognized child envelopes to parent-tool progress. This keeps the child's text and usage from completing the parent's step. |
| Controls and diagnostics | Claude and app-server can emit `permission.asked`, `permission.replied`, `session.retry.scheduled` and failures. Claude also emits `session.synthetic` diagnostics. App-server emits `session.connection` for recovery, pause and dropped display updates. The observer has no interactive approval API. |

**A callback error has no universal meaning in Go.** [App-server](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/codex/events.go) propagates sink failures while tolerating some display problems. [Exec](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/internal/codexexec/turn.go) records a stream error and evaluates it after waiting, potentially reporting uncertainty. [Antigravity](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/agy/events.go) propagates failure and interrupts its process. [Claude](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/claude/events.go) makes projection best effort, attempting a diagnostic. [Pi](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/pi/events.go) discards callback errors. A consumer cannot use the same callback failure as a reliable cross-provider cancel operation.

### Accounting by evidence source

The common result optionally maps **model name** to cost in USD, uncached input, visible output, reasoning, cache reads and cache writes. Missing individual counters or cost become zero. A missing *turn report* is nil. Treating zero as known-free or adding step and turn reports together produces incorrect totals.

- **Exec** subtracts cache reads from input and reasoning from output, carries cache writes separately and assigns the selected model. The resumed-turn overcount is demonstrated above.
- **App-server** uses raw response information and the last-call field of token updates, excluding cached reads, cache writes and reasoning from the corresponding totals. No model-level turn report. Resumed or forked streams can have less detail.
- **Claude** keeps the latest cumulative report for that SDK process, including automatic continuations. It prefers per-model `modelUsage` with costs and falls back to aggregate usage and total cost. Uncached input is already separate. Streamed step counters can arrive in parts.
- **Antigravity** has step counts only. Input already excludes cache hits. Thinking is separated from output. No provider cost report.
- **Pi** accumulates assistant message usage by model, including costs and cache components. A custom gateway may provide little usage data.

## Provider mechanics

### Codex exec

[Session](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/internal/codexexec/adapter.go) · [Command and protocol](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/internal/codexexec/turn.go) · [Unix cancellation](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/internal/codexexec/process_unix.go)

The adapter saves the resolved Codex home, workspace, model, effort and exact native ID. It passes the prompt through stdin and a schema through a temporary file. Resume checks the exact active rollout **before** submitting. The thread-start notification binds and checkpoints the UUID immediately. A mismatched ID, incomplete stream, unsuccessful process or missing rollout evidence after launch can produce an unresolved outcome. A seen turn start sets the acknowledgment bit. It does not query app-server history to reconcile.

The Unix process gets its own group. Cancellation signals the group with interrupt and gives the command a bounded wait. Close recognizes an already archived rollout and can archive by ID even if the workspace has disappeared. It has no daemon-style active-thread check.

### Codex app-server

[Connection](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/codex/rpc.go) · [Session and turn](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/codex/codex.go) · [Recovery](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/codex/recovery.go) · [Checkpoint](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/codex/executor.go)

The adapter discovers the machine's shared daemon, coordinates startup if needed, and speaks WebSocket JSON-RPC over its Unix socket. It initializes one client, routes replies by request ID and notifications by owned thread, and resubscribes known threads on redial. It releases the last client connection without stopping the daemon. Optional raw frame capture is private debugging data. Fork and resume check for archived threads and do not unarchive them.

1. Read status and page through native turns before submission, normally without loading large prior items. If previous work is in progress, request interruption and wait for it to settle. Cancellation while waiting can prevent the new prompt from being sent at all.
2. Send model, cwd, sandbox, approval policy, text, optional effort and schema. Correlate turn and thread. Refuse unexpected interactive requests and report the failure. Retry notifications owned by Codex can leave the step open. A slow display route can lose notifications with a reported gap.
3. On a lost start acknowledgment or transport break, keep the original call open and read full native history. Use the known turn ID or look for **one new turn containing the exact prompt** relative to the pre-submit snapshot. A generic “latest answer” is insufficient.
4. A completed turn supplies its answer. A failed turn supplies its failure. An active turn can be rejoined with already-seen answer content as a seed, without replaying historical tools or counters to the observer.
5. Unresolved recovery runs in batches of up to three attempts, then pauses. In the library, steering with `resume` acknowledges operator review and retries reconciliation. Under specific idle conditions that confirmation can authorize a same-thread follow-up asking the model to inspect existing work. Ordinary reconnection alone does not authorize another assignment. CLI `--resume` cannot steer a paused worker.
6. Cancellation requests a turn interrupt and checks notifications or history for terminal evidence. It can return an authoritative completion that raced cancellation, a context error for confirmed interruption, or typed uncertainty if stopping cannot be established. Detach unsubscribes. Retained close checks native activity before archive. Releasing local ownership is independent of remote success.

### Claude Code

[SDK lifecycle](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/claude/claude.go) · [Result attribution](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/claude/claude.go#L384-L534) · [Events](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/claude/events.go) · [Checkpoint](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/claude/executor.go)

The SDK process is scoped to a turn. A checkpoint holds UUID, model, effort, directory, fresh state, any pending fork parent and policy. A child is allocated before its first native turn, so Go's fork is lazy. The first child request supplies its own ID and a parent fork instruction. Subsequent requests resume the child. This differs from guaranteeing a frozen copy at the moment of the API call.

The process requests partial messages, observes raw frames before SDK conversion, sets a compaction window, and handles fatal startup stderr and assistant errors with request context. The active stream accepts additional messages. During initialization cancellation stops the process. After submission it requests an SDK interrupt, allows brief wind-down, then closes the stream and client. This path does not implement app-server history reconciliation.

The adapter guards against old successful results arriving during resume. It waits for initialization followed by requesting status. For structured work, a private schema preserves local references and distinguishes waiting with a witness from completed with a value. Only the completed inner value is returned for caller validation. Plain text uses native text and terminal reasons. Raw projection tracks message IDs, content indices, tool IDs, delayed results and nested work separately. An unparseable tool input can be shown while the model continues.

### Antigravity

[Process and controls](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/agy/agy.go) · [Tool policy](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/agy/policy.go) · [Events](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/agy/events.go) · [Checkpoint](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/agy/executor.go)

No hidden model call creates a conversation. A print process starts a new project or selects the retained conversation, streams JSON, receives the workdir, model, optional separate effort and optional schema. The adapter checks conversation identity on init, step updates and result. It tracks step indices and distinguishes streamed text, tools and terminal status. A structured result can settle the special `finish` tool even when there was no final tool update.

The result envelope ends the protocol. The adapter closes the output reader and reaps the process, with group termination on Unix. This allows completion even if a descendant keeps stdout open. An active steer queues a message and interrupts the print process. The run loop uses the learned conversation ID when available and continues with queued input. A true return acknowledges scheduling. Consumption remains unverified. Closing forgets local ownership. It does not delete the native conversation.

### Embedded Pi

[Adapter](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/pi/adapter.go) · [Router](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/pi/router.go) · [Persistence](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/pi/executor.go) · [Session](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/internal/pi/session/session.go) · [Agent loop](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/internal/pi/agent/loop.go)

Pi owns the work other routes delegate to a native binary. Its internal packages are significant even though callers still see the same five adapter methods.

| Responsibility | What runs in Go |
| --- | --- |
| Model and endpoint | Built-in Diffusion consults authenticated `/models` for limits, vision, reasoning and compatibility. A successfully read catalog missing an ID can use generated fallback metadata. A failed catalog fetch is an error. A custom router uses an exact ID, streaming Chat Completions and bearer authentication without requiring model discovery. |
| Configuration | Select a named router or one-off URL and credential variable. Remote HTTPS or loopback HTTP, no URL credentials, query or fragment, no redirect following. Default custom limits are 8,192 context and 1,024 output with adjustments for supplied bounds. Persist the endpoint and variable name, reread the value on load. Close needs neither a key nor a request. Library callers also have endpoint and key callback options. |
| Context and history | [Runtime](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/internal/pi/session/runtime.go) assembles settings, resources, agent instructions, skills, active tool guidance and transcript. [History](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/internal/pi/history/session_manager.go) stores messages and tool results, projects a branch and restores the conversation. [Compaction](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/internal/pi/session/compaction.go) can summarize at thresholds or overflow. Retry and compaction are internal session operations. |
| Model and tool loop | [Streaming decoder](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/internal/pi/providers/openai/stream.go) assembles text, reasoning and fragmented calls. The agent validates arguments, executes tools, appends results, processes queued messages and continues until settled. The loop supports serial and parallel tool batches. The harness observer exposes a subset of internal events. |
| Built-in tools | [Registry](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/internal/pi/session/tools.go) constructs read, grep, find, ls, bash, edit and write. The implementation includes text and image reads, result truncation, file changes and diffs, serialized file mutations, shell output handling and cancellation. Which tools are enabled is a separate choice. |
| Control and persistence | Steering waits for a matching queued message to leave the queue, settlement or cancellation. Leftover queues are cleared between turns. [Fork](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/go/internal/pi/session/fork.go) copies a complete conversation prefix, excluding unfinished tool batches. The child owns independent state and inherits restrictions. Saving a fork can move its history to a separately owned root. Load restores the saved route and reapplies common tool choices. Detach disposes memory and preserves history. |

## What this means for Zig

The [base rebuild in PR #85](https://github.com/tylergannon/agent-harness/pull/85) deliberately scoped itself to live turns. The [Claude addition in PR #86](https://github.com/tylergannon/agent-harness/pull/86) added a second print transport. The useful question is which promises a caller can rely on after the initial success.

### Capabilities worth carrying forward

| Caller need | Zig at this revision | What would demonstrate the missing behavior |
| --- | --- | --- |
| Continue the same assignment from another process | [CLI](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/zig/src/main.zig) accepts a native UUID and resolves provider, workspace, model and access again. [Library](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/zig/src/root.zig) can reuse a provider value. | Start with an alias in one workspace. Change defaults and launch elsewhere. Show the original conversation, resolved selection, workspace and intended access are restored or an explicit conflict is surfaced before work starts. |
| Keep one owner and distinguish cancel, detach and close | [Process runner](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/zig/src/process.zig) owns the immediate child, handles idle reads and sink errors. Codex can archive. No retained owner lock, durable pending outcome or general close state. | Observe a busy session, stop an active turn, inspect what actually happened, and prove the next process cannot duplicate unresolved work. A separate independent session should remain usable. |
| Know whether the answer belongs to this prompt | [Exec](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/zig/src/codex.zig) checks identity and turn framing. [Claude](https://github.com/tylergannon/agent-harness/blob/e6fbef1e3897849250434ab44227f78f8d1a25c3/zig/src/claude.zig) binds init, checks IDs and accepts one successful result. No SDK-style attribution or waiting protocol. | Observe a turn with intermediate messages, a tool effect and a later final answer. For providers with deferred work, establish which result belongs to the current request on resume. Use the actual transport's evidence. |
| Distinguish completed work from a usable answer | A schema path is forwarded. Callers can decode through `Codec(T)`. The CLI does not independently establish arbitrary schema conformance. | Show a completed edit whose answer cannot be decoded. Preserve the diagnostic and known usage, avoid rerunning the edit and report separately whether the conversation is safe to continue. |
| Observe real progress and account for it | Borrowed inline events, owned result, raw fallback, file changes and token counters. Claude reports blocks. The uniform usage shape lacks model-specific cost and attribution. | Follow a multi-step turn from tool arguments to result and answer. Distinguish child work, interim output and model charges. Check resumed usage against native evidence. |
| Control active work and branch context | Claude supports native fork. No active steering. Exec alone cannot provide the daemon control surface. | Change a live task after a tool event, observe the actual effect, then branch and independently continue both conversations. Document what the provider acknowledged. |
| Resolve and constrain a fresh task | Two provider defaults, alias map, unversioned families, explicit access. No full role, caller, router or offline explanation path. Claude read-only sets native plan mode. Exec sets the native sandbox. | Show the route and effective capabilities without inference, then verify the actual tool inventory and effects on a real task, including a narrower follow-up after a writable turn. |
| Use other execution models | App-server, Antigravity and embedded Pi are absent. | Demonstrate each route's distinct job. For app-server, rejoin prior work without duplicate effects. For Antigravity, continue the exact print conversation. For Pi, execute local tools, persist the conversation and restore tool restrictions against a real router. |

### Go behavior to leave behind or decide independently

| Classification | Evidence | Consequence for Zig |
| --- | --- | --- |
| **Observed accounting defect** | Resumed exec reported cumulative 274 as the turn amount. | Preserve the distinction between total, delta and unknown. Never add cumulative snapshots. |
| **Observed limit on a success claim** | Claude's successful steer send did not change the returned answer in the observed turn. Antigravity acknowledges queueing even earlier. | Describe the evidence available. Sending, consumption and a visibly revised answer are different claims. |
| **Source-level discrepancy** | Observer errors range from ignored to terminal uncertainty. Native references disappear from Go's JSON logs. Pi step metadata labels even custom routes as Diffusion. | Define explicit callback and serialization semantics. Preserve useful identity and truthful provenance. |
| **Heuristics** | Exec takes the last completed message and uses file changes as persistence evidence. Pi slices bracketed text. Claude can manufacture malformed JSON to signal a missing completion. | Use authoritative native signals where available. Surface missing or invalid answers directly. Avoid fabricated values and incidental transcript parsing. |
| **Policy choice** | Go confirms a requested mode on invalid output. It also allows most ordinary resumed failures to continue. | Answer validation alone says nothing about what access took effect or whether work stopped. Base those decisions on independent evidence. Neither transition is a Zig requirement. |
| **Compatibility only** | Hidden legacy flags, Go duration parsing, exact saved-string comparisons, CLI worker layout, provider-specific magic constants and file names. | Preserve meaningful selection and continuity. Decide migration needs separately. No reason to copy these mechanics into the Zig public API. |
| **Deliberate Zig differences** | Go has a 20-minute operation limit, dynamic JSON Schema validation and an interface implemented by several session maps. | Keep Zig's idle timeout, typed `Codec(T)`, closed provider union, borrowed event slices and caller-owned results. Decide the CLI's arbitrary-schema contract explicitly. |

**Suggested first demonstration.** Use the existing two transports to establish the retained-session behavior. A fresh process should be able to tell who owns the conversation, what restrictions apply, what is known about the prior turn and whether it is safe to submit another prompt. Keep those decisions separate from how a particular provider starts, streams and stops. A local checkpoint can retain the necessary facts without becoming a workflow engine or a player for recorded events.
