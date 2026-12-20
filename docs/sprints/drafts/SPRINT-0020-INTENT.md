# Sprint 0020 Intent: Durable Zig sessions for Codex and Claude

## Seed

> Need to get towards a full / complete / usable agent harness matching the upstream Go as described in [go-behavior.md](../../../inspiration/go-behavior.md)
>
> Suggest a subset of the behavior to implement now, in Zig.

Plan the proposed first slice. Let a different process continue an assignment by harness ID, change access explicitly, inspect real work, refuse a second owner, retain uncertainty across interruption and close safely. Cover both current transports.

## Planning Lanes

Claude Fable 5.2 (`claude-fable-5-2`) and Codex Astra 6.3 (`gpt-6.3-astra`) as requested. Independent drafts then cross-critique. Orchestrator handles interview and synthesis. Gemini disabled.

## Context

- At `68c0a9e`, the Zig CLI accepts native UUIDs and reloads selection each time. The in-memory union can continue turns. Codex can archive, Claude can fork. Neither CLI path owns a retained assignment.
- Sprints 0017–0018 inform typed JSON. Sprint 0019 belongs to the archived implementation. The live Go study and the current Zig sources supersede its detailed mechanics.
- Semantic prior art shows how to lock before reading mutable state, save the binding during the callback and keep a pending marker until settlement. Event buffers expire immediately after delivery.
- [Chapter 0002](../../chapters/CHAPTER-0002-headless-zig-harness.md) calls for a store-free library and a lean CLI store. Focus on the two working routes, busy rejection and recovery.
- Extend the CLI around the existing provider union. Keep access explicit, results owned and events borrowed. Prove work by hand with real models on Bob.

## Pyramid Index

- L0 — Give each CLI assignment a durable identity and let the next process determine whether it can safely proceed.
- L1
  - Restore selection and workspace without silent permission changes.
  - Protect one owner and retain per-attempt evidence.
  - Separate outcome, ability to continue and provider release.
  - Demonstrate real multi-process work and interruption on both routes.
- L2 — See [code](#relevant-codebase-areas), [prior art](#semantic-index), [choices](#open-questions) and [demonstration](#success-criteria).

## Semantic Index

Available on Bob. Read entrypoints, follow relevant routes, open leaf citations and use targeted `rg` against the corresponding cache before drafting. See [configuration](../../SEMANTIC-INDEX.md). Use these local paths from the main checkout.

- Rust cache `/home/tyler/src/agent-harness`, entrypoint `/home/tyler/src/agent-harness/docs/rust-index/README.md` → topics → sources/sessions.md → `crates/agent-harness/src/session.rs:499-557`. Read state under lock, distinguish pending and closed.
- Archived cache `/home/tyler/src/agent-harness/inspiration/zig`, entrypoint `/home/tyler/src/agent-harness/inspiration/index/README.md` → sources/session.md → `src/session.zig:1203-1238`. Persist native identity before forwarding events.
- Mission Control cache `/home/tyler/src/agent-harness-token-cache`, entrypoint `/home/tyler/src/agent-harness-token-cache/indexes/43d4d03da98f2afe5e1e2c04f4932e2a6d0503f73a8cdaf4499e6e88ed0773a8/README.md` → routes/memory/README.md → zserde → `repos/1232d4917eea05aba2ff4bc7/f980f6bf3beae7d7c28b80d3677efedea79aa5e7/src/json/deserializer.zig:173-189`. Borrowed input and retained strings need distinct lifetimes. This local index focuses on JSON. Use the checkout's Go guide for lifecycle evidence.

## Chapter Context

CHAPTER-0002, The headless Zig harness. Advance [session ownership](../../chapters/CHAPTER-0002-headless-zig-harness.md#session-api) and the real project acceptance case on Codex exec and Claude Code. Leave queues, workflow, steer, new providers, expanded fork, advanced routing, schema engines and release work for later.

## Recent Sprint Context

[0017](../SPRINT-0017.md) investigated codec lifetime, [0018](../SPRINT-0018.md) delivered the extracted codec, [0019](../SPRINT-0019.md) planned an earlier Codex store. Use current Zig as the baseline.

## Relevant Codebase Areas

Read `zig/src/{main,root,process,codex,claude}.zig`, `zig/README.md`, the root grid and `inspiration/go-behavior.md`. Look at Go session admission, settlement and release for product behavior. Discuss the dispatch boundary, binding and failure evidence from the actual Zig streams.

## Constraints

Follow AGENTS.md. Use Bob's Zig 0.17.1 stdlib first (see `Io/File.zig` tryLock and `Io/Dir.zig` createFileAtomic). Favor typed Codec(T), std.Io and the current inline sink. Retain idle timeout and stdout semantics. No automated proof. Plan only.

## Success Criteria

On both real providers, use a read-only alias-selected turn, change defaults and caller directory, resume by harness ID, explicitly grant write access, verify remembered context and the file. Demonstrate conflict and busy rejection, independent progress, interruption after an effect, blocked replay, durable inspection and repeat close. Preserve truthful usage and distinguish local retirement from native archival.

## Open Questions

- Which identifiers, native resume and fork paths should the CLI accept? What is the smallest coherent retained API?
- How should an explicit access override affect later turns? How can we represent unknown provider defaults honestly?
- Which files are authoritative? What evidence distinguishes pre-dispatch failure, settlement, bad answers, missing checkpoints and interruption?
- Which small live slice should run first, and how will the operator see that a rejected attempt did no work?
