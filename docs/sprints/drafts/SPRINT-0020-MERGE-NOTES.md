# Sprint 0020 Merge Notes

## Planning Lanes

The user selected Claude Fable 5.2 and Codex Astra 6.3. Both passed live preflight. Gemini was disabled. I checked the source, pinned standard library and semantic references locally. Automatic approval review declined unrestricted Claude access to local materials. Both models therefore worked from the same scoped summary of the [intent](SPRINT-0020-INTENT.md) in an isolated directory, then each reviewed only its peer's draft. I checked their recommendations against the checkout.

## Claude Draft Strengths

[Claude's draft](SPRINT-0020-CLAUDE-DRAFT.md) keeps a small typed run record, and puts the last Codex usage snapshot next to the binding. Its examples make the stable owner file and the short lifetime of event slices concrete.

## Codex Draft Strengths

[Codex's draft](SPRINT-0020-CODEX-DRAFT.md) preserves progress as it happens. It identifies the crash window after the final result reaches disk but before the session points at that result. It also distinguishes a provider-selected model from an actual pin.

## Consensus Themes

Both drafts preserve the blocking, store-free library and place ownership in the CLI. Both save intent before dispatch, persist binding before advertising it and settle a run before permitting another prompt. Both want manual proof against both providers. The critiques separately identify unclear access and recovery policies.

## Valid Critiques Accepted

- [Claude on Codex](SPRINT-0020-CLAUDE-CRITIQUE.md) moves live create and resume to the first implementation phase. It distinguishes the critical checkpoint from an incomplete progress log and asks for a real competing process and concurrent independent work.
- [Codex on Claude](SPRINT-0020-CODEX-CRITIQUE.md) distinguishes an interrupted assignment from a finished run with a stale pending pointer. It calls out archive interruption, native IDs, baseline reliability and proof of zero dispatch.

## Critiques Rejected

- Never silently substitute a fresh provider conversation for a missing binding. That would lose the assignment's context under its old ID.
- The store cannot assume that replaying an interrupted native archive is idempotent. Retain the ambiguity and report it. A locally completed close can always be repeated safely.
- A single aggregate progress counter loses the evidence needed to investigate an interrupted edit. A separate file for every prompt and answer also adds unnecessary settlement steps.

## Interview Refinements Applied

| Decision | Effect on the plan |
| --- | --- |
| One ID and one spelling | Accept only the harness ID through `--resume`. Drop both drafts' proposals for a parallel native path. Keep provider bindings internal. |
| Fresh access on every invocation | Neither draft's saved access policy survives. Apply explicit access, role when available, current config, then full. Pass native controls explicitly on fresh, resumed and forked turns. |
| No extra work to resume interrupted assignments | Only the ordinary settled path permits continuation. A remaining pending marker blocks dispatch. No acknowledgement, cancellation classifier, reconciliation routine or retry. |
| Inspection needs a real use case | Printed paths, a typed run record and live JSONL support direct manual verification. Omit `--inspect`. |

The [decision record](../../zig-resume.md) documents the Codex rollouts behind the access rule. The [chapter](../../chapters/CHAPTER-0002-headless-zig-harness.md#configuration-and-cli) and [Zig README](../../../zig/README.md#cli) distinguish planned CLI identity from today's behavior.

## Final Decisions

Use the CLI store to wrap a complete live turn first. Fold the run metadata and outcome into one record and append events separately. Keep the session checkpoint authoritative for admission. Even if a result file was written just before a crash, leave a still-pending session blocked. The extra recovery path proposed by Astra would violate the interruption decision. Keep existing Claude branching by routing the parent harness ID to a new child harness ID. No new provider capability is required.

[The merged sprint](../SPRINT-0020.md) is the implementation brief. The original drafts and critiques record proposals, including alternatives the interview ruled out.
