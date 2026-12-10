# Sprint 0007 · Retained headless Pi

Chapter: CHAPTER-0001

## Pyramid Index

- L0 · Continue and fork a Pi conversation across Rust and Go with preserved context and authority.
- L1 · Go v3 checkpoint and history fidelity, bounded projection and compaction, independent release.
- L2 · See the implementation plan, exact proofs and pinned sources.

## Overview

Complete the Pi route through the Rust public session API and CLI. Keep the proved Sprint 0006 router, tool policy, streaming and steering boundary. Interoperate with Go-created history, write Go-readable retained context, fork an independent child, and apply native compaction. Preserve the chapter's headless dependency graph.

## Use Cases

- A Go-created session continues against the same native model, workspace, conversation and authorized router in Rust. A later Go process resumes the resulting context.
- A Rust child begins at the same completed history boundary as its parent and preserves its own subsequent turns after the parent closes. A compacted parent retains its intended summary and history cut.
- A caller can close retained state without credentials. An incomplete tool history has a defined result and cannot repeat a prior mutation as a side effect of resume.

## Architecture

### Go-compatible state

Reuse the current `Store` lease, outcome files, router types, private paths, fresh turn and steering interfaces. Establish the current Sprint 0006 adapter and any temporary history format before implementing. Go v3 is the supported native format. Use exact Go checkpoint fields, including the separate adapter ID and native history ID, and validate native identity, workdir, model and retained path before reading or modifying state. Reject conflicting explicit resume selection before dispatch. Resolve the saved router, including the absent-router legacy meaning, independently from ambient fresh configuration. Preserve the nil and empty tool representations at the checkpoint boundary and apply the effective current common policy after replaying native tool declarations. Legacy tools and policy remain fixed.

Read with one small offset index over recognized JSONL headers and entries. Select the same last recognized leaf and reconstruct the parent chain, settings, tool changes, compaction and context edits. Preserve valid unknown unreferenced records on disk without making them the selected leaf. Accept a complete valid final record without a newline and separate it before appending. Refuse any nonblank malformed or torn JSON record, any recognized record that fails its schema, and any active chain with a missing parent, cycle or ambiguous duplicate ID. Refuse a missing or empty file when the checkpoint claims retained history. Validation makes no writes. Bound individual lines, file and index sizes, native context materialization, and provider request payloads. Preserve observable context or report the limit before dispatch. Keep the Go distinctions between ordered sections, sorted map encodings, tool arguments and message body wire types. Round-trip the exact known message and entry variants before using fork or compaction.

Write run intent before provider work, save the native identity and absolute owned history location before dispatch, and append finalized ordered messages and receipts under the lease. Sync the required native transcript and state before committing the outcome and clearing pending. Reuse mutation start/result records and preserve session.json PendingRun if effects or cessation cannot be confirmed. It is the shared refusal boundary between Go and Rust. Do not clear it based only on a Rust journal diagnosis. A settled imported incomplete batch can project Go's placeholder tool results into the provider request without writing invented durable history or executing historic tools. A fork truncates that batch at the last complete boundary.

### Fork, compaction and release

Fork the complete active branch in the parent lease and publish the child only after its independent history and checkpoint are durable. Reuse a direct owned child write, preserving raw supported payloads and required parent/cut links. Preserve only the authorized tool and settings snapshot. Validate paths, component containment and link handling before copying or deleting. Assign a distinct new native history ID and treat the parent reference as provenance. A child remains available when a nonretaining parent history is physically removed.

Use Go's context-window checks, reserve and recent-token settings, active branch cut algorithm, summary prompt and persisted summary entry. Apply the Go system-message snapshot and context-edit projection. Distinguish ordinary automatic compaction from one safe recovery after a provider context-overflow response. Avoid duplicate summary writes, uncontrolled repeat or replay of a mutating tool. Resolve summary requests using the same saved authority and Go-compatible result semantics. Resolve both the workspace and retained-agent settings at Go precedence. Size the fixture so the fallback content estimate crosses its configured threshold, confirm the pinned Go control's exact cut first, and keep normal production defaults. Automatic compaction introduces no public manual trigger.

The pinned Go CLI writes a valid `compaction` entry and keeps the correct recent turn, but a new Go invocation drops the persisted summary from its next model request. Reproduced in `compaction-oracle.py` with a two-turn, 4,096-token synthetic router. Persist the same Go-readable cut and summary. Preserve the summary in Rust's provider projection as intended by the Pi session model, and record both the Go storage interoperability and this deliberate context-preservation difference. Check Rust's outgoing summary instead of accepting a silently truncated continuation.

Detach releases runtime resources while retaining requested files. Close needs no router key and only touches owned state. Keep an uncertain release visible and distinguish it from a valid retained session with deleted parent storage. Use the public Rust API through the CLI and a downstream crate.

