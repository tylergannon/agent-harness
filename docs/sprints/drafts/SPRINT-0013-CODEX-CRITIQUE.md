# Sprint 0013 cross-critique

## Claude

Use Claude’s scoped coordinator, borrowed inputs and completion-order `FnMut(&[T]) -> bool`. Keep every started callback’s value in input order, including late successes and errors. This gives callers one ordering rule and preserves failures they may need to diagnose. Document that the returned vector can exceed quorum.

The token-first sequence is feasible. [Scope::child](../../../crates/agent-harness/src/workflow.rs#L75) already isolates bindings and shares the workdir. A fresh token per fan-out plus timed parent checks avoids changing the shared turn primitive. But checking only on receive timeout can starve cancellation while completions keep arriving. Check before dispatch and after each receive. Interleave ready completions with uncapped dispatch so a large iterator cannot postpone the first predicate check until exhaustion.

Claude’s fake-server checks are the stronger acceptance plan. Gate the winner on both held turns starting, then verify interrupts, archival, nested cancellation, sibling isolation and parent reuse. A low started count alone misses an extra dispatch after quorum.

## Gemini

Keep the cancellation check before `Store::start`. [Session::run_turn_with_schema](../../../crates/agent-harness/src/session.rs#L1191) checks again after creation. Preserve the original `Selection` and existing close path for every started session.

Direct descendant wakeups are attractive, but building a token tree first introduces registration races and stale weak references before demonstrating a need. Start with Claude’s relay. Gemini’s cutoff excludes cancellation errors, but silently drops racing successes and changes ordering when the predicate fires. A stateful `FnMut` need not return true again on the same slice. Reject zero concurrency explicitly.

Move Gemini’s offline checks alongside each step. Add borrowed-input, binding-isolation, panic and forced late-result cases. Compile both examples early. The builder must carry the predicate type into `run` and tie its slice element to the callback output.

## Shared gaps and recommended finish

Both promise panic propagation but describe only value messages. A panicking worker can leave the coordinator waiting forever. Send a value or panic per worker, cancel on panic, join, then resume unwinding. Ensure a predicate panic also requests cancellation before scoped joins.

Migrate [run_peer_reviews](../../../crates/agent-harness/examples/sprint_plan/main.rs#L250) last, exhaustively. Preserve self-exclusion, peer validation and all critic-labelled errors. Catch review panics inside the planner callback to retain its current attribution and let other reviews finish. Prove this with one panic and one ordinary failure in the same batch.
