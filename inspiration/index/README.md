# Archived Zig implementation

For the original Go implementation, see the [Go behavior map](../go-behavior.md). It separates live observations and source findings from proposed Zig capabilities and explains which Go behaviors to leave behind.

This index covers the 41 tracked files in [inspiration/zig](../zig/) from [4450374](https://github.com/tylergannon/agent-harness/tree/44503741c4cf533b7b6f68ffc83bc2e6e91e592b/zig). Use it to recover a specific example, protocol detail or test. The prototype ran Codex CLI. Its configuration could explain additional providers.

## Start with a working example

- **Send a prompt and continue the conversation.** Follow the [command line](sources/cli.md) into [saved sessions](sources/session.md). For an in-process caller with no on-disk harness session, start with the [two-turn example](sources/harness.md).
- **Draft, critique and revise.** Follow the [review demo](sources/demo.md) from an author to a typed critic and back to the same author. The [workflow notes](sources/workflow.md) cover context, turn results and when to close a scope.
- **Inspect the actual provider exchange.** Open [Codex exec](sources/codex.md) for arguments, stdin, JSONL and the final answer.

For other tasks choose a row in the [topic map](topics.md). Each page in `sources/` cites files relative to `inspiration/zig/`. For example, from the repository root, read the draft and review loop with `sed -n '33,78p' inspiration/zig/examples/workflow_demo.zig`.

## How to read the snapshot

The [design notes](sources/design.md) include proposals for Rex, parallel branches and other providers. Use the cited implementation and tests to establish what actually ran. The [replay notes](sources/replay.md) explain why a tape can select a different turn after a skipped call.

The archived files retain their original paths in examples and links. For references that leave the old Zig directory, use the [project chapter](../../docs/chapters/CHAPTER-0002-headless-zig-harness.md), [feature grid](../../README.md#implementations-and-features) or [token cache instructions](../../.agents/skills/token-cache/SKILL.md).

## Coverage

The source tree ID, file counts and last build are in `.semantic-index/state.json`. The task queries in `.semantic-index/evals.jsonl` exercise every page. The initial build verified 341 line references and all 18 routes from this page through the topic map to their expected evidence. Results under `.semantic-index/benchmarks/` report a mean estimate of 10.39 files per query, above the target of five. A reader following the task map can reach any leaf in three reads including this page. The helper counts term matches across all reachable pages and skips Zig extensions in its citation count. The separate verification totals cover the actual file and line ranges. Build products and downloaded packages are outside the snapshot.
