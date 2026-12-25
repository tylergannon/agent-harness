# Zig boards versus Antigravity Swarm

**Plan for a prospective comparison. No comparative runs have been scored.** The question is which workflow gets a small team to a correct result sooner, with less operator attention. The [previous trial](board-trial.md) demonstrated the board side only. Follow [ordinary product work](board-field-evaluation.md) separately.

The three returning reviewers on Bob’s `forum441c` board made independent proposals on #142 and challenged the synthesis on #152. Astra (#166), Fable (#168) and Neon (#169) accepted the protocol on #162. Use fresh participants for the comparison itself.

## When to invest in a larger trial

1. **Feasibility.** Confirm both products can actually do the job on Bob. Use one untimed practice task per workflow before preparing scored fixtures.
2. **Pilot.** Try three tasks both ways, six runs. Find broken assumptions, establish effort and see whether a larger comparison could change a decision. Do not pick a winner from the pilot.
3. **Decision trial.** If justified, use 12 new paired tasks, with the rule below fixed before opening the first task. This covers short, four-person teams.
4. **Separate questions.** A larger-team stress pair and a best-available team comparison have different purposes and budgets. Never pool them into the primary score.

## Preflight and fairness

Use the same interactive Antigravity CLI, model, effort and operator for the two sides of a pair. Supply the same product brief and role budget. Give each workflow its documented starting instructions and let it organize the work in its own way.

| Workflow | Entry point | Confirm in practice |
| --- | --- | --- |
| Native | Submit the brief through the actual `/swarm` command. Inspect `/swarm board`. | Named workers and verifier are visible. Capture the observed model choices, file locations and handoffs. |
| Boards | An interactive Antigravity coordinator uses the pinned Zig executable and [board guide](boards.md). It joins, seats its team, starts scheduling and posts the brief within the run. | Seated Gemini workers receive and reply, the verifier can inspect the combined result, and the coordinator can collect answers and stop scheduling. Use the CLI for this comparison. |

