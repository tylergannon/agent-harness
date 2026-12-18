# Sprint 0013 · Claude critique

Both drafts agree on the shape: scoped threads, an indexed completion channel, `FnMut(&[T]) -> bool`, a child `CancelToken` per fan-out and a planner swap. They differ in precision and weight.

## Codex draft

- **Strongest** — The race rule is exact: freeze the slice that satisfied the predicate, including the triggering value, and discard everything later. The Definition of Done is the better one: `Start::Hold`, `turn/interrupt` within a bounded wait, archive and closed records, `just check`.
- **Over-built** — Registering a token per structured turn is unnecessary. `run_structured` creates a private token today ([workflow.rs:175](../../../crates/agent-harness/src/workflow.rs)) that nothing else cancels, so the Scope's token can be passed straight through. Only fan-outs then register children, and pruning becomes minor.
- **Gaps**
  - "Reject zero" names no mechanism, and `run` returns `Vec<T>`.
  - Catching panics inside the planner callback needs `AssertUnwindSafe` and keeps the bookkeeping the sprint is meant to remove.
  - Ancestor cancellation shortens an exhaustive result. That is correct, but the draft never tells callers that positions stop matching inputs.

## Gemini draft

- **Strongest** — The clearest signatures and phase order. It passes `&self.cancel` directly to the turn and fails fast before `store.start`. It names the lock-ordering risk.
- **Gaps**
  - The quorum example probably does not compile. `.until(|done| done.iter().filter(|r| r.is_ok())…)` runs before `run` fixes `T`, so `r.is_ok()` has no type to resolve against. Codex's annotated named predicate works and matches Tyler's spelling.
  - Clamping `0` to `1` hides a caller bug.
  - The Definition of Done says "promptly" without a bound or a hold mechanism. It lists raw cargo commands weaker than `just check`, which adds `--all-features` and `-D warnings`.
  - Its open question reopens a rule the intent asked us to settle.
  - The planner currently reports a panic as a labelled error ([main.rs:286](../../../crates/agent-harness/examples/sprint_plan/main.rs)). The draft drops that without saying so.

## Recommended merge

1. **Cancellation** — Add `CancelToken::child()`. Keep weak children inside the existing mutex. `cancel` takes the list and cancels the children after releasing the lock. A child registered after cancellation is cancelled immediately. `Scope` carries one token: `child(name)` shares it, `fan_out` forks it and `run_structured` passes it and checks it before `store.start`. No per-turn registration.
2. **Results** — Use Codex's frozen-slice rule, in completion order. Exhaustive runs return input order. Document that an early stop or ancestor cancellation returns fewer values, so callers who need attribution return it inside `T`, as the planner already does with `(critic, Result<Review>)`.
3. **Predicate** — Show it as a named function or an annotated closure. Compile both use cases as doctests.
4. **Zero** — Panic in `.concurrency(0)` with a documented message.
5. **Panics** — Cancel, join everyone, resume the first panic. The planner lets a panic propagate. This trades one labelled error line for no `catch_unwind`.
6. **Order** — Token and tests, then Scope wiring, then the builder, then the planner. Take Codex's Definition of Done and add a downward-only nested test and the doctests.

## Trade-off to confirm

Item 5 changes what a planner panic looks like. Everything else follows settled decisions.
