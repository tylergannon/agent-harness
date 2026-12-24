# Sprint 0021 Intent: Full Zig events and usage for Claude and Codex exec

> **Scope update.** This is the original planning brief. The [paired Go and Zig runs](SPRINT-0021-MERGE-NOTES.md#live-comparison) and [scope audit](SPRINT-0021-MERGE-NOTES.md#scope-audit) narrowed the [final plan](../SPRINT-0021.md#use-cases).

## Seed

> Continue the work, refining the existing harnesses. Use our build of the Zig `agent` binary for calling subagents including ChatGPT agents and Claude agents. Select the next features to add and then run `$df-sprint-plan` to accomplish the plan.
>
> Astra 6.3, Claude Fable 5.2
>
> “whole thing. Just like our upstream implementations do.”

The user chose the complete event and accounting surface after discussing tool arguments, nested agents, streaming and costs. No process management work. Follow the [prior thread](codex://threads/01a295aa-05f5-7940-9c20-c140ad2f896a?hostId=remote-control%3Aenv_e_6afb600023c8832296f8103c5171970a).

## Planning Lanes

Bob’s `/home/tyler/src/agent-harness/zig/zig-out/bin/agent` runs Codex `gpt-6.3-astra` and Claude `claude-fable-5-2`. Both passed preflight. Fresh drafts and cross-critiques for this scope only. Gemini disabled. Automatic approval review rejected sharing checkout material with planning agents. Both models receive the sanitized brief below in a temporary workspace and return Markdown. The orchestrator saves the responses and checks the source references.

> A Zig 0.17.1 headless CLI and blocking library run Claude Code print mode stream-json and Codex exec JSONL. The user wants full upstream Go and Rust event fidelity and accounting. Give clients usable tool inputs, progress and outcomes, nested work, incremental text and reasoning where exposed, step boundaries, retry and permission diagnostics, per-model token breakdowns and reported USD costs. In Claude handle streamed plus completed blocks, delayed tool results, parent_tool_use_id, modelUsage vs aggregate. Codex exec forwards full native items and cumulative usage on resume. Preserve private native frames, public stderr JSONL progress, answer-only stdout, borrowed inline callbacks, owned results and retained run files. No extra providers, steering or process changes.

## Context

- At `b692f54`, I saw a real Fable Bash invocation in Zig run `0e985d4f`. The stored start had only type, ID and “Bash”. A supervisor cannot see the command there. A real Astra run `4dd29ced` stored the command as the tool name. Neither event supplies typed input.
- The Zig CLI already has live stderr JSONL, retained progress, a final answer and usage. Extend those surfaces. Codex exec and Claude supply different evidence.
- **Semantic prior art** — Go and Rust preserve native Codex frames. Their Claude code correlates messages, blocks and calls, separates child progress, and prefers the latest model report. Zig already fixes resumed token overcounting.
- Active CHAPTER-0002 calls for usable inline progress in a store-free library and real CLI work across processes. Keep callbacks borrowed and final results owned.
- Preserve access, fork, resume and ordered settlement. No new transport, steering, cancellation or recovery infrastructure.

## Pyramid Index

- L0 — A caller should see what an agent did, who did it and what it cost where reported.
- L1
  - Follow partial messages through tool execution, nested work and completion.
  - Preserve Codex native information and publish useful typed events.
  - Reconcile step, model, turn and session reports with actual provider evidence.
- L2 — [Code and evidence](#relevant-codebase-areas) · [Proof](#success-criteria) · [Questions](#open-questions)

## Live baseline

On Bob on 2026-12-21 UTC I ran the existing Zig binary (SHA-256 `e2bfa80d7228d3b7e32b660ebfffdb3259c6fe37c8ca91d897739a0e7afb229f`) with `--events`, a private state root and a scratch directory. I asked each model to read `orders.csv`, write regional totals to its own file and reply with the grand total. Both output files contained East 32 and West 23 from East 19, West 23 and East 13. Both answered 55.

- Claude Code 2.1.346, Fable 5.2 full, run `15befdd5`. I matched the same call in the native transcript and Zig log. The transcript had three assistant message IDs. Zig showed one start and one end for the whole invocation. The Write input was absent at call time. A later file-change event identified the path.

```json
{"type":"tool_started","id":"toolu_01RZq7jyDySYwcLu2812Ea7Z","name":"Write"}
```

The corresponding native tool input, with the scratch directory shortened, was

```json
{"file_path":"…/sales/fable.csv","content":"region,orders\nEast,32\nWest,23\n"}
```

- Codex CLI 0.177.3, Astra 6.3 workspace, run `b4f45d5a`. Item 2 used `/usr/bin/bash -c 'cat orders.csv'` as the tool name. Item 3 showed both file-change statuses. The last rollout snapshot had 45,986 input including 30,487 cached. Zig correctly retained 15,499 uncached, 30,487 read and 219 output. Preserve that math.

These are observations of the starting version. The proposed changes still need their own demonstration.

## Semantic Index

Available per [configuration](../../SEMANTIC-INDEX.md). Read the relevant entrypoints and follow the routes before targeted `rg` and direct source reads.

- Bob cache `/home/tyler/src/agent-harness`, entrypoint `/home/tyler/src/agent-harness/docs/rust-index/README.md` → topics → Claude and Codex exec. See `crates/agent-harness/src/claude/project.rs:108–179,195–536`, `claude/mod.rs:263–305`, `codex_exec.rs:537–631`.
- Archived cache `/home/tyler/src/agent-harness/inspiration/zig`, entrypoint `/home/tyler/src/agent-harness/inspiration/index/README.md` → Codex exec → `src/providers/codex_cli.zig:492–511,607–630` for scratch lifetime and inclusive counters.
- Mission Control cache `/home/tyler/src/agent-harness-token-cache`, entrypoint `/home/tyler/src/agent-harness-token-cache/indexes/43d4d03da98f2afe5e1e2c04f4932e2a6d0503f73a8cdaf4499e6e88ed0773a8/README.md` → memory → zserde, `repos/1232d4917eea05aba2ff4bc7/f980f6bf3beae7d7c28b80d3677efedea79aa5e7/src/json/deserializer.zig:173–189`. Borrow during parsing and copy only retained data.

## Chapter Context

[CHAPTER-0002 · The headless Zig harness](../../chapters/CHAPTER-0002-headless-zig-harness.md). Advance live observation and token reporting on the existing routes. The sprint ledger owns status.

## Recent Sprint Context

[0018](../SPRINT-0018.md) extracted the typed codec. [0019](../SPRINT-0019.md) describes the archived implementation. [0020](../SPRINT-0020.md#live-results) verified retained sessions, separate Claude fork bindings and resumed Codex deltas.

## Relevant Codebase Areas

Check Bob’s `/usr/lib/zig/std/json/static.zig` and `hash_map.zig` first. Compare [Go behavior](../../../inspiration/go-behavior.md#what-a-consumer-can-observe), `go/claude/events.go`, `go/internal/codexexec/turn.go` and the Rust sources above to `zig/src/{root,claude,codex,process,main,store}.zig` and `zig/examples/chat.zig`.

## Constraints

Follow AGENTS.md. Keep the existing Zig runner, inline event sink, per-line scratch and typed codec. Design Zig types for upstream behavior. Keep native identities private in the public CLI. Document provider limits accurately.

## Success Criteria

Observe both live routes manually on Bob. Show arguments before results, nested attribution, incremental output where available, file effects and correct usage through a resume. Compare library, CLI, saved evidence and native frames. Preserve structured answers. Update both READMEs during implementation.

## Open Questions

How do we separate a streamed step from a finished turn? How should a consumer reconstruct child work and correlate late results? How do we expose complete native data without leaking private frames on stderr or adding the same usage twice?
