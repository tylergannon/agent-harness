# Sprint 0013 · Fan-out for Rust workflows

## Pyramid Index

- **L0** Add `Scope::fan_out` so Rust workflows run independent work concurrently, optionally bound concurrency, and stop early when enough results arrive.
- **L1**
  - Builder API: `cx.fan_out(label, items).concurrency(n).until(pred).run(f) -> Vec<T>`.
  - Hierarchical `CancelToken` propagates cooperative early-stop cancellation into nested scopes and active `run_structured` turns without affecting the parent.
  - Replace manual thread orchestration in `sprint_plan::run_peer_reviews`; verify overlap, ordering, bounds, cancellation, and session cleanup offline.
- **L2** [Overview](#overview) · [Use Cases](#use-cases) · [Architecture](#architecture) · [Implementation Plan](#implementation-plan) · [Files Summary](#files-summary) · [Definition of Done](#definition-of-done) · [Risks and Mitigations](#risks-and-mitigations) · [Dependencies and Open Questions](#dependencies-and-open-questions)

## Overview

`Scope` (Sprint 0011) gives Rust workflows isolated bindings and typed turns, but callers still hand-roll `std::thread::scope`, join handles, and error collection (as in `examples/sprint_plan/main.rs`). Sprint 0013 adds `Scope::fan_out` for parallel execution with optional concurrency limiting and wall-time early stop (`until`). Sequential loops, retries, error policy, and aggregation remain ordinary Rust.

## Use Cases

**Exhaustive fan-out (simplest call):**
```rust
let reviews: Vec<Result<Review, Error>> = cx
    .fan_out("reviews", &reviewers)
    .run(|mut lane, reviewer| {
        lane.set("reviewer", &reviewer.name)?;
        lane.run_structured(&reviewer.route, PROMPT)
    });
```

**Bounded early-stop fan-out (quorum with caller-owned error handling):**
```rust
let verdicts: Vec<Result<Verdict, Error>> = cx
    .fan_out("quorum", &models)
    .concurrency(3)
    .until(|done| done.iter().filter(|r| r.is_ok()).count() >= 2)
    .run(|lane, route| lane.run_structured(route, PROMPT));
let ok: Vec<Verdict> = verdicts.into_iter().filter_map(Result::ok).collect();
```

## Architecture

- **Builder (`workflow::FanOut`)**:
  - `Scope::fan_out<'a, I>(&'a self, label: impl Into<String>, items: I) -> FanOut<'a, I>` where `I: IntoIterator`, `I::Item: Send`.
  - `.concurrency(max: usize)` (optional; defaults to unbounded parallel dispatch; `0` clamps to `1`).
  - `.until<P>(pred: P)` (optional; `P: FnMut(&[T]) -> bool`).
  - `.run<F, T>(self, f: F) -> Vec<T>` where `F: Fn(Scope, I::Item) -> T + Send + Sync`, `T: Send`.
- **Scoped execution & ordering**:
  - Uses `std::thread::scope` so borrowed inputs and non-`'static` closures work directly.
  - Each item receives `parent.child(format!("{label}/{idx}"))` with a snapshot of parent bindings, shared `workdir`, and the fan-out's child `CancelToken`.
  - Workers send `(idx, T)` over an `mpsc` channel to the coordinator thread, which dispatches pending items up to `concurrency` and evaluates `until(&collected)` as each result arrives.
  - **Ordering & early-stop race rule**: Exhaustive runs (no `until`, or `until` never fires) sort by `idx` and return `Vec<T>` in input order. When `until` returns `true`, the coordinator stops dispatching, cancels the fan-out token, joins all spawned workers, and returns **only** the results collected up to the satisfying completion (in completion order), discarding late results from racing/cancelled workers so `until(&returned)` holds and late `Err(Cancelled)` values do not pollute the output.
  - **Panics**: If any worker panics, cancel remaining work, join all workers, and resume the first panic.
- **Hierarchical cancellation (`turn::CancelToken`)**:
  - Add `CancelToken::child(&self) -> CancelToken` backed by a lightweight parent→children notification list so cancelling a parent wakes child `wait_timeout` callers, while cancelling a child never affects its parent or siblings.
  - Add `cancel: CancelToken` to `Scope` (inherited by `Scope::child`, forked via `self.cancel.child()` per `fan_out`) and expose `Scope::is_cancelled(&self) -> bool`.
  - `Scope::run_structured` fast-fails before `store.start` if `self.cancel.is_cancelled()`, passes `&self.cancel` to `session.run_turn_with_schema`, and always runs `store.close` if a session started.

## Implementation Plan

1. **Phase 1 · Hierarchical `CancelToken`**: Add `CancelToken::child()` and parent-to-child propagation (including `wait_timeout` wakeups) in `crates/agent-harness/src/turn.rs`, with unit tests for downward-only propagation.
2. **Phase 2 · `Scope` cancellation & `FanOut` builder**: Wire `CancelToken` into `Scope` and `run_structured`; implement `FanOut`, `.concurrency()`, `.until()`, and `.run()` in `crates/agent-harness/src/workflow.rs`.
3. **Phase 3 · Planner example**: Simplify `run_peer_reviews` in `crates/agent-harness/examples/sprint_plan/main.rs` to use `cx.fan_out("peer-reviews", critics).run(...)`. Keep peer validation and error aggregation in `sprint_plan`.
4. **Phase 4 · Offline verification**: Add deterministic unit/integration tests using barriers, channels, and `fake_app_server::Daemon` covering concurrent overlap, input-order exhaustive output, concurrency cap, `until` early stop + nested cancellation, and session close on cancelled turns.

## Files Summary

- `crates/agent-harness/src/turn.rs` — `CancelToken::child()` and parent-to-child wakeup propagation.
- `crates/agent-harness/src/workflow.rs` — `Scope` cancel token plumbing, `Scope::is_cancelled`, `Scope::fan_out`, `FanOut` builder, and offline tests.
- `crates/agent-harness/examples/sprint_plan/main.rs` — Replace manual `thread::scope` in `run_peer_reviews` with `cx.fan_out`.

## Definition of Done

- Offline tests prove: (1) true parallel overlap (barrier), (2) exhaustive input ordering, (3) `concurrency(n)` never exceeds `n` active workers, (4) `until` stops new dispatch, cancels in-flight `run_structured` turns promptly, preserves parent `Scope` liveness, and closes started sessions, (5) nested `fan_out` cancels downward only.
- `sprint_plan` compiles and passes existing checks using `fan_out`.
- `cargo fmt --check`, `cargo clippy --workspace --all-targets`, and `cargo test --workspace --locked` pass.

## Risks and Mitigations

- **Lock ordering in `CancelToken` tree**: Parent cancelling while child registers could deadlock if locks nest both ways. *Mitigation*: Always acquire parent lock before child lock, or copy child `Weak` refs out of the parent lock before cancelling children.
- **Unbounded thread spawn on large iterators**: Default unbounded concurrency spawns one thread per item. *Mitigation*: Document `.concurrency(n)` for large inputs; do not add a hidden default cap (per settled decision).

## Dependencies and Open Questions

- **Dependencies**: None (reuses `std::thread::scope`, `CancelToken`, `Scope`, and `fake_app_server`).
- **Open question (tradeoff)**: On early stop, discarding late racing completions keeps `until(&returned)` true and avoids spurious `Err(Cancelled)` entries, at the cost of dropping a genuine late `Ok` that raced the trigger. Confirm whether discarding late races or returning all joined completions is preferred.
