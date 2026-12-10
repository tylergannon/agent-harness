# Sprint 0006 · Headless Pi runtime and router

## Pyramid Index

- L0 · Run a real Pi session through the Rust CLI and library with Go-compatible router, tools and events.
- L1 · Reuse the headless agent loop and Chat Completions codec, protect credentials, and bound both stream boundaries.
- L2 · See Implementation Plan, Definition of Done, and pinned sources.

## Overview

Deliver the first fresh headless Pi turn. Use the existing `Store`, public observation and steering interfaces, and CLI route. A completion may involve multiple model requests and tools. Keep internal message, tool, queue and settlement transitions accurate while projecting Go's public event sequence. This sprint supplies no frontend. The next sprint completes retained continuation, Go history import, fork and compaction.

## Use Cases

- A Go-compatible custom router or the built-in Diffusion router runs with the exact configured model and credential authority.
- A library consumer or CLI caller receives ordered incremental events, can observe an accepted steer's consumption, and receives a terminal outcome. A detached observer or cancelled turn cannot keep a request or tool running without an accounted runtime state.
- Run mode can edit the selected workspace. Plan mode can use the Go read-only tool inventory and an attempted mutator cannot take effect.

## Architecture

### Existing crates and source distribution

Use `pi-agent` and the existing `pi-ai` Chat Completions implementation from the pinned `pi-rust` revision, through the injected stream and awaited sink. The four-crate normal closure resolves without the UI, coding-agent or JavaScript runtime. Keep that subset reproducible from a clean checkout with original licenses and pin. Upstream is unpublished at this revision. Use a minimal vendored source subset if the two required streaming hooks cannot be obtained through an existing maintained revision. Preserve the version provenance and auditable source delta, including its required build input, and ensure no development CLI is linked to the product. Verify Cargo feature unification at integration. The pinned Pi workspace enables Serde JSON preserve_order for its transcripts, which can change existing Rust map serialization. Keep Go's required field order at the existing compatibility boundaries, exercise the whole differential table, and preserve the Pi transcript behavior.

The existing `async-openai` client supports injected transport and custom protocol types, but the cached implementation has an unbounded stream queue and its BYOT path would require us to assemble Pi tool fragments, replay reasoning and replace provider compatibility logic. Reuse the existing Pi codec and a caller-owned no-redirect client. Prefer established crates and standard filesystem primitives for Go tool behavior. Consider only individually reusable headless tool code from the reference. Keep the full coding-agent and durable application dependency trees outside this adapter.

### Memory and termination

Port the proven opt-in reader gate between SSE frames and an explicit receiver-close signal. Wait for capacity before pulling the next frame. Keep the pinned synchronous codec and its default behavior for other callers. Reserve space before allocating a burst of snapshots. A single SSE frame and finalization can each generate several events, and decoded multiline SSE data needs a cumulative bound. Count input frame bytes, total response bytes, staged burst bytes, retained snapshots, and the in-flight public publication. Verify the upper bound for tool-heavy bursts and settlement. Keep the single authoritative partial answer, and retain only meaningful committed messages and bounded tool output. If ordinary workloads still exceed the measured budget, make progress updates compact at the codec boundary with targeted evidence. Do not silently discard text or settlement to improve memory figures.

Own provider lifetime independently from public delivery. Race capacity, headers and body waits with cancellation and receiver closure. Give completion an independent path when the public observer is stalled. Cancellation and detach stop native provider and scoped tools, seal steering, and release their resources. A synchronous callback already executing returns on the caller's stack. Prove native teardown independently from that callback and use the existing cancel-aware channel observer to prove bounded return. Preserve the common Store observer-error rule and keep write effects uncertain where native cessation or journaling is unconfirmed.

### Go router and tool contract

Read the saved authority from Go-compatible selection. Validate the router again at admission. A custom router keeps the exact supplied model ID and token limits. The built-in Diffusion route uses the pinned normalization, catalog metadata and model fallbacks. Apply Go's actual documented request shape and no-redirect behavior, including catalog, retry classification and per-model reasoning. Keep credentials explicit and redacted. They belong in the authorized request, never in a retained checkpoint, error body, tracing, or tool child environment. The local actual proof reads the existing `.env` value privately only for the exact invocation and uses a separate workspace. All scripted proof uses synthetic values.

Common run uses `read`, `bash`, `edit` and `write`. Common plan uses `read`, `grep`, `find` and `ls`. Legacy settings retain explicit tool selection semantics. Enforce the effective allowlist at actual execution. Use the existing supervised child process for Bash, scope workdir and environment, and bound output and retained bytes without stripping Go's meaningful result or truncation fields. Check ordinary tool arguments, text results and errors against the fixtures.

Match Go event types and data, including text ordinal, tool identity, complete input, tool result and assistant step accounting. Keep reasoning in context for provider replay without adding new public reasoning events. Compare a mixed frame, where event ordering can differ between the pinned codecs. Final tool arguments come from the authoritative parsed completion, never partial fragments. Keep Go's schema prompt and final output extraction and validate through the common library path. A completed assistant message does not settle a turn with outstanding tool work.

Steering is scoped to an active turn. Use unique waiter identities internally. A steer receipt confirms it was consumed through the native loop's steering source, not its entry into the queue. Preserve Go's poll timing and one-at-a-time consumption, and guard the first poll if the Go runtime skips it. Clear undelivered messages and their waiters during cancellation and settlement. Test a steer at the settlement boundary as well as duplicate message text.

### Durable admission