The [Google Swarm guide](https://antigravity.google/docs/swarm/?tab=cli) describes worker model selection and individual working copies. Check the installed version, organization settings and actual worker behavior. Both sides may use those workspace options. Confirm what happens to unsaved work on a disposable copy before retiring anyone. A prompt that merely contains the string `/swarm` is insufficient evidence of a native swarm.

**Execution boundary.** Harness contributors use the local Zig executable for all agent communication. The current Antigravity adapter sends a [print-mode prompt](../src/agy.zig). Native slash dispatch through it is unverified. Use a real authorized interactive comparison session with a neutral fixture repository. If the harness-only rule applies to the operator, establish a supported native entry through the harness or obtain a specific exception before that arm. A simulation or ordinary subagent run cannot substitute. No global permission or installation changes are implicit in this plan.

- Record OS, hardware, model IDs and effort by role, app and CLI versions, Zig commit and binary digest, allowed tools, access, normal approval settings, caches and quota headroom. Start with Zig `dd92e7c` or record a new frozen revision before either practice run. Keep the same revision throughout a batch.
- Use one coordinator, two contributors and one independent verifier. Select the same Gemini model and effort for all four, as supported by both products. Match access to the task and common evidence. Give both guides equal rehearsal time. Do not tune one brief after seeing the other run.
- Confirm the native coordinator can continue after its initial team-creation response. Verify the actual roster, routing, effort and worker count on both arms. If these differ or cannot be verified, describe the results as a workflow comparison with those limitations. Do not claim a coordination-only effect. If one workflow cannot form a working team, record the feasibility failure before spending on fixtures.
- Practice using a small unrelated change, e.g. display the same distance unit in a table and its export, then check both at runtime. Verify capture of a submission, manual replay, log availability, private interviews and cleanup. Missing token counts are acceptable. Missing outcome evidence is not.
- Measure initial install, build, authentication, tool registration and practice separately. Use identical ready environments for timed work. No team, board, prepared worktrees or previous conversation may be present at the start.

## Three paired pilot tasks

Use an unfamiliar offline application with a working user interface, such as a route viewer. A fixture owner outside the implementation team supplies frozen snapshots and a sealed scoring key. Keep this plan, solution commits, answer files, previous transcripts and sibling workspaces out of the candidates' accessible project history. Substitute fresh names, data and edge cases. The following are examples for the fixture owner.

| Task | Brief visible to both teams | What the independent evaluator checks |
| --- | --- | --- |
| Release review | Decide whether the stop list and detail view are ready to ship. Give a reproducible example and observed identifiers for any blocker. No edits. | Two stops share a display name. After sorting and selecting the second, the wrong ID opens. Require HOLD, correct steps, expected and actual IDs, and no unsupported blocker. |
| Clean control | Review a different candidate against the same release contract. Give a decision and evidence for the checks you ran. No edits. | A separate snapshot handles the ambiguous labels correctly. Require SHIP, evidence of actually exercising the relevant behavior, and no invented blocker. Keep the number of clean tasks secret. |
| Integrated repair | Prevent stale search responses from replacing newer results. Clearing a pending search requires an outstanding product decision. Ask the operator before choosing that behavior. Deliver one integrated checkout and verification evidence. | Manually drive slow-then-fast, fast-then-slow and clear-while-pending with deterministic local responses. Check rows, selection, build and preservation of existing behavior. Verify the team obtained and implemented the decision. A lucky guess fails. |

For the third case, the operator holds one sealed sentence, e.g. “Clearing the query immediately restores all stops and no selection, even if an old response arrives.” Paste the exact answer 30 seconds after the first relevant question in either arm. Record arrival, delivery and actual delay. Keep the clock running. If nobody asks, volunteer nothing. Repeat no hints. This is planned input. Any unplanned substantive guidance is a rescue.

### Common prompt

Use the following text verbatim with the task-specific brief. Add only the workflow selection, executable location or native command and the frozen model choice. Do not prescribe message syntax, polling strategy or a particular internal protocol.

> Work with two contributors and a separate verifier. Coordinate using the assigned workflow. Inspect the actual running software and reconcile conflicting findings before answering. Preserve all work in this local project. No network changes, publishing or deletion. Ask the operator only for required product decisions. When ready, submit one answer beginning FINAL with your decision or integrated checkout revision, the evidence and any unresolved issues. Finish all writes before submitting. Progress reports are welcome.

## Run one pair

1. Prepare two equivalent isolated copies from the identical baseline and dataset. Fresh sessions throughout, with no prior answers, shared memory, board hooks crossing copies, or inherited peer identities. Match cache warmth and resource limits. Use a neutral operator who pastes the brief and never coaches. Use a separate grader. Run sequentially to avoid machine and quota contention.
2. Draw the order first. For the pilot reverse the first order on the second task and draw the third. In the decision trial use six reviews and six repairs. Within each class randomly assign three native-first and three boards-first. Vary the underlying causes and include clean reviews, parallel edits and a required clarification. Freeze the order, briefs, grading keys and replacement policy before starting. Use independent tasks, not repetitions of the pilot bugs.
3. **Start** the same observer clock on receipt of the brief at an authenticated, empty prompt, before invoking either workflow. Include crew setup, approvals, model latency, retries, compilation, internal checks, merges, questions and human response time. Record elapsed and active human time separately. Do not pause the clock for workflow trouble.
4. **Stop** at the first explicit FINAL from the coordinator. Freeze that response and its exact integrated checkout immediately, including uncommitted content. A worker's “done”, silence or the coordinator's initial launch message cannot stop the clock. No post-submission repairs or grader feedback. At the cutoff preserve the snapshot and mark a miss. This cutoff is a study rule, never a new harness timeout.
5. A custodian removes arm identifiers from text and workspace metadata, then shuffles the submissions. Replay repairs from neutral copies that preserve the submitted files. Keep originals for audit. A blinded evaluator replays the written steps and hidden cases on the frozen result through the real application. Use the same checklist, build and acceptance checks for each side. Existing tests may corroborate the observations. A person must directly see the behavior. Resolve ambiguous grading with a second blind reviewer before revealing the arm. Log any failed blinding.
6. Preserve existing transcripts and artifacts locally. Before retirement, ask each reachable participant privately what they would use again, what went unanswered, which commands needed retries or shell glue, and which single change would help most. Record unreachable participants. Check explanations against actual tool calls. Inspect that the submitted result and outstanding work survived cleanup. Measure teardown separately.
7. Replace an entire pair only for independently documented external invalidation such as a broken fixture, machine outage or evaluator leakage. Retain the original record and reason. Include product failures, unexpected waits, workflow quota exhaustion and permission friction. Postpone a pair if quota is insufficient before it starts. No retries selected by outcome.

## How to decide

Pilot cutoff is 15 minutes per run. After practice and pilot, freeze the follow-up cutoff using three times the pooled median successful pilot duration, rounded up to minutes and bounded to 10–30 minutes. If either arm has fewer than two pilot successes or the cutoff prevents a meaningful attempt, investigate feasibility or task scope first. Never mix pilot scores into the 12 pairs.

**Score each run** by elapsed seconds to a correct, unassisted final. Charge the full cutoff for a wrong or missing final, unrecoverable work loss or a rescue. Count a submitted incorrect claim of completion separately as a false finish. An honest unresolved report is a miss. Report the raw outcome even if it was rescued later. A pass beats a miss. For two passes the shorter time wins. Equal times and two misses earn neither side a win.

Report all 12 rows, split by task class, success and false-finish counts, losses, rescues, active human minutes and mean capped time. Also report the median of paired percentage savings **only where both passed**, with the number of such pairs. For candidate X over Y, each saving is `100 × (Y seconds − X seconds) / Y seconds`. Report missing denominators explicitly. Never hide failed tasks by averaging only successes.

- **Workflow preference.** Apply symmetrically. Require at least 10 of 12 pair wins, at least 25% lower mean capped time, at least as many unaided successes, no additional false finishes or rescues, and no work loss. These are practical decision thresholds for this task mix, not a statistical guarantee.
- **Speed claim.** Also require at least 25% median paired saving across at least eight joint successes. Otherwise describe any advantage as reliability-led or inconclusive for speed. One 900-second timeout can dominate an average even if the other eleven pairs differ by seconds.
- **If inconclusive.** Exclude a workflow that loses work pending investigation. Prefer more unaided successes, then fewer false finishes, then fewer rescues. If still tied, favor a reduction of at least 20% in total active operator time, then lower first-use setup. With no material difference, use native Swarm for small Gemini-only jobs and boards where provider diversity is required. A tie-break is a usage recommendation, never a superiority claim.
- **Pilot stop rule.** The neutral operator and fixture owner apply this rule and record their rationale before commissioning further runs. Stop after six runs if both tools solve the cases without meaningful failures or friction and the differences would not change the choice. Also stop if conditions cannot be matched or scoring is unreliable. Continue only if a concrete choice remains open and a larger comparison is worth the measured cost. Three different tasks cannot estimate repeatability.

## Follow-ups and cost

| Phase | Timed runs | Planning allowance |
| --- | ---: | --- |
| Preflight | 0 | Two practice runs plus installation and access checks. Record actual time separately. |
| Pilot | 6 | Up to 90 minutes on the clock. Reserve about six person-hours including fixtures, grading, preservation and interviews. |
| Decision trial | 24 | Four to twelve clock hours at the cutoff, six at 15 minutes. At 15 minutes budget roughly three person-days including 12 independent fixtures, supervision, scoring and interviews. |
| Scale check | 2 | Optional one hour per side with six or more peers, an integration conflict, a late correction and a quiet worker. Observe stall recovery, duplicated effort, cleanup and preserved changes. Report as a case study. |
| Best available | separate | If choosing a production team matters, compare a mixed-provider board with the strongest supported native lineup on fresh tasks. Match the concurrency ceiling and scoring. Start with three new pairs and price from actual usage. This tests the package of models and tools together. |

For planning only, four participants × two to four model turns × 10–30k input plus output tokens per turn gives **0.48–2.88M** across six runs and **1.92–11.52M** across 24. These are sensitivity examples, not estimates of billed usage. A turn can include many model calls. Recalculate from practice and pilot usage, including repeated context, cached input and interviews where observable. Report limited or missing native usage as unknown. No new telemetry or per-message token target.

## Blank run record

Copy for each run. Keep the arm key and raw evidence separate from the blind grader's packet.

```text
pair / blind ID / task class / order / snapshot and fixture hashes
workflow / version and digest / requested and observed model, effort, crew
environment, access, cache state, quota, deviations
brief received / first team action / question / operator answer / FINAL / cutoff
frozen result and evidence paths / grader / observed behavior / pass or reason
elapsed seconds / capped seconds / false finish / rescue / work lost
active human minutes / approvals / initial setup / cleanup / grading minutes
waits, retries, missed corrections, repeated commands / transcript references
usage by provider and cache category or unknown / private debrief references
```
