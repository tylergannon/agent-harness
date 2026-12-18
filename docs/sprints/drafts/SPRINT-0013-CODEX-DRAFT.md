# Sprint 0013 · Fan-out for Rust workflows

## Pyramid Index

- **L0** Run independent work in parallel and stop when enough answers arrive.
- **L1** Callers choose the limit, stopping rule and meaning of each result. Scope owns dispatch, cancellation and joins.
- **L2** [Use Cases](#use-cases) shows the calls. [Architecture](#architecture) settles races. [Definition of Done](#definition-of-done) gives offline checks.

## Overview

Add one builder to the Unix workflow API. Keep `child(name)`, sequential loops, retries and aggregation in ordinary Rust. Scope lifetimes still govern cleanup. Only the caller can interpret an ordinary returned `Err`.

## Use Cases

The sprint planner needs every critic. Another caller can stop after two usable reviews.

```rust
let all = cx.fan_out("reviews", &reviewers).run(review);

let enough_reviews = |rows: &[Result<Review, Error>]| {
    rows.iter().filter(|r| r.is_ok()).count() >= 2
};
let sample = cx.fan_out("reviews", &reviewers)
    .concurrency(3).until(enough_reviews).run(review);
```

## Architecture

Accept `IntoIterator`, including borrowed inputs. Use scoped threads so only items and outputs need `Send`, and the shared callback implements `Fn(Scope, I::Item) -> T + Sync`. Return `Vec<T>` directly. Each invocation gets its own indexed child under the named group, with inherited bindings, local writes and the same workdir.

The coordinator calls `FnMut(&[T]) -> bool` after each received value in channel order, including errors. Empty input returns immediately. On the first true, freeze that exact slice, including the triggering value. Stop dispatch, cancel this group, join everyone and discard later deliveries, even those already queued. A nested run that observes ancestor cancellation likewise keeps only values already accepted. Exhaustive runs, including those where the predicate never fires, return every value in input order.

## Implementation Plan

1. **Connect cancellation.** Give each fan-out a child `CancelToken`. Ordinary children inherit the current token. Nested groups and structured turns register downstream tokens under the parent’s cancellation lock. Keep weak links, prune expired entries and immediately cancel late registrations. Notify waiters and propagate outside the lock. Preserve `unless_cancelled` spawn coordination. Expose `Scope::is_cancelled()` for Rust work. Pass the linked turn token into `run_turn_with_schema`, preserving the resolved `Selection`, explicit session close and combined errors.
2. **Schedule work.** Enumerate on the calling thread. Check for cancellation and ready completions between launches. Default to uncapped dispatch. Reject zero before spawning. With a positive limit, wait at capacity and evaluate before refilling. Have workers send indexed values or caught panics over an unbounded completion channel. Keep parallel index and value vectors so predicates borrow contiguous values without cloning. On worker or predicate panic, cancel before joining and resume unwinding afterward. Check for panics even while draining late results.
3. **Use it in the planner.** Replace only `run_peer_reviews`’ manual threads with exhaustive fan-out over borrowed critics. Keep peer filtering and validation inside the callback. Catch review panics there and return `(critic, Result<Review>)`. Collect every labelled failure before deciding whether to proceed to the editor.

## Files Summary

Under `crates/agent-harness/`, edit `src/workflow.rs` for the builder, turn wiring, examples and tests, `src/turn.rs` for linked tokens and tests, and `examples/sprint_plan/main.rs` for peer reviews.

## Definition of Done

- Use barriers and channels to prove overlap, peak concurrency, isolated bindings, reversed completions restored to input order, and no refill after a match. Force a late result and verify the exact returned slice and worker cleanup.
- Hold a nested fake app-server turn with `Start::Hold`. Let a sibling satisfy the predicate. Require `turn/interrupt` within a bounded wait without releasing the turn manually. Verify archive and closed records before return, and that parent and unrelated work continue.
- Cover registration races, panic cleanup and attributed planner failures. Pass `just check` offline.

## Risks and Mitigations

Uncapped runs can launch every item before the first answer. Set a limit for expensive calls. Joining can still wait on callbacks that ignore cancellation or on session close.

## Dependencies and Open Questions

Reuse the standard library and existing session API. The indexed process engine separates bounded delivery (196–228) from explicit cancellation (345–410). See `repos/a426ae055d8ca9dcebf36eb1/cd42566aab9e21903e96b4d59ab7e674f7fb415d/crates/cli-stream/src/process.rs` in the token cache. No open questions block implementation.
