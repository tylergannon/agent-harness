# Sprint 0010 merge notes

## Owner revision after cross-review

Use the selected harness’s configured tools by default, including search. A named role can optionally specify an allowlist or denylist of native tool names. The [current sprint](../SPRINT-0010.md) replaces the search setting and its live-search milestone with this profile behavior. The drafts and decisions below record the earlier proposal.

## Planning lanes

All model calls, including authentication preflights, used the installed `agent` CLI v0.5.0 from the designated project worktree. The implementation target is the Rust checkout. Claude Fable 5.2 and GPT-6.2 Sol came from the skill model resolver. Gemini participated by explicit request. The user’s gateway lacks a default AGY model, so the planning run used the design circle’s Gemini 4 Neon XHigh explicitly. Each author drafted independently, then reviewed the other two drafts. Logs were kept in temporary state; the Markdown contributions are retained here.

| Contributor | Draft | Cross-critique |
|---|---|---|
| Claude | [Draft](SPRINT-0010-CLAUDE-DRAFT.md) · `run_6ace32c4229e7f97ff61e3d7d4098161` | [Critique](SPRINT-0010-CLAUDE-CRITIQUE.md) · `run_3ef7ecba9d8f303bfa353da5dd75482d` |
| Codex | [Draft](SPRINT-0010-CODEX-DRAFT.md) · `run_0a6d5a14bde536cf2b555e23ca82c0fa` | [Critique](SPRINT-0010-CODEX-CRITIQUE.md) · `run_7d0f6573d8cf821bfa9a8285f08ae928` |
| Gemini | [Draft](SPRINT-0010-GEMINI-DRAFT.md) · `run_770406a833127688683e2e41f1ab7b0b` | [Critique](SPRINT-0010-GEMINI-CRITIQUE.md) · `run_48790d2bc7dbd594bfd517ffb94db4ff` |

## What went into the plan

- **Claude** identified the gap between today’s read-only file tools and a useful Git review. Keep its five-route local-review target and its recommendation for one shared policy decision.
- **Codex** put a full user workflow through the built CLI first, including the store’s confirmed/pending boundary, current Git data and actual search evidence. Keep its distinction between unsupported capabilities and service outages.
- **Gemini** identified concrete changes to the hand-written config decoder, explicit-false parsing, fork/recovery paths, native argv and per-route capability reporting. Reuse these alongside its typed policy pair and disposable ordinary/non-Git/linked-worktree fixtures.
- All three critiques recommended current Git facts without widening local review to an unrestricted shell, and a positive read-only live-search result. The common plan refreshes bounded snapshots on every Claude/AGY review turn, with a fixed Git reader for Pi. Codex retains native command inspection.

## Decisions and declined alternatives

The recommended completion floor is all five local review routes, workspace edit/build/test on both Codex routes, and at least one read-only route that actually searches the live web. One observed URL without a tool event would not establish this. Search from full access alone would not exercise the approved reviewer use case.

Do not carry every old checkpoint into the new policy model or infer full from missing data. Preserve close/recovery and reject an unrecognized authority for execution. Preserve existing native fork availability. Keep route enforcement in the adapter and common admission in the library. Keep managed restrictions in force. A declined Git stage/commit is a limit to disclose where observed; a universal ban on staging, network or installation was not part of the reviewed design.

## Interview and approval

The product owner already settled config-first defaults, the raw-string escape hatch, and the absence of existing callers. The planning interview requested preferences on the number of local Git and read-only live-search routes that should gate completion. The subsequent owner revision above supersedes the recommendation about search. Execution and release require separate direction.
