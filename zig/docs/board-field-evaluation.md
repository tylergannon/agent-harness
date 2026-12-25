# Are boards helping during product work?

Run alongside the [paired Swarm study](board-comparison.md). The pilot holds the job constant. Here we follow actual deliveries, including projects where a board would be excessive. Never combine the scores. Start with existing records and short interviews. Keep product evidence in the product's approved local storage.

## Enrol before the outcome is known

For two working weeks, the duty lead logs consecutive product tasks at intake. Include reviews, investigations, repairs and handoffs where someone might delegate or seek independent verification. Include a one-line record for routine solo tasks with class, effort and acceptance time. Record exclusions such as restricted source access. Each issue or independently acceptable deliverable gets one row even if it spans days, several boards or a switch to direct consultation. Carry unfinished items forward as open. Review after ten eligible tasks or two weeks, whichever comes first. This is a first checkpoint, not a minimum sample for a claim.

Write the acceptance example and who will verify it before choosing a workflow. Record the product, task class, rough effort, urgency, number of dependencies, allowed models, intended team size, feasible alternatives, selected workflow and the reason. Include failed launches and abandoned boards. Protect delivery deadlines. Use the best safe workflow for the job, including a single direct call. Never make two teams implement the same live ticket for measurement.

Expect case studies at this scale. When both products are genuinely suitable, alternate the first choice on successive comparable Gemini-only tasks within a product and class, drawing the starting side once. Record overrides and switches. Compare like-sized jobs within those groups and show individual outcomes and missing data. Separate mixed-provider boards, CLI versus optional MCP use, and direct consultations. Selection, task difficulty and learning can explain differences. The controlled pairs carry the comparative claim.

## What to capture

| When | Person and action | Evidence |
| --- | --- | --- |
| Intake | Lead records the original request time and the first active start. | Issue, brief, environment, frozen acceptance example and expected alternative. |
| During work | Operator notes substantive interventions and minutes of attention, including approval interruptions. Otherwise work normally. | Keep original board events, provider transcripts, terminal evidence and revisions locally. Record switching, external holds and the reason for each. |
| First submission | Lead records time and revision of the first explicit completion claim. | Keep that result even when review rejects it. A batch of replies or an idle runner proves neither agreement nor completion. |
| Acceptance | A reviewer other than the implementer exercises the result through the real product. For a review, reproduce the reported defect or independently check the release decision. | Record observed behavior, revision, time, defects caught or missed, repairs, and any later reopen within seven days. Record release or merge separately. |
| Before retirement | Ask the coordinator and each reachable participant privately. | Record dissent and nonresponse. Preserve evidence before closing seats or removing working copies. |
| Weekly | A reviewer reconciles the records and recommends one change to try. | Link one helpful and one harmful episode where available. Measure time spent doing this evaluation. |

**For delivery**, report wall time from the request to independently verified acceptance, including retries, waits and rework. Also show first-start to acceptance and separately labelled queue, overnight or external holds. Never subtract an estimated hold. A wrong first finish stays visible after repair. Mark jobs less than seven days past acceptance as still under observation. Report accepted, open, abandoned, rescued, false-finish, lost-work and reopened counts over all enrolled jobs. Show age for open jobs and time distributions only with their denominators. Give human attention and evaluation overhead in minutes. Record usage by provider and cache category when available. Unknown means unknown.

**For workflow decisions**, first inspect correctness failures, human interventions and operator minutes. Record whether a second seat identified a defect the first submission missed, with a reproducer confirmed at acceptance. Then examine time lost or saved on the critical path. A faster merge alone says little about the tool if the dominant delay was an overnight review queue. Use normal product acceptance for solo rows and independent verification for enrolled jobs. If record keeping takes longer than active coordination on two successive jobs, retain the short outcome row and interviews, and sample one detailed reconstruction per class at the checkpoint.

**Investigate the timeline.** For a board, use `agent board read --board NAME --history`, then `--seqs N,M` for details. Consult the original local log under `~/.agent/zig/boards/NAME/log.jsonl` or the selected state directory. Join by board, request sequence, trigger, offered IDs, reply link, session and run. A triggered turn can take several posts. Check timestamps against provider tool calls and the submitted diff. For native work use the native roster, visible handoffs and transcripts. Mark differences in coverage. Count failed argument attempts, repeated wrappers, misdelivery, unanswered requests, corrections missed, duplicate edits and operator rescues only where the evidence supports them. Distinguish intentional independent review from accidental duplication. Overlapping waits are not additive. Count a stall against the critical path only when the next necessary step really depended on it.

**Ask privately.** Would you choose this route again for this task, and what would you otherwise use? Show the command you retried or the glue you wrote. What was hard to discover, what went unanswered, and where did you wait or duplicate work? Which other person's finding changed your action? Name one change that would have saved time or prevented a wrong result. Check the account against actual calls and keep disagreements.

**Example of a partial observation.** On Bob's `regatta441c`, #7 requested two reviews. #8 and #9 started 205 and 274 ms later. #10 and #12 arrived after 28.290 and 40.467 seconds. Both identified a reply-routing problem. Their overlap corroborated a defect. Those 40.467 seconds measure collection only. The log does not establish when the operator accepted the repair, how long a solo fix would have taken, or an advantage over Swarm.

## Decide what to change

At the checkpoint show a row per job. For each class ask which coordination changed an outcome, what blocked the next step and whether a simpler route would have worked. Investigate any lost work or incorrect release decision immediately. For repeated friction, propose a concrete user story, preserve a redacted example, and check the next comparable jobs for recurrence. If every job used the same workflow or coverage differs substantially, report case studies only.

**Instrumentation decision.** Start with no new service or hooks. Board events can show routing and receipt. Transcripts can show shell retries and workarounds. Neither can reliably infer human attention or correctness. If repeated incidents cannot be diagnosed, document the exact missing fact, the decision it would change, and the cost of manual recovery. Sample the first two board jobs with observed friction. Have the operator note the operation, duration, exit code and existing request reference for a failed command, unexpected wait, help detour or repeated empty read. Ask peers about hidden retries in their private interviews. Check whether the transcript alone reconstructs the episode, including successful commands. With no incidents the audit remains open. If a gap changes a diagnosis or recovery is too expensive, trial an opt-in local command outcome log with those fields before considering a service. Consider OpenTelemetry only if an approved product collector already exists and joins across processes would answer a recurring question. Keep payloads, commands, prompts, code, paths, identities, credentials and raw transcripts out of exports. Review collection scope, access and retention before enabling anything. Repeat the interviews even if traces become available.

## Copy one local record per job

```text
local ID / product / class / effort / urgency / dependencies
acceptance example / reviewer / available alternatives / choice and reason
actual tools, versions, roles and models / deviations and switches
request / active start / first claim + revision / rejection / accepted + revision
observed behavior / status / open age / rescue / loss / seven-day follow-up
wall time / queue and known holds / operator minutes / evaluation minutes
critical incident / supporting sequence numbers and tool call references
private accounts / contradiction or missing evidence / cost if available
independently confirmed new defect / one change to trial / who will check it / next eligible comparison
```
