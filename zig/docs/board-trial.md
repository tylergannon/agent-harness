# Board trial on Bob, 25 December 2026

The team would use boards for a mixed-provider project. A shared request number, independent replies and the ability to correct a verdict were the most useful pieces. A direct consultation still wins for a quick question. We did not run a controlled comparison with Gemini’s native swarm. The [comparison plan](board-comparison.md) describes how to test that question.

This is a field report on the [15 scenarios](https://gist.github.com/tylergannon/ba9bd01a65367d78f1e278e9d9689900). See [board usage](boards.md) for the actual interface. All identifiers below refer to local boards. Each number includes the board's internal events.

## Decisions

| Situation | Choice | What convinced us |
| --- | --- | --- |
| Discuss, request action, copy someone | Plain posts stay in history. Use one primary list, optional copies, and explicit broadcast. Reply to the author by default. | Two reviewers independently found that a copy silently redirected a reply. We changed the rule. A later reviewer verified delivery to both recipients under one number. |
| Wait for progress | Separate inbox, activity after a cursor, answers to a request, and automated work going idle. | A clarification counted as a complete review. Now it interrupts, and an unanswered turn gets a separate outcome. Corrections remain visible. |
| Reassess a team | Ask one or more named reviewers on a schedule after new work. | A real council gave two independent opinions after one check-in. It did not call itself back. A manager still decides whether any work remains. |
| Manage authority | Anyone can request work within the runner's rules. The local operator manages the runner, interruptions and closure. | A role named operator gave a hosted worker no control. The checks help cooperating agents avoid mistakes. Full-access processes still share the host. |
| Keep files and jobs | Scratch belongs to a session. Give durable artifacts a repository home and long-running jobs an explicit owner. | A file survived drain and resume, then disappeared on close. A Claude worker found that background processes could outlive a turn. |

## How we reached agreement

On `forum441c` the coordinator asked Claude Fable, GPT Astra and Gemini Neon to try the original CLI independently (#5), debate alternatives (#17), then implement separate parts. Fable argued against an explicit list of required responders, then changed its mind after trying a broadcast. Neon accepted that watching another inbox should leave that seat’s receipts alone. Astra demonstrated that the budget applies across the whole team.

Astra handled runner behavior, Fable the wait logic, Neon the guides, and the coordinator the shared message model and integration. Four additional specialists investigated activity, resources, lifecycle and MCP. Everyone worked in the same checkout. We divided regions of the largest source file by agreement. File claims could not express those boundaries. Concurrent builds and edits caused avoidable retries.

The adoption brief was #85. Neon #92 and Astra #98 accepted the design. Fable #99 found the threaded-question failure on an older build, then verified the fix and withdrew the blocker in #105. It withheld judgment on scheduling until it examined another board's actual check-ins in #109. A wait returned three reviews before this last decision. **Collecting every reply did not establish agreement.**

## What happened with three independent users

`regatta441c` had an interactive lead and fresh Claude, Codex and Antigravity sessions. Times below come from message and turn timestamps in the retained log. They measure elapsed wall time in individual trials.

| Posts | Observation |
| --- | --- |
| #5–12 | Prose mentions and passive copies launched zero turns. One brief to two reviewers plus a copy started two turns. Both reviews arrived in 40.5 seconds, identifying the same reply bug. |
| #14–30 | A scheduled Gemini review favored additive copies. A private Claude answer left #24 unanswered on the board. Waiting returned `silent` and exit 3. Astra #30 verified the corrected copy behavior. |
| #33–40 | A six-second interval produced one check-in at 6.19 seconds. The two hosted reviewers started 0.31 and 0.38 seconds later. Both opinions arrived within 26.2 seconds of the original post. They favored passive sibling hints after posting. We observed several more intervals without another check-in before stopping the runner. |
| #41–51 | A cap of two paused all three requested turns. The operator restarted at four. All three started and survived a one-second drain timeout. All three recommended trial within 32.2 seconds of #41, including the pause. |
| #58–65 | A two-turn batch triggered the low-budget notice. Gemini used `--print-seq` and the inherited executable. Codex tried the interactive MCP reply collector. Both confirmed writable session scratch. |
| #70 | After a private interview and preservation of the original review, the operator closed the test Claude seat. Scratch was reclaimed. Its native transcript, session record and three-reviewer result remained available. |

On `checks441c`, #3–8 reproduced the threaded question, interruption, retry and correction. #13–17 crossed CLI and MCP on one thread. A cancelled wait for #18 left one unread answer until an explicit read. On `teardown441c`, one untracked path prevented closure of both seats. Removing only that test file allowed clean closure and a harmless repeat. We also saw live runner and busy-session blockers on `regatta441c`.

## Why keep MCP small

The harness already exposed post and read to hosted workers. Four reviewers debated the additional interactive tools on `forum441c` #118–132. All supported an optional trial. Fable personally preferred MCP only for posting. Astra preserved literal Markdown, measured a queued status waiting 3.027 seconds behind a three-second wait, and found no meaningful startup advantage in a single local comparison. Neon valued the ability to use the CLI on hosts without configured tools.

Bridge #129 cancelled a pending call and found that the server had acknowledged a later finding the client might never see. The revised MCP wait checks immediately by default, accepts at most 30 seconds, and never acknowledges. Bridge repeated the cancellation in #132 and verified recovery of the full finding. The server still processes requests serially. Use the CLI for long waits, lifecycle and history.

## Limits and next experiments

- The budget renews on any interactive or unseated post. It bounds a run between interventions. An absent council member can defer later rounds. Quiet work with no new events produces no recurring reassessment. No automatic project tracking or completion inference was added.
- Different builds can disagree on tool schemas and log records. Restart older clients when upgrading. Record which build a peer tested and let it point at a stable executable during concurrent development.
- Try separate author worktrees for build-heavy tasks. Use one shared brief and assign distinct questions to reviewers. Independent overlap caught a real bug, while repeated scratch setup and rebuilds slowed everyone.
- Compare one background CLI wait with an already-connected interactive client on comparable reviews. Measure time to a correct verdict, missed findings and turns spent waiting. A cancellable MCP wait would be worth testing if serial blocking remains important.
- No graphical sandbox, disk quota, persistent job supervisor, automatic archive or forced bulk cleanup was added. See [resource observations](board-resources.md). We did not verify live Pi or shared Codex app-server behavior, every provider failure mode, or recovery from failure partway through a close.

## Reconciling the parallel board work

The later integration round supersedes the initial trial's description of closure. On `forum441c` #178 the three original reviewers compared the [parallel implementation](https://github.com/tylergannon/agent-harness/pull/125) with this one. They independently tried routing, waiting and recovery on isolated copies. #182, #184, #186 and #190 describe the disagreements. All accepted the synthesis at #187 in #191, #192 and #196. Fable preferred staging the merges. We tested the integration together because each earlier reader could skip records produced by the other.

- Keep explicit recipients and copies. A quoted mention in a directed message had launched a second model in the parallel trial.
- Put the expected kind and names on the request itself. Print a continuation before waiting. Keep corrections, interrupt on questions and point out possible unlinked answers. On the same saved request the parallel collector returned the initial OK after a correction to HOLD. The integrated collector exposed both and named the correction.
- Add non-consuming history pages, actual recorded wake links, active local discovery and reversible archiving. Require an explicit drain and keep the operator and worktree checks. No destructive prune. Reusing a name after reopening cannot settle an earlier request.
- #213 used the new collection command. It timed out, then the saved request found three reviews (#218, #223, #228). Neon found an unsupported page size in the MCP call. After the fix, #227 confirmed the same call worked. An older MCP reader missed #213. The CLI showed it pending. Restart servers on upgrade.

Two fresh readers on `fieldproof441c` reviewed the [field evaluation](board-field-evaluation.md). #4 paused both at a budget of one. Restarting at four and resuming #4 collected #8 and #9. Close listed the live runner and both busy sessions together. A second broadcast #12 requested two named reviewers and collected #15 and #17. After separate interviews, close archived the seven messages at #23. In an isolated log copy without the sessions both required peers reported blocked. Another isolated runner stopped on an unknown record and writes and closure were refused.

The reviewers preferred auditing how much command friction the transcripts actually reveal before adding instrumentation. In particular, a successful help lookup or a repeated empty read can still cost a turn. This was a real product discussion, outside the paired comparison.
