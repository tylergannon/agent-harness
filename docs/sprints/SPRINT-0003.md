# Sprint 0003: Claude Code and local model lanes

Chapter: `CHAPTER-0001` · The headless Rust harness

## Pyramid Index

- L0 · Run Fable, Opus and Sonnet through the Rust harness via native Claude Code.
- L1 · Correlated stream control, Go policy, safe fresh dogfood, then retained continuation, fork and steering.
- L2 · See Implementation Plan and the conformance evidence below.

## Overview

Add Claude Code through the public library used by the Rust CLI. Reuse the retained-session, child ownership, result and event boundaries from Sprint 0002. Claude requires duplex stream-json and writes control messages while reading the native stream. A committed result must belong to the current assignment. Give independently qualified local model lanes to the sprint loop as soon as they can run reliably.

## Use Cases

- Run a fresh workspace-writing planning or coding assignment on each requested Claude model from the local Rust CLI.
- Use common plan mode to inspect the same workspace with write tools unavailable. Apply equivalent restrictions to resume and fork where Go requires them.
- A Rust embedding caller receives progress, interrupts or steers an active turn, and can continue or fork the native conversation through the public API.

## Architecture

Go launches the Claude Agent SDK’s stream-json transport per turn. Keep a controlled stdin writer open for initialization, the prompt, interrupt and steering. Correlate controls and distinguish native init, init acknowledgement, prompt delivery, the post-submit admission barrier, and terminal answer. Preserve Go’s stale-success and stale-error distinctions. Keep ephemeral stream state per turn. Use the bounded ownership and cleanup path from Sprint 0002. Preserve Go’s schema wrapping, usage reporting and event mapping without retaining every raw event in memory.

Use the native subscription login for this chat’s model lanes. Allow the caller to intentionally supply Claude-specific auth to the Claude route where needed for compatibility, scoped to that child only. Never pass unrelated keys, dump environment values, or silently switch dogfood billing. Default user settings isolation and the explicit library user-config opt-in follow Go. Preserve common run/plan and legacy controls, including text-only and the native bypass flag. Remove nested Claude markers so invoking the harness from inside Claude still works.

Inspect the existing Rust Claude parser and control client for direct reuse. Compare the installed native wire contract and Go Agent SDK markers before choosing a dependency or porting a narrow portion. Keep command policy, durable records and public event conversion under the harness library. Leave provider-neutral changes small.

## Implementation Plan

1. Probe the installed native version and the pinned Go transport on isolated synthetic inputs. Verify stream initialization, the fresh and resume admission barrier, structured completion, env isolation and interruption. Use the Go 1.2.1 SDK transport and cached Rust prior art to anchor fixtures.
2. Implement fresh turns and common/legacy policy through the public API. Bound the duplex reader and writer. Cover correlated control errors, stale and foreign frames, result and usage projection, native ownership and failure states. Preserve strict text and schema validation, including waiting/completed envelopes and schema references. Unsupported native requests get a correlated error, without granting capabilities.
3. Qualify the first fresh-use release. Run an authenticated workspace write and a schema result, actual plan write refusal, an owned tool interrupt, and planted secret and user settings exclusion. Then run a native check on Fable, Opus, and Sonnet and record each reported model. Switch each passing lane to the verified local build by absolute path with its own private state. Keep using the other qualified launcher for any lane awaiting proof. Avoid reassigning an uncertain turn until its effects are accounted for.
4. Finish exact native retained resume and fork, pending and policy rejection, close and steering. Preserve the same authorized workdir after a separate-process resume. Confirm a new fork inherits context with a distinct ID. Exercise a Go-created checkpoint before making claims about cross-binary continuity. Use actual tool effects to distinguish a queued steer from delivery into a running process.
5. Verify the final candidate through the CLI and a downstream Rust consumer. Test protocol failures, credential and tool scope, foreground and owner loss, and existing Codex regressions. Run the workspace format, lint, test, release and hook checks.

## Files Summary

Claude adapter and stream projector, small shared transport changes where required, CLI dispatch via public API, scripted native fixtures and external consumer, and brief sanitized evidence.

## Definition of Done

- Scripted cases cover configuration policy, correlated control, admission, first-turn and restore, structured envelope handling including a schema-valid null, usage, steer, fork, native child interruption and uncertain delivery. Effects and identity agree with Go’s pinned behavior.
- Authenticated local release proves the requested Claude model lanes, actual plan/run file policy, same-thread structured recall across invocations, verified fork/steer where live behavior permits, and owned close. The passing Claude lanes are used for real chapter work.
- A downstream Rust consumer uses the public API for the same behavior. No unrelated credential or default user config reaches the native child. Existing Codex proofs remain green.
- Format, Clippy, workspace tests and hooks pass. Identify the exact tested binary, native version, Go pin, and any still-open claims.

## Risks and Mitigations

Headless CLI versions can change frame order and option support. A stale result or disconnected receiver can obscure tool effects. Check native frames and interruption before adopting the route. Retain an uncertain result if affirmative completion or release cannot be established.

## Dependencies

Start with `docs/SEMANTIC-INDEX.md` and Sprint 0003 intent. Go source pin `ba037125f8fc0b9edf81c5d40245c9078fce58b8`, especially `claude/claude.go:83-142,165-340,361-519`, completion and event helpers and fixtures, and `cmd/agent/session.go:196-241,291-426`. The SDK transport is `github.com/tylergannon/claude-agent-sdk-go@v1.2.1`. Cached Rust comparison is getlatentic/agent-harness `cd42566aab9e21903e96b4d59ab7e674f7fb415d`, including `crates/agent-harness/src/claude/{mod,parser,control}.rs`.

## Open Questions

Resolve concrete protocol and dependency gaps in the first probe. A native login that cannot serve a requested model is a blocker for that lane. An alternate billable account requires the user’s decision.

## Results

The local Claude route passed authenticated fresh use for Fable 5.2, Opus 5.5, and Sonnet 5.5. It proved a run-mode workspace write, read-only plan policy, same-conversation resume, a fork with a distinct native ID, live steering and interruption, and a Go-to-Rust-to-Go continuation. Fable produced and peer-reviewed the Antigravity sprint draft through the Rust library and CLI.

The qualified release SHA-256 was `0a5091c95375267c0806f97d44707976a6e6dc98797d3c51597ee88b63b74679`. All three models passed separate-process, same-thread structured recall and close on this exact build using the pinned Go live test. The CLI uses native login. An embedding caller can specify Claude-only authentication explicitly, and tests prove unrelated and ambient overrides stay out of children. A recorded `claude.steer` event accounts for accepted input at the terminal boundary. If its late native effects cannot be settled, the turn stays pending. Tests also cover stale failure after submission, nested background tool events, and confirmed results followed by slow release.

Workspace formatting, strict Clippy, 106 tests and doctests, and 247 conformance rows with 243 live Go comparisons passed. Linux live proof, rare legacy checkpoint mismatches, and the interrupt fallback after a failed steer write remain chapter qualification items.
