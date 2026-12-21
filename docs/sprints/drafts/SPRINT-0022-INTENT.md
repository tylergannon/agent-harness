# Sprint 0022 intent — Choose Claude or Codex from the same home configuration

## Seed

“take over from [Plan next Zig harness features · bob](codex://threads/01a29605-b70a-7383-89a0-d803baa9125d?hostId=remote-control%3Aenv_e_6afb600023c8832296f8103c5171970a) let's plan the next sprint … use Astra 6.3 / Fable 5.2”

The handoff recommended configuration and model selection next. A caller who asks for Fable or the Claude planner role should get Claude. Make those everyday commands work and show why a selection won. Keep the prior discussion's emphasis on observable upstream behavior.

## Planning lanes

Codex `gpt-6.3-astra` and Claude `claude-fable-5-2` independently draft and cross-review through the built Zig `agent`. Gemini disabled. These are the planning models. Do not change the user's defaults to match.

**Run adjustment.** The two models answered a generic design question and read each other's generic responses. Repository inspection, the reference work below and the final scope decisions stayed with the orchestrator. See the [merge notes](SPRINT-0022-MERGE-NOTES.md#planning-lanes).

## Pyramid Index

- **L0** — Use the existing home file to route real Zig tasks and preview the same choices offline.
- **L1**
  - Reproduce the missing role and provider inference on Bob.
  - Resolve caller defaults, versions, effort and access without changing saved identity.
  - Create the shared file privately once and explain a fresh selection without dispatch.
  - Compare both real routes with the preview and inspect the resulting work.
- **L2** — [Observations](#observations-on-bob) · [Code](#relevant-codebase-areas) · [Constraints](#constraints) · [Proof](#success-criteria)

## Context

- At `5b8d2f7` Zig defaults to Codex before interpreting an unversioned family. It ignores much of the shared home file. Both current transports already run and retain real work.
- [0019](../SPRINT-0019.md) described configuration in the former design. [0020](../SPRINT-0020.md) established identity and per-turn access. [0021](../SPRINT-0021.md) made provider actions and usage observable. Judge current capability from the active source and binary.
- **Semantic prior art.** Go and Rust resolve explicit model, role, explicit provider default, caller, global default in that order. Rust separates access from model. The archived prototype demonstrates typed maps. The Zig cache example distinguishes borrowed names from allocated names.
- [CHAPTER-0002](../../chapters/CHAPTER-0002-headless-zig-harness.md#configuration-and-cli) calls for private creation, resolution and no dispatch on refusal. The working CLI, catalog and session decision constrain this slice.

## Observations on Bob

On 2026-12-21 UTC I used the rebuilt dev Zig binary and built Go from this checkout in a private scratch directory. These are manual observations of configuration behavior. They establish the gap, not proof of a future implementation.

| Invocation | What I saw |
| --- | --- |
| Zig `--model fable` and `--role df-sprint-plan/claude`, each with a README task | `ModelProviderMismatch` and `UnknownOption` respectively |
| Go `--explain` with either choice or the native Claude ID | Claude, `claude-fable-5-2`. Installed Rust also explained the role with built-in full access. |
| Go `--explain --model astra-6.3` or `--model gpt-6.3-astra` | Codex exec, `gpt-6.3-astra`. Rust reported workspace access with the explicit flag. |
| Go with Bob's file, `--provider claude`, caller codex, caller shell in separate explanations | Sonnet 5.5 from providers, Opus 5.5 from callers, Sol 6.2 from default |
| Go and Rust with an empty temporary home | Both rejected a missing default and a missing explicit provider default. Both explained `--model fable` successfully and the home stayed empty. |
| Go setup in a separate temporary home | Creation produced a 0700 directory and 0600 starter, including both planner roles and settings for other providers. A later create preserved my edits. |
| Edited scratch file with Fable pinned to 5.1 and role effort high | Both `fable` and `claude-fable` used the pin. `fable-5.2` bypassed it. Explicit Astra overrode the role model and retained high effort. |
| Go refusals | Missing role even with explicit model, Codex with Fable shorthand, ambiguous unqualified name, Claude minimal effort. An explicit provider with a native ID behaves differently from a shorthand in Go. |
| Caller detection | In Go, setting both native markers produced `conflicting-markers` and used the global default. An explicit `AGENT_CALLER=shell` won over both. A lone Claude marker selected the Claude caller's Sol default. |
| Role access in Rust | An access-only reader role selected the global Astra model and read-only access. Explicit read-only and empty effort overrode a full, high-effort Fable role. Rust preserved an empty tool allow list in its preview. |
| Compatibility | Go and installed Rust both rejected `aliases.solar` pointing to a native Astra ID. [0020's live result](../SPRINT-0020.md#cross-process-work) actually used `solar` in Zig. Decide this change explicitly. |

## Semantic Index

Available on Bob. The orchestrator read the entrypoints, followed the task routes, opened relevant citations and used targeted `rg` before drafting.

- `/home/tyler/src/agent-harness/docs/rust-index/README.md` over `/home/tyler/src/agent-harness`. Follow topics → configuration → `crates/agent-harness/src/selection.rs:112–225`, config and catalog. Compare current [Go selection](../../../go/cmd/agent/selection.go#L26-L119).
- `/home/tyler/src/agent-harness/inspiration/index/README.md` over `/home/tyler/src/agent-harness/inspiration/zig`. Follow topics → config and catalog → `src/config.zig:1034–1063` and `src/catalog.zig:249–283`. Historical examples only.
- Mission Control cache `/home/tyler/src/agent-harness-token-cache`, entrypoint `/home/tyler/src/agent-harness-token-cache/indexes/43d4d03da98f2afe5e1e2c04f4932e2a6d0503f73a8cdaf4499e6e88ed0773a8/README.md` per main checkout pointer. Follow routes/unions → Complex JSON handling → `resources/03f856f1fb610a22dddeb352/8088391ee0a407e0b64aeaa602e5d8e8fb4ae4a4ecfcb98b232f68bd702585d3/content.md:164–203`. Dynamic keys need clear lifetimes. Check the actual pinned codec before proposing new machinery.

## Chapter Context

CHAPTER-0002, The headless Zig harness, remains active. Advance its configuration and preflight criteria for Claude Code and Codex exec only. The sprint ledger owns status.

## Recent Sprint Context

Keep 0020's [accepted resume contract](../../zig-resume.md) and 0021's real output evidence. Keep partial events off the terminal. No revival of the archived architecture or expansion into other transports.

## Relevant Codebase Areas

- [CLI](../../../zig/src/main.zig) `Config`, `Options.resolve`, argument handling and dispatch. [Store](../../../zig/src/store.zig) holds resolved identity. [Build](../../../zig/build.zig) embeds [models.json](../../../catalog/models.json) in the CLI. [Library](../../../zig/src/root.zig) exposes the pinned codec.
- Pinned Zig 0.17.1 on Bob. Inspect `/usr/lib/zig/std/Io/Dir.zig`, `Io/File/Atomic.zig` (link refuses replacement), and environment handling first. The pinned json.zig exports Map(V) and decodeWithWorkspace.
- [Zig guide](../../../zig/README.md), [feature grid](../../../README.md#implementations-and-features), [Go behavior](../../../inspiration/go-behavior.md) and [project rules](../../../AGENTS.md).

## Constraints

Use Zig idioms, existing typed Codec(T), invocation lifetimes and std.Io. Preserve the shared home format and independent state root. No silent loss of requested restrictions. No new provider, steering, native argument forwarding, schema validator, legacy mode, event redesign or release work. Keep this a plan. Do not implement or modify the user's configuration.

## Success Criteria

A human directly observes creation, explanation and actual tasks using real Fable 5.2 and Astra 6.3 through the built Zig CLI. Compare native evidence, saved selections, actions and files. Demonstrate refusal before work, and continuity across changed defaults. No automated proof or substitution of tests for observation.

One concrete demonstration uses a scratch Git project with three orders, East 19, West 23 and East 13. Preview the starter Claude planner role, then ask it to write regional totals. Preview the Codex planner role with an explicit `astra-6.3` override and workspace access, then have it check the report against the input and write a reconciliation. Read both files. East should total 32, West 23 and the reconciled total 55. Change the scratch defaults and resume one session read-only to explain the result. Compare the preserved model with the changed access in the fresh run record. Keep provider homes fixed while isolating the test config.

## Open Questions

- How should missing defaults and existing free-form aliases behave given today's Zig behavior and the shared file?
- How should a newly supplied role interact with saved identity and fresh access?
- What is the smallest useful, honest offline explanation for these two routes? Which decisions are observable in upstream behavior and which need the user's judgment?
