# Sprint 0013 · Fan-out for Rust workflows (Claude draft)

## Pyramid index

- **L0** `cx.fan_out(name, items).run(f)` runs independent work in parallel and returns the callback's values. `.until(pred)` returns early once the caller has enough.
- **L1** Scoped threads, one coordinator, one cancellation token per fan-out. No cap unless asked. Every started worker is joined before `run` returns.
- **L2** [Architecture](#architecture) fixes the signatures and the early-stop rule. [Implementation plan](#implementation-plan) names the edits. [Definition of done](#definition-of-done) lists the offline checks.

## Overview

[`run_peer_reviews`](../../../crates/agent-harness/examples/sprint_plan/main.rs) spends forty lines on scoped threads, joins and panic mapping to run three turns. This sprint moves that into `Scope` and adds the one thing hand-written code rarely gets right: stopping early and interrupting the turns still running. Sequential loops, retries and aggregation stay in ordinary Rust.

## Use cases

```rust
// Exhaustive: one value per item, input order.
let reviews: Vec<Result<Review>> =
    cx.fan_out("reviews", &critics).run(|cx, critic| review(&cx, critic));

// Early stop: two usable reviews are enough.
let reviews = cx.fan_out("reviews", &critics)
    .concurrency(3)
    .until(|done: &[Result<Review>]| done.iter().filter(|r| r.is_ok()).count() >= 2)
    .run(|cx, critic| review(&cx, critic));
```

Failure handling is the caller's: return `Result` from the callback, then partition, `collect::<Result<Vec<_>>>()` or retry in a loop.

## Architecture

**Signatures.** `Scope::fan_out<I: IntoIterator>(&self, name, items) -> FanOut<'_, I, ()>`. `concurrency(usize)` panics on zero. `until<T>(impl FnMut(&[T]) -> bool)` pins `T`. `run<T, F>(f) -> Vec<T>` with `F: Fn(Scope, I::Item) -> T + Sync`, `T: Send`, `I::Item: Send`. Scoped threads let items and the callback borrow from the caller.

**Child scope.** Invocation *i* gets `self.child("{name}/{i}")`, which already snapshots bindings and shares the workdir and `Store`.

**Dispatch.** The calling thread coordinates. It pulls items lazily, spawns up to the cap (all of them when uncapped) and receives `(index, T)` on a channel. With a cap, each completion triggers the next spawn.

**Predicate.** `until` sees finished values in completion order, evaluated on the coordinator after each arrival, so it needs no `Sync`. It is never called again after returning true.

**Early-stop rule.** When the predicate returns true the coordinator pulls no further items, cancels the fan-out token and joins every started worker. *Every started invocation contributes its return value. Unstarted items contribute nothing. The result is in input order.* A cancelled turn therefore appears as the callback's own `Err`, and a worker that finished during the join is kept, not discarded. An exhaustive run is the same rule with nothing left unstarted.

**Cancellation.** `Scope` gains a private `CancelToken`. `child()` shares it. `run_structured` passes it to [`run_turn_with_schema`](../../../crates/agent-harness/src/session.rs) in place of today's private token, so cancellation becomes the existing turn interrupt and the session still closes on the same path. Each fan-out creates a fresh token for its children. That keeps cancellation inside the subtree and leaves the parent and its siblings untouched. For nesting, the coordinator waits with `recv_timeout` (about 25 ms) and relays its parent token into its own. Add `Scope::is_cancelled()` so a callback's own loop can stop.

**Panics.** Cancel the fan-out, join everyone, then resume the first panic on the caller.

**Timing.** One debug line per invocation with elapsed time, under the existing `debug` flag. No public report type.

## Implementation plan

1. **Token plumbing.** Add the token to `Scope`, share it in `child()`, use it in `run_structured`, add `is_cancelled()`. Existing tests must pass unchanged.
2. **`FanOut`.** Builder, coordinator, early stop, panic handling and nested relay in a new `workflow/fan_out.rs`. First step: compile both snippets above to confirm inference. If the inline closure needs more than the one parameter annotation shown, keep `until<T>` and document it.
3. **Planner.** Replace `run_peer_reviews` with an exhaustive fan-out returning `(critic, Result<Review>)` pairs and keep the aggregated error message. The planner needs every review, so it does not use `until`.
4. **Docs.** Module rustdoc carries the two snippets and the early-stop rule.

## Files summary

| File | Change |
|---|---|
| `crates/agent-harness/src/workflow.rs` | Scope token, `fan_out`, `is_cancelled` |
| `crates/agent-harness/src/workflow/fan_out.rs` | New: builder, coordinator, tests |
| `crates/agent-harness/examples/sprint_plan/main.rs` | `run_peer_reviews` uses `fan_out` |

## Definition of done

Offline tests, closures only unless noted:

- **Overlap** — N callbacks pass a `Barrier::new(N)`.
- **Ordering** — completion forced in reverse, result in input order.
- **Bounded dispatch** — peak in-flight never exceeds the cap. After early stop the started count stays below the item count.
- **Borrowed input** — `&Vec<String>` and a callback capturing a local by reference compile and run.
- **Cancellation and cleanup** — on the [fake app-server](../../../crates/fake-app-server/src/lib.rs), one fast turn and two held turns. `until` returns after the first. Assert `turn/interrupt` reached both held turns, every session is archived, `run` returns well inside the hold time, and the parent scope runs another turn afterwards.
- **Nesting** — cancelling an outer fan-out interrupts a turn held inside an inner one. A sibling outside the fan-out is unaffected.
- **Panic** — one panicking worker cancels the rest, all join, the panic resurfaces.
- Formatting, Clippy and locked tests pass. `just install-dev` after merging to `dev`.

## Risks and mitigations

| Risk | Mitigation |
|---|---|
| Provider ignores the interrupt, so the join waits | `CancelToken` is documented as a request. Assert promptness only on the fake. State in rustdoc that `run` waits for workers. |
| Uncapped fan-out over many items spawns many threads and sessions | Settled default. Document `.concurrency(n)` as the remedy. |
| Relay polling adds up to 25 ms to nested cancellation | Negligible next to a model turn. Avoids changing `CancelToken`. |
| Callback ignores cancellation in its own loop | `is_cancelled()` plus rustdoc. Cooperative by design. |

## Dependencies

None new. Uses `std::thread::scope`, `std::sync::mpsc` and the existing `CancelToken`, `Store` and fake app-server.

## Open questions

1. **Kept or discarded late results?** Recommended: keep everything that started, as above. The alternative returns only what the predicate saw. That is tidier but throws away finished work and makes the result depend on join timing.
2. **Completion-order `&[T]` for the predicate?** Recommended. The input-order alternative is `&[Option<T>]`, which makes the common "count the good ones" predicate noisier.
3. **Zero concurrency.** Recommended: panic, since `run` returns `Vec<T>` and has no error channel.
