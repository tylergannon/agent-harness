# Sprint 0021: Show what Claude and Codex did and what each turn cost

Chapter: `CHAPTER-0002` - [The headless Zig harness](../chapters/CHAPTER-0002-headless-zig-harness.md)

## Pyramid Index

- **L0** — Give Zig callers the tool details, child activity and model usage visible in Go’s run records.
- **L1**
  - Follow Claude from a tool’s arguments through its result, including a delegated check.
  - Inspect what Codex exec ran and how it exited.
  - Read token counts by model and the dollar costs Claude reports.
  - Keep partial events out of the terminal.
- **L2** — [Observed differences](#use-cases) · [Run evidence](drafts/SPRINT-0021-MERGE-NOTES.md#live-comparison) · [Live proof](#definition-of-done) · [Live results](#live-results)

## Overview

I ran the same two assignments through Go and Zig on Bob. All four runs wrote the right regional totals and answered 55. The difference was what a caller could learn along the way. Go recorded the destination and contents of Claude’s Write before its result. Zig’s start event said only `Write` and a call ID. Go recorded the exit code of Astra’s command. Zig reported whether it succeeded.

The table below defines the new work. Each row comes from the [paired runs](drafts/SPRINT-0021-MERGE-NOTES.md#live-comparison). The user also explicitly ruled out displaying every partial event.

## Use Cases

| What a caller can learn | Observed in Go | Missing in Zig |
| --- | --- | --- |
| What is Claude about to write? | The Read and Write calls had complete arguments before their results. A call ID linked the name, input and result. | Give callers the arguments, including path and content, while the call is underway. |
| Which part of the assignment is running? | Four assistant messages had distinct IDs, model, streaming completion, finish reason and step counts. Text and tool input arrived in parts and had complete values. A reasoning part was empty. | Expose message steps and their parts through the callback and saved events. Zig currently reports a single step for the entire prompt. |
| What did the delegated checker inspect? | Five progress records under the Agent call included the child’s two file reads and their results. The step finished after the Agent result. | Associate child activity directly with the parent call. Today a client has to decode raw Claude messages to find it. |
| What exactly did Codex exec run? | The command item had an ID, command, status, output and numeric exit code. Message items distinguished commentary from the final answer. | Keep the original exec records available to callers and in the log. Zig currently folds the command into a tool name, reduces the exit code to a boolean and drops the message phase. |
| Which models contributed and what did they cost? | Claude’s result had separate Fable and Haiku token counts and USD costs. Codex’s result associated the counts with Astra. | Return and retain usage by model, including input, output, reasoning, cache reads and writes, and costs when reported. Zig currently gives aggregate counts. |

## Architecture

Use the existing [Zig callback and result](../../zig/src/root.zig), private event log and run record. Claude’s [Go events](../../go/claude/events.go) show how a caller can follow one message through its tool results. A tool may finish before or after the message stops streaming. The [Codex exec log](../../go/internal/codexexec/turn.go#L154) carries the native item itself.

The CLI already has `--events`. Keep it at the level of complete actions and outcomes. For example, a watcher can identify the Write to `fable.csv` once the arguments are ready and see whether it succeeded. Keep partial text, JSON fragments and child transcripts out of the terminal. Go has no equivalent flag. This display constraint comes from the [conversation](drafts/SPRINT-0021-MERGE-NOTES.md#interview-refinements-applied).

## Implementation Plan

1. **Claude calls and steps.** Follow Read, Write and Agent through the existing event callback and log. Expose each call’s arguments before its result. Keep the child reads linked to Agent. Show each complete action once on `--events`.
2. **Codex exec details.** Preserve the complete exec records alongside existing Zig progress. Check the command, exit code and message phase by item ID.
3. **Usage by model.** Expose the provider’s model breakdown in the result and `run.json`. Keep step counts separate from the provider’s final figures. Document the demonstrated differences in the Zig guide and feature grid.

## Files Summary

| Files | User-visible change |
| --- | --- |
| [Claude](../../zig/src/claude.zig) · [Codex exec](../../zig/src/codex.zig) · [library](../../zig/src/root.zig) | Calls, steps, child activity, exec details and model usage |
| [CLI](../../zig/src/main.zig) · [run records](../../zig/src/store.zig) | Complete actions in the existing feed, detailed records and model costs available for inspection |
| [Zig guide](../../zig/README.md) · [feature grid](../../README.md#implementations-and-features) | Explain which details each provider exposes |

## Definition of Done

Manually run the built Zig binary and a Zig caller on Bob with real tokens. Repeat the [comparison tasks](drafts/SPRINT-0021-MERGE-NOTES.md#live-comparison) in fresh scratch directories and inspect the events, results and files directly.

1. **Fable 5.2, full access.** Identify the Write path and content before the result. Follow the verifier’s reads back to the Agent call. Check the assistant steps, streamed parts, tool outcomes and step usage against the run. Confirm that the terminal shows complete actions without partial events.
2. **Astra 6.3, workspace access.** Read the command, status, output and numeric exit code from the same item. Distinguish commentary from the final answer where both occur.
3. **Both.** Read East 32 and West 23 in the files and 55 on stdout. Compare the model rows in the returned and saved results with that run’s provider figures. Verify Claude’s reported costs. Token counts, model mix and step count can vary between runs.

Record the actual observations and any limits. Check `just zig-watch` and run `just zig-check` as required by [AGENTS.md](../../AGENTS.md). The live runs establish feature completion.

## Risks & Mitigations

Go reported step counts as well as the final model breakdown. Adding them would count work twice. Use the final figures for the turn. Preserve Zig’s existing [resumed Codex calculation](../../zig/src/codex.zig#L74-L87). An absent price gives no basis for a dollar estimate.

## Dependencies

Bob, Zig 0.17.1, Claude Code and Codex exec with the requested models.

## Open Questions

None for scope. The [audit](drafts/SPRINT-0021-MERGE-NOTES.md#scope-audit) records what was removed.

## Live results

On Bob on 2026-12-21 UTC I ran the [comparison tasks](drafts/SPRINT-0021-MERGE-NOTES.md#live-comparison) through the CLI and a temporary Zig caller that printed the callback and returned usage. All four tasks printed 55 and wrote East 32 and West 23. I checked the CLI logs against the files and compared the model rows with the providers’ own output. A temporary tee captured Claude's stream locally. My first capture invoked itself through the local launcher. I removed the capture directory from the provider's PATH and repeated the run.

Fable 5.2 independently ran the same four tasks through those two interfaces. In the validator session, four Bash calls were hard to distinguish. Fable also flagged that a child's prompt looked like an answer. I exposed the provided tool description on stderr and the native role in child progress. I resumed Fable through the rebuilt Zig CLI to repeat all four tasks in fresh directories. The final CLI SHA-256 was `2493da29b669f7182f0e569e2b454ed1f690d2c9e5175f2dedf8450845201c3b`.

### Final observations

Fable passed all five checks in validation run `dc0299e1`. All four final tasks exited 0, printed 55 and wrote East 32 and West 23. The terminal stayed free of fragments, raw lines and child transcripts. Codex emitted the same two skill icon warnings twice. They remain visible as diagnostics.

- **Claude CLI** · Run `3649f510` had three message IDs. Write and Agent shared the second message. The Write input fragments ended in the West row, and the completed call `toolu_011v7kUdWonPAgBv4eXMH3yZ` contained the path and both rows before success. Write finished before `step_streamed`. Agent finished after it. The step ended after both, with 494 output tokens and reason `tool_use`.
- **Delegation** · Under `toolu_01QLCyeoeFh76YLVdZiFXPT1` I saw the user prompt, two assistant Read calls and both results. The CLI printed “Verify region order totals” once. Fragments and child messages stayed out of stderr. The library run had four steps. Its third step reported 415 visible and 93 thinking tokens against 508 native output tokens. The reasoning deltas were empty. The last text delta and completed text were both 55.
- **Codex exec** · Run `bc756c05` preserved `item_1` running `head -n 5 orders.csv` and `item_2` running awk. Each command progressed from `in_progress` to `completed` with numeric exit 0. The second output contained East 32, West 23 and 55. Items 0 and 4 distinguished commentary from the final answer. The caller saw `cat orders.csv` and exit 0 on item 1.
- **Usage** · Each final row below matched that run’s provider report. Claude returned a single model in these runs. Its model counts included more work than the parent turn. Codex supplied counts only. Its CLI reported 61,672 input tokens including 46,095 cached.

| Run | Model | Uncached input | Visible output | Reasoning | Cache read | Cache write | USD |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| CLI | claude-fable-5-2 | 10 | 940 | 0 | 100044 | 34319 | 0.5170868 |
| Caller | claude-fable-5-2 | 12 | 1063 | 93 | 130497 | 34523 | 0.5348754 |
| CLI | gpt-6.3-astra | 15577 | 173 | 0 | 46095 | 0 | — |
| Caller | gpt-6.3-astra | 4705 | 114 | 0 | 41371 | 0 | — |

### Implementation notes

The callback borrows each provider line. Claude supplies complete blocks, so the harness retains only step identity, pending call IDs, stop reason and counters between lines. The result owns the answer and model rows. The existing run writer saves them before the result is freed. The [Zig guide](../../zig/README.md#following-a-turn) describes the two views.

I checked Zig 0.17.1's `std/json/static.zig` and `std/json/hashmap.zig`, the Mission Control memory route to zserde `f980f6bf` (`src/json/deserializer.zig` lines 181–212) and the [archived Codex example](../../inspiration/index/sources/codex.md). I compared [Go Claude](../../go/claude/events.go) and [Rust Claude](../rust-index/sources/claude.md) for step timing and model reporting. The incremental watcher and `just zig-check` passed all six tests in Debug and the latter also passed ReleaseSafe.