Write pending intent before provider work. Checkpoint native identity and private work paths before dispatch. Persist finalized transcript data as durable boundaries without storing every delta. Record the start of a mutation before running it, then its result, and save the run outcome before clearing pending. If a process or write failure leaves a side effect uncertain, keep the session non-replayable. Close operates with local state and no router credential.

A Rust-written checkpoint must either restore its actual prior messages through the pinned Go reader or explicitly prevent resume until the history sprint. Demonstrate that no apparently valid state silently opens with an empty conversation. Keep the relevant Go native checkpoint and history shape in scope. Avoid a parallel session model that Sprint 0007 would have to replace.

## Implementation Plan

1. Validate the four-crate source package and bounded existing codec. Reuse the working caller-client and reader-gate lab patches. Add precise per-frame, response and burst bounds and receiver-drop, cancellation and finalization handling. Measure a small paused stream and a realistic tool batch. Run the existing codec regressions and build from the repository without a cache path dependency.
2. Route fresh Pi sessions through the public harness and the CLI. Port router resolution, scoped authentication, tool contracts, and Go's structured result rules. Use synthetic loopback and a pinned Go comparison for fresh custom routing, exact request and event semantics, plan denials, run effects, tool fragment parsing and multi-request reasoning replay.
3. Finish the active-turn lifecycle and checkpoint ordering. Exercise the public consumer with steering before and after consumption, cancellation, a full observer, tool failure and stable result identity. Prove no lost required event, orphaned task, or silent continuation on unsupported history.
4. Qualify the exact Rust release with one authenticated Diffusion turn using the authorized local credential without exposing it. Rerun workspace rustfmt, strict workspace Clippy and hooks, workspace tests, pinned Go differential, and the no-UI dependency check. Record release digest, measurements, proof scope and outstanding retained history work.

## Definition of Done

- A public Rust consumer and the CLI run the same fresh Pi operation. Synthetic proof covers prompt, visible incremental events, interleaved completed tool inputs, usage, structured output, real tool effects and plan denials.
- A paused observer and representative tool burst respect the recorded budget. Cancel and receiver drop release provider and tool work, and the terminal outcome and steering receipts are deterministic. The lifted codec cases remain green.
- Actual Diffusion auth works on the exact local build. Redirects and unintended credential propagation are ruled out with synthetic assertions. The real credential was never included in logs, tool arguments, tracked files or retained state.
- Fresh checkpoints and pending records preserve what happened. Go either reads the real recorded context or refuses unsupported resume. Retained compatibility, independent history fork and compaction are the next sprint.
- Format, strict Clippy, workspace tests, pinned Go comparisons, hooks, and headless build graph checks pass.

## Dependencies

Use the project's semantic-index comparison, integration, sessions and validation routes. Go compatibility pin is `ba037125f8fc0b9edf81c5d40245c9078fce58b8` at `pi/{adapter,events,executor,router}.go`, `internal/pi/{session,agent,history,providers/openai}`, and `cmd/agent/router_test.go`. Rust Pi pin is `d6976c336945d3a60498be5d1d319ea51ea6b31c` at `crates/pi-agent/src/agent_loop.rs` and `crates/pi-ai/src/{stream,registry,sse,providers/common}.rs` and the Chat Completions module. The local lab and independent review sources are documented under the sprint proof directory.

## Verification

The isolated locked release built without a peer checkout or network package access. Its SHA-256 was `b4da12403e158fc905d7ec3e1663a231231ccccc8c49943978b7e3d4ca7c86a1`. That exact Darwin arm64 executable completed one authenticated Diffusion plan turn using `diffusion/deepseek-4.1-flash`, called `read` for a disposable witness, and returned the exact structured value. Local close worked without the key. The proof checked that the key was absent from command output, retained state, and the staged or tracked source tree.

Pinned Go and Rust matched the stable synthetic request fields, tool schemas, reasoned and fragmented tool replay, and public event order for fresh plan and run. Additional fixtures passed for a read window in a file larger than 2 MiB, a 100 KiB source write from one frame, a write rejected without leaving an uncertain assignment, and an edit that preserved unrelated non-UTF-8 bytes. A synthetic split-key echo was refused. The selected router credential remained absent from the Bash child. An earlier Go retry error after successful completion was reproduced, and Rust returned the successful retry. Go refused to reopen the explicitly marked fresh-only Rust preview history without sending another request. The downstream Rust consumer confirmed steering receipt on consumption, settlement and cancellation, including provider socket and owned Bash group cleanup with a stalled observer.

The final codec drains a frame before reading the next one and bounds the frame, response wire, decoded reply, per-tool arguments, and per-batch arguments independently. The application retains at most one queued public event. The transcript journal bounds aggregate turn context. It serializes writes and edits to the same resolved file and releases unrelated paths independently. Three paired trials gave median summed active RSS of **12.56 MiB** on Rust versus **39.45 MiB** on Go for the 128 KiB stream, and **13.92 MiB** versus **40.50 MiB** for a 16-tool batch. These are fresh synthetic Pi workloads with no native provider child. The release also passed the headless graph, 182 workspace tests and doctests including the 245-row conformance suite, 79 vendored Chat Completions cases, 21 SSE-filtered cases, workspace and vendor Clippy, the worktree hooks, and Linux-target workspace Clippy. Linux runtime was outside this proof.

Sprint 0007 owns Go-readable retained history, fork and compaction. Full fuzzy text edits, image rescaling, resource settings and Go session-level recovery beyond the demonstrated retry remain chapter qualification items.
