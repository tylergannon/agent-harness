# Sprint 0002: Direct Codex CLI and local dogfooding

Chapter: `CHAPTER-0001` · The headless Rust harness

## Pyramid Index

- L0 · Run a Sol planning assignment through the public Rust harness and local CLI.
- L1 · Direct Codex JSONL, bounded process ownership, retained identity, and results. Qualify fresh dogfood before relying on resume.
- L2 · See Implementation Plan and Definition of Done.

## Overview

Add the first native route to the Rust harness using `codex exec --json`. Preserve Go’s public behavior on this route while keeping demonstration state separate from existing Go sessions. CLI code owns argument parsing, signal entry points and presentation. The library owns the session, native transport, policy, stream and durable outcome. Model-authenticated first-turn work is the earliest useful dogfood milestone.

## Use Cases

- Run the Sol planning lane against a local release build in an explicitly selected workspace. Observe progress and the requested draft before using it in the next planning round.
- A separate Rust consumer creates a session, starts a turn, reads progress, and handles result or cancellation through the public library API.
- A process can resume from another cwd, preserving the native thread, workspace, model and policy. Close targets the same native thread.

## Architecture

Keep provider and transport selection typed inside the library. Keep Go’s wire and data conventions at its compatibility seams. Use the standard process, file-lock and I/O APIs and maintained crates for signal handling, scoped descriptor mapping, durable writes and schema validation as needed. The cached `cli-stream` is valuable prior art. Its cancel signal, inherited environment, unbounded line framing and lossy decoding make it unsuitable as the whole runner for this route. Prefer a narrow blocking supervisor and per-pipe readers until a measured workload warrants a runtime. Record crate probes that drive further exceptions.

Use the native CLI’s existing login. Pass the required home, runtime and workspace variables without exposing unrelated credentials. Never load the project’s `.env` for Codex. Qualify the native environment policy with actual tool use. Stream JSONL progressively with bounded line and queue sizes, a bounded diagnostic buffer and cancellation that stays responsive when the observer stalls. Go’s delivery distinction is authoritative. A thread ID proves identity, a start acknowledgement proves admission, and confirmed completion needs the terminal result and native rollout evidence.

Keep one exclusive owner through native cleanup and durable checkpointing. A foreground process can forward cancellation through a liveness pipe to a turn worker. Prove a safe spawn-scoped lease or equivalent durable exclusion when the turn owner dies. Forking in an embedder must not accidentally pass the lease to unrelated children. Use Rust’s workspace lint rules. Exercise both the foreground-death and actual owner-death cases. Never replay an ambiguous assignment.

## Implementation Plan

1. Reconcile finalized Sprint 001 public APIs and probe the installed Codex version with the pinned Go source and test fixture. Verify argv, native stdout framing, process interruption, exact rollout identity, credentials needed by the selected native login and a safe supervisor/lease mechanism on the host. Use a disposable workspace and planted synthetic unrelated credential.
2. Add the public native API and a minimal direct Codex adapter. Use a private schema file and stdin for the prompt. Preserve deliberate Go run/plan flags and command restrictions, event ordering and usage shape. Classify launch failures, invalid schema, invalid completed output and uncertain delivery. Forward supported events before exit. Other transports reject execution before creating native state.
3. Wire the library through the local CLI and lightweight durable records. Write pending intent before native dispatch, save acknowledged identity, and save the outcome before clearing pending. Terminate owned work with native interrupt and bounded cleanup. Close or archive only the owned native thread. Run a deterministic CLI fixture and an independent public-API consumer.
4. **Fresh dogfood checkpoint.** Build a local release binary, exercise a live Sol planning assignment that actually writes a file, check result-only stdout and owned close, and prove interruption and foreground loss without orphaned workspace work. Once this passes, route fresh Sol assignments through that binary by absolute path and private Rust state root. Keep unverified work off that path. After an ambiguous run, inspect its effects before considering another assignment.
5. Finish cross-process resume, exact native identity and mode restoration, run/plan transitions, contention, previously closed and pending session rejection and idempotent close. Probe Go-shaped checkpoint compatibility. If cross-binary continuation still needs work, record the exact gap and keep that claim open for the chapter.
6. Qualify the final release binary. Repeat same-thread structured recall in another process and cwd, check actual run/plan workspace effects, test foreground and owner loss independently, and prove an unrelated process survives cleanup. Run the full workspace checks and hooks.

## Files Summary

Library native adapter, session ownership and result modules. CLI dispatch through the public API. Downstream consumer, minimal fixture and opt-in authenticated tests. Toolchain, dependency and README changes only as required.

## Definition of Done

- Scripted fixture proves event delivery before exit, result and usage behavior, native-ID persistence, unresolved delivery, cross-process lock exclusion, and parent/owner death handling. The fixture proves conflicting requests or retry after uncertainty make no additional native call.
- The exact local release build passes authenticated Sol work, separate-process same-ID structured recall, supported mode transitions, and close. The Sol lane uses the local Rust build after the applicable checkpoint passes.
- A separate consumer exercises the same library API. Child processes and records do not receive a planted unrelated credential. `.env` stays ignored and unstaged.
- Workspace formatting, lint, tests, and local hooks pass. Report the Rust revision, Go pin, actual Codex version, proof for each behavior and concrete unresolved gaps.

## Risks and Mitigations

A transport response can disappear after real tool effects. Preserve exclusion and uncertainty through disconnects. Native Codex descendants may have separate process groups, so prove interruption against real work. Keep dogfood separate from Go state until interoperability is demonstrated. Check that plan restrictions cover actual file tools.

## Dependencies

Read `docs/SEMANTIC-INDEX.md` and the sprint intent. Compare the pinned Go source in `harness.go:10-115`, `result.go:13-59`, `internal/codexexec/{adapter,turn,process_unix}.go`, `cmd/agent/{session,process,process_unix_test,live_test}.go`, and `internal/sessionlock/lease_unix.go`. Read the cached Rust Codex adapter and `cli-stream` source at `cd42566aab9e21903e96b4d59ab7e674f7fb415d`, including `crates/cli-stream/src/process.rs:354-697`.

## Open Questions

The safe supervisor and lease details are decided by the native feasibility probe. A material blocker must keep the affected acceptance claim open.

## Results

The local release passed authenticated Sol workspace work, stream records, plan/run policy, interruption, foreground loss, and owned archive. The Sol lane then wrote its Sprint 0003 draft and critique through the Rust CLI with a private state root. The qualified release SHA-256 was `7a8a4b5a7a6c2e2bc860d62f9cc53d751d771c26a38fc61518330f6838cffc2e`. It passed separate-process same-thread structured continuation using the pinned Go live test.

Go and Rust each resumed the other's native Codex session, including actual native recall before the final repairs and both directions through the scripted fixture afterward. The fixture verifies separate owner loss, contention, stalled and disconnected observers, pending exclusion, and invalid schema rejection before dispatch. A descendant retaining output pipes reproduced a 700 ms timeout running for over eight seconds. The repaired release bounded that case to under one second and kept the outcome unresolved.

Rust formatting, strict workspace Clippy, 88 tests and doctests, the 247-row conformance table with 243 live Go comparisons, and 28 release session tests passed. Scripted cleanup and lease tests run on macOS here. Linux live qualification, exact large-number schema behavior, and the case where native Codex is itself force-killed while separately grouped tools survive remain chapter-level checks.
