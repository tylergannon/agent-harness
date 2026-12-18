# Sprint 0013 merge notes

## Planning lanes

Tyler explicitly requested Gemini alongside Claude and Codex. All three passed live preflight through `agent`, produced independent drafts and reviewed both peers. The installed aliases resolved to `gpt-6.3-astra`, `claude-fable-5-2` and `gemini-4-neon-low`. The explicit requests superseded the configured Sol and default Gemini selections.

## Claude draft strengths

[Claude](SPRINT-0013-CLAUDE-DRAFT.md) starts with a readable caller and an early check on Rust type inference. Scoped threads support borrowing. The planner shows exhaustive use while a separate example shows quorum. Its proposal to keep every started value preserves late successes and failures for diagnosis.

## Codex draft strengths

[Codex](SPRINT-0013-CODEX-DRAFT.md) specifies exactly when the result set closes, checks for completions during uncapped dispatch and includes panic handling during cleanup. A held fake turn proves cancellation reaches the provider boundary.

## Gemini draft strengths

[Gemini](SPRINT-0013-GEMINI-DRAFT.md) checks cancellation before session creation, passes the shared token straight into a turn and covers lock ordering. Its example makes the cost of late cancellation errors clear.

## Consensus themes

Every draft uses a coordinator, scoped workers, borrowed inputs and a predicate over accumulated values. All keep ordinary errors in the caller's hands. All recommend migrating just peer reviews and exercising cancellation offline.

## Valid critiques accepted

- [Claude](SPRINT-0013-CLAUDE-CRITIQUE.md) and [Gemini](SPRINT-0013-GEMINI-CRITIQUE.md) favor returning exactly what the predicate saw. Late results can include errors caused by our own cancellation. A caller needing all outcomes can omit `.until()`.
- [Codex](SPRINT-0013-CODEX-CRITIQUE.md) highlights a potential hang when a panicking worker never sends a completion. Cancel before joining on unwind. Check ready results during dispatch and before refilling a slot. Gate the winning result on the held turn actually starting.
- Compile both API examples, including an explicitly typed predicate. A stateful predicate can change its mind, so test the accepted values without calling it again.

## Critiques rejected

- The Codex critique favors input order for every started callback. That makes it hard to tell which completions triggered the stop. Accept the cost of losing late successes and document how to carry identity in the output.
- Avoid a fixed polling interval for nested cancellation. It adds latency and checking only on timeout can miss cancellation under sustained completions. Share the group's token with its turns and link only nested groups. The exact internal mechanism is flexible.
- Silently treating zero as one hides a caller error. Reject it before launch.

## Interview refinements

Tyler asked us to guard against over-engineering that expands the sprint and to require an adversarial review for adventitious complexity after development. The implementation PR must account for the findings before merge. The earlier draft critiques cover the plan only.

The proposal retains the planner conversion and labelled panic reporting to exercise the API without changing the example's failure behavior.

## Final decisions proposed for approval

Keep the two independent builder options, no default limit, caller-owned outcomes and ordinary Rust loops. Evaluate a borrowed slice as completions arrive. End the sample at the first match, then interrupt and join. Preserve input ordering when exhaustive. Use the planner for exhaustive work and an offline example for early stopping. Keep the implementation small and the cancellation mechanism private.