## Implementation Plan

1. Resolve the landed Sprint 0006 checkpoint, resume validation and journal contract, inspect the complete Cargo JSON feature graph, and check the existing Go differential. Record exact Go checkpoints and v3 history with the pinned synthetic router. Add typed, bounded read and projection. Compare both provider request semantics and the known retained JSONL records with Go. Cover unsupported versions, incomplete or malformed history, and preserved authority.
2. Wire public Rust retained open and append, legacy mode/tools, same-session recall and credential-free close. Verify outcome and mutation ordering under the session lease and one interruption or journal-write failure. Recheck which Sprint 0006 preview records can safely be adopted without weakening closure.
3. Add isolated fork under ownership checks, prove completed-prefix behavior during a settled interrupted batch, and implement headless compaction using the reference context and summary semantics. Exercise the threshold and overflow paths with an ordinary small fixture and record the selected kept ID.
4. Run the integrated Go → Rust → Go scenario below, strict workspace checks and the pinned Go table. Qualify exact local Rust authenticated continuation and close on Diffusion without exposing the credential. Measure retained data loading and cleanup on a representative history.

## Definition of Done

- Pinned Go starts with a scripted tool call and result. Rust resumes through the public API, preserving the native ID, role ordering, exact tool result, saved router and effective tools. An alternate ambient fresh router does not receive a request. Verify a genuine restored run → plan turn through Rust by observing a rejected native write and an unchanged file.
- Rust forks a child and adds independent post-fork work. Pinned Go resumes both and sees their correct histories and plan authority. Rust closes the parent offline, and a separate case confirms physical removal leaves the child usable. On a separate compacted conversation, Go reads the Rust-written history and applies the recorded cut. An independent Rust continuation sends the retained summary and kept turn, and drops the compacted raw prefix.
- A failure after a mutating effect leaves the appropriate pending state and prevents replay. A settled legacy incomplete batch presents Go's wire-level placeholder behavior. Malformed or missing retained context is treated explicitly and causes no unintended new conversation.
- Exact release authenticated Diffusion fresh and continued turns succeed with native identity retained, followed by credential-free close. The credential does not appear in output, state or tracked files.
- Workspace formatting, strict Clippy, tests, hooks, pinned Go comparisons and the no-frontend graph pass. Record native version, release digest, resource measurements and any remaining platform limits.

## Dependencies

Use the pinned Go revision `ba037125f8fc0b9edf81c5d40245c9078fce58b8` and semantic-index session and integration routes. Main anchors are `pi/{adapter,executor,router}.go`, `internal/pi/history/{session_manager,context}.go`, `internal/pi/session/{session,fork,compaction}.go`, `internal/pi/wire/transformmessages.go` and the CLI session and router tests. Compare the standalone storage and summary helpers from Rust Pi `d6976c336945d3a60498be5d1d319ea51ea6b31c` and the upstream TypeScript Pi reference. Review the existing Sprint 0006 journal and cache mapping before choosing the smallest compatible code to reuse.

## Verification

- The macOS arm64 release built with Rust 1.99.0 had SHA-256 `3880c42cd8d422db233ce1c5cccc59ef7445af9a236133490470f7903ded4f12`. The pinned Go executable had SHA-256 `dbc96354aae0b52323e495af1df0cbf9dd15dab262136b153cfe7f4974386286`.
- Independent loopback checks passed Go → Rust → Go continuation, a fork usable after physical parent history removal, a 9 MiB inactive branch, compaction summary replay after fork, an orphaned call followed by settled history, and a settled answer whose projection exceeds the continuation budget. A journal fault after one mutation left a pending run, and both binaries refused replay. A Go-created read-only tool list stayed read-only after workspace defaults widened.
- The authenticated Rust release performed a fresh router turn with a read tool, recalled the value in a second invocation of the same native session, and closed with the credential removed. The exact credential scan passed for captured output, saved state, and tracked files.
- The pre-lint candidate (`a15b21a38381…`) resumed the short and 9 MiB histories in a median of 0.09 s each over three invocations. Peak RSS was 9.6 MiB and 11.7 MiB respectively. Offline close took a median of 0.02 s over six invocations per fixture and stayed below 4 MiB peak RSS. The public downstream fixture exercised compaction recovery and observer cancellation. The workspace, pinned Go differential and 718 vendored Pi codec tests passed on macOS. Strict Clippy cross-checked Linux x86_64 and arm64.
- Rust sends the persisted compaction summary on the provider wire. The Go reference writes and reads the same retained cut and omits the summary from its next request. Fresh-only Sprint 0006 previews return an explicit continuation refusal and can be closed locally.
