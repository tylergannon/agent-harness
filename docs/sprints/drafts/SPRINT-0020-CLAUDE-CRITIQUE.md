# Cross-Critique — Sprint 0020 Peer Plan

## Strongest ideas

- **Correct ownership boundary.** The CLI owns persistence, and `AgentHarness` stays store-independent, as the chapter requires.
- **Sound ordering.** The pending run is checkpointed before dispatch, `session_bound` is persisted before observers see it, and settlement precedes clearing pending. This matches the prior art.
- **Lock hygiene.** A stable `owner.lock` is never replaced, and checkpoints go through `createFileAtomic`.
- **Honest uncertainty.** Killing the child is not treated as remote cancellation, and Codex cumulative counters are kept apart from turn deltas.

## Issues and fixes

1. **The open questions are the brief's required clarifications.** The CLI spelling, uncertain work and close under uncertainty are left undecided, yet Phase 1 depends on them.
   - *Fix:* decide now. For example, use `--session <id>` for durable resume and keep `--resume` native-only.
   - State that close of an uncertain session records `close_uncertain`, and that a repeat close retries the archive idempotently.

2. **"Acknowledgement" is under-specified and risks becoming replay machinery.**
   - *Fix:* use one explicit flag that marks the pending run `abandoned` and never re-sends the prompt.
   - If no native binding was captured, the next run starts a fresh native conversation and says so.

3. **Access-change semantics are vague.** "Validate and persist authorized access changes" does not say whether a change is sticky or per-run.
   - *Fix:* an explicit `--access` updates the session and is recorded on the run.
   - An omitted flag keeps the saved access and never falls back to the config default of `full`.
   - Reject `workspace` on Claude before spawn.

4. **Codex baseline durability is missing.** Deltas across processes need the last cumulative counters stored in `session.json`.
   - *Fix:* persist the baseline at settlement, and invalidate it after an uncertain run.

5. **Crash windows are not enumerated.** There is no fsync policy for `progress.jsonl` or `result.json`, and torn trailing JSONL lines are not handled.
   - *Fix:* write `result.json` atomically, treat it as the settlement authority, and tolerate a truncated final progress line.
   - A run directory with no pending pointer is an orphan and is ignored.
   - A sink persistence error already kills the child; record that run as uncertain, not failed.

6. **The module count is heavy for a "lean store".** Three new files plus an `inspect` surface is more than needed.
   - *Fix:* fold `session_runner` into `main.zig`, or merge the records into `store.zig`.
   - Define inspect as a plain dump of the checkpoint and run files.

7. **Phasing defers all real-transport risk to Phase 4.**
   - *Fix:* make a vertical slice first: create, bind, settle and resume on both routes. Then add conflicts, interruption and close.
   - Update the READMEs within each phase, as the brief says "during implementation".

8. **The definition of done has gaps.**
   - "Demonstrate recovery" is undefined and could be read as replay.
   - The competing-owner check needs a live concurrent holder, and independent progress should run at the same time as that holder.
   - The access-conflict rejection is not listed.
   - There is no stated method for interrupting after the effect. Use SIGINT once the file is visible on disk.
   - Close should be shown returning the same result twice on each route.

9. **Smaller omissions.**
   - `--fork` and `--close` combined with a durable session are not specified. Reject fork explicitly.
   - Workspace canonicalisation via realpath at creation is not stated, nor is the behaviour when the saved workspace no longer exists.
   - Lock release on crash (kernel-released, so no stale-lock logic is needed) deserves one sentence.

## Verdict

The architecture is sound and feasible. It needs decided CLI semantics, a pinned acknowledgement and access contract, a persisted Codex baseline, and a vertical-slice phasing before implementation starts.
