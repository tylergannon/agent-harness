# Sprint 0021 Merge Notes

## Planning Lanes

I ran both requested models through Bob’s Zig binary. The explicit versions replace the skill defaults. Gemini was disabled.

| Model | Independent draft | Cross-critique |
| --- | --- | --- |
| Astra 6.3 · `gpt-6.3-astra` | [Draft](SPRINT-0021-CODEX-DRAFT.md) · `17c91ec4` | [Review of Fable](SPRINT-0021-CODEX-CRITIQUE.md) · `6dbe8e8d` |
| Fable 5.2 · `claude-fable-5-2` | [Draft](SPRINT-0021-CLAUDE-DRAFT.md) · `70439631` | [Review of Astra](SPRINT-0021-CLAUDE-CRITIQUE.md) · `0925181f` |

Automatic approval review blocked sharing internal checkout material with the planning models. Both received the same [sanitized scenario](SPRINT-0021-INTENT.md#planning-lanes) in a temporary workspace and then the full text of the other model’s draft. I saved the Markdown and checked the implementation details locally. Their proposed file names are illustrative. The drafts capture the earlier proposals. The scope audit below supersedes them.

## Claude Draft Strengths

Keep the call ID alive across delayed results. Preserve a completed block alongside the incremental view. Show reported model costs and keep missing costs unknown. Carry the same information through the live and saved views.

## Codex Draft Strengths

Distinguish fragments to append from complete snapshots to replace. Preserve native Codex items in full and project useful fields. Use the existing verified session baseline to report the incremental cost in tokens of a resumed turn.

## Consensus Themes

Both drafts use synchronous provider-specific decoding, a typed Zig union, borrowed callbacks and an owned result. Both reviews ask for concrete upstream comparisons, live evidence before freezing the contract, clear handling of unknown items and a way to avoid duplicate text and usage.

## Valid Critiques Accepted

- Trace each call from its arguments to the matching result. Check when streaming finishes relative to the tool.
- Compare complete Codex items and model reports against real Go runs. Keep streamed detail separate from what a person sees.

## Critiques Rejected

The proposed extra event types, accounting fallbacks and failure scenarios lack the evidence required by the revised brief. See the scope audit below.

## Interview Refinements Applied

- “whole thing. Just like our upstream implementations do.” Cover the observed progress and usage differences for both current providers.
- “nobody wants to see every single partial event” applies to what a person sees. Go saves partial events in the run directory and has no `--events` flag. Zig already offers the flag. Keep partial events out of its terminal output.
- The subsequent request limits additions to externally observable features demonstrated in Go or explicitly requested in the conversation. Rust examples and source inspection can inform implementation. They cannot establish scope on their own.

## Live comparison

On 2026-12-21 UTC on Bob I built Go from `b692f5450274981a1b3fe5064b94053b7fe1aec4` with `go build -o <scratch>/agent ./cmd/agent` in `go/`. SHA-256 was `86e38975a262c0fb4b035f568cd41e1df460305e2335fe4d31897f9a7a11b3eb`. I used the same [Zig binary](SPRINT-0021-INTENT.md#live-baseline) as before. I used separate scratch directories, the same prompt per provider, Go run mode and Zig `--events` with Claude full and Codex workspace access. I inspected terminal output, each private `events.jsonl`, each `run.json` and all four output files. The sample input was East 19, West 23 and East 13. Each answer was 55. Each file contained East 32 and West 23. Zig’s Fable run also wrote a Total row.

### Claude Code 2.1.346 · claude-fable-5-2

> Use Read on orders.csv and Write on fable.csv to sum order counts by region. Use only these scratch files. Use the Agent tool once with the same model to independently check the totals from those two files. Return just the grand total after verification.

- Go `7033830f`. Four `session.step.started` messages covered Read, Write, Agent and the answer. The Write call `toolu_019CZ2yUavaLu9mrZmWa8gXS` had input deltas, complete JSON and a parsed `session.tool.called` with the path and contents before `session.tool.success`. Read and Write succeeded before their steps finished streaming. Agent streamed first. Five `session.tool.progress` entries attached the checker's request, two reads and two results to `toolu_01H7vbRFDrzXEgm1mAfxQmQq`. Its step ended after tool success. The last text delta and completed text were both 55. The reasoning delta was empty.
- Zig `fcf1e1c5`. A single step enclosed all three tools and the answer. Write started with only a name and ID. The path appeared on success. The checker’s reads were available as `raw_native` records. The run showed a single set of token counts without a model breakdown or prices.

### Codex exec 0.177.3 · gpt-6.3-astra

> Read only orders.csv in this scratch directory and write a new file astra.csv with the summed order counts per region. Use a shell command to read and apply_patch for the write if available. No delegation. Reply with just your grand total.

- Go `4eeb9124`. Item 1 was `command_execution`. The start and completion carried `/usr/bin/bash -lc 'head -n 6 orders.csv'`, status and output. Completion had `exit_code` 0. Message phases were `commentary` and `final_answer`. The file change had both statuses.
- Zig `cf1d3d11`. The first command appeared as `tool_started.name`. Its result contained the ID, `ok: true` and output. Both message phases became plain text. File change statuses were already present.

### Go result usage

| Model | Input | Output | Reasoning | Cache read | Cache write | USD |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| claude-fable-5-2 | 12 | 950 | 22 | 129595 | 63232 | 0.911373 |
| claude-haiku-5-5 | 1271 | 20 | 168 | 0 | 0 | 0.0002211 |
| gpt-6.3-astra | 15186 | 112 | 0 | 30080 | 0 | unavailable |

Fable’s price is rounded. The report does not identify which activity incurred the Haiku charge. Codex’s native turn record carried counts only. Go used zero in the cost field. That gives no evidence of a free run.

## Scope audit

| Earlier proposal | Decision and basis |
| --- | --- |
| Tool inputs, assistant steps, child attribution, complete exec records and model usage | Keep. The paired runs show the missing information directly. |
| CLI progress | Limit to keeping the existing feed useful when adding detail. No new display mode, formatting system or event viewer. |
| Retry, permission, failure and observation-gap events, elapsed timers, unmatched parents and late children after a completed tool | Remove. The runs showed child activity after streaming ended, before the tool finished. No retry, denial or late child after tool completion occurred. |
| Complete archive of every Claude frame, snapshot correction protocol, new typed search, collaboration and MCP events | Remove. Go demonstrated projected Claude events and complete native Codex exec items. |
| New turn event, migration project, parse-once requirement, buffer and lifetime redesign | Remove as deliverables. Existing Zig callers need the missing details. The implementation can use the existing interfaces. |
| Step subtotal when a final report is missing, separate aggregate reconciliation, fallback pricing and usage on failure | Remove. The observed reports had model rows. No separate reconciliation feature was requested. |
| Resume accounting, file effects, failure recovery, structured answers and process control | No new work. Existing behavior stays in place. |

## Final Decisions

Only the [five observed differences](../SPRINT-0021.md#use-cases) and the user’s display instruction define sprint scope. The independent drafts and critiques are historical inputs.
