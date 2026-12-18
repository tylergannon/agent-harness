# Sprint 0013: Fan-out for Rust workflows

## Pyramid index

- **L0** Run independent tasks in parallel and stop once the caller has enough answers.
- **L1**
  - Give each invocation a child scope and return the callback's values directly.
  - Let callers cap concurrency and decide when to stop.
  - Interrupt outstanding turns inside the group and join every worker before returning.
  - Require an independent adversarial review of the finished implementation for scope creep and unnecessary complexity.
- **L2** [Use cases](#use-cases) show the calls. [Architecture](#architecture) defines results and cancellation. [Implementation plan](#implementation-plan) and [Definition of done](#definition-of-done) cover delivery and proof.

## Overview

Add `fan_out` to the Rust workflow API. Keep `cx.child(name)` and ordinary Rust loops for sequential steps, retries and decisions. Leave a separate iterator, PromiseLoop, mandatory scope callbacks and replay or recovery machinery out of this sprint.

**Keep the scope small.** Add an option, abstraction or dependency only when a use case or correctness requirement below needs it. Reuse existing session and cancellation behavior. Leave speculative extensions and unrelated refactors for separate proposals.

## Use cases

A planner needs every review. A second caller can proceed with two successful reviews.

```rust
let all = cx.fan_out("reviews", &reviewers).run(review);

let enough_reviews = |done: &[Result<Review, Error>]| {
    done.iter().filter(|r| r.is_ok()).count() >= 2
};
let sample = cx.fan_out("reviews", &reviewers)
    .concurrency(3)
    .until(enough_reviews)
    .run(review);
```

Either option works alone. An `Err` counts as one returned value. The caller decides whether it contributes to quorum, warrants a retry or fails the workflow. If the input runs out before quorum, the caller still gets all the results and can decide how to proceed.

## Architecture

Accept `IntoIterator`, including borrowed items. Call `review(child_scope, item)` once per dispatched item. Each child inherits a snapshot of bindings and keeps its own writes local. All share the working directory. Preserve the caller's resolved `Selection` unchanged.

Return `Vec<T>` for any worker output `T` that can cross threads, including `Result`. No implicit cap. A positive limit bounds active callbacks and a free slot can start another item without waiting for a batch. Document a panic on `.concurrency(0)` before dispatch.

The coordinator evaluates `FnMut(&[T]) -> bool` once per accepted value, before refilling, over every value accepted so far. Results are in no particular order. Empty input returns an empty vector without invoking the predicate.

| How the run ends | What the caller receives |
|---|---|
| All items finish without a match | Every value |
| The predicate first returns true | Exactly the slice it saw, including the triggering value |
| An enclosing fan-out cancels this run | Values already accepted |

On a stop, dispatch no more work. Request cancellation down this group, join every worker and discard later values. A late success can be lost. Return an item ID alongside each value when attribution matters.

## Implementation plan

1. Compile the two call shapes early. Use scoped threads so items and callbacks can borrow local data. Keep the iterator and predicate on the calling thread. Check ready completions between launches even without a cap. Collect accepted values in one vector and use item indices only to name child scopes.
2. Give each fan-out its own cancellation token. Ordinary child scopes and turns share the current token. Link nested groups downward so stopping one leaves its parent and unrelated groups usable. Expose `Scope::is_cancelled()` for cooperative Rust callbacks. Check before opening a session, pass the token into `run_turn_with_schema` and keep the existing close path.
3. Ensure a worker panic wakes the coordinator. On a worker or predicate panic, cancel before joining and propagate the panic after cleanup. Use normal Rust lifetimes. Keep diagnostics lightweight. Drop cannot infer whether the caller returned an error.
4. Replace the scoped threads in `run_peer_reviews` with an exhaustive fan-out over borrowed critics. Return critic-labelled results. Keep self-exclusion, peer validation and collection of all failures, sorted for stable diagnostics, before the editor runs. Handle reviewer panics locally so they still produce a labelled error and the other reviews finish.
5. After development and before merge, have an independent reviewer conduct an adversarial review of the full implementation diff against this sprint. Ask what can be deleted or simplified without losing required behavior. Challenge extra public API, scheduling machinery, cancellation bookkeeping and complexity pushed onto callers. For each finding, identify a simpler alternative and the behavior it must preserve.

## Files summary

- [workflow.rs](../../crates/agent-harness/src/workflow.rs) and a private fan-out module as needed for the builder, cancellation wiring, examples and tests.
- [turn.rs](../../crates/agent-harness/src/turn.rs) for any internal child-token support. Preserve cancellation wakeups and existing spawn coordination.
- [sprint_plan/main.rs](../../crates/agent-harness/examples/sprint_plan/main.rs) for peer review dispatch and error handling.

## Definition of done

- Compile examples using borrowed inputs. Use channels or barriers to prove overlap, isolated bindings, bounded refill and no new dispatch after a match. Check results by membership or sorted copies. Only the cutoff slice is exact.
- Force a late result and verify the exact cutoff, including a failed result before quorum. Check an unmet quorum, empty input, zero limit and panic cleanup.
- Hold a nested turn with the [fake app server](../../crates/fake-app-server/src/lib.rs). Let a sibling win only after the turn starts. Observe `turn/interrupt` within the fixture's bounded wait, without manually releasing the turn. Verify archival, session close and worker exit before return. Parent and unrelated work must still run.
- Show the planner reports a panic and an ordinary failure together by critic. Run `just check` offline.
- Complete the adversarial review and record its findings in the implementation PR. Remove unnecessary complexity or explain which requirement justifies keeping the code. Rerun affected checks after simplification. Resolve all findings before merge.

## Risks and mitigations

An uncapped run may launch every item before the first answer. Use a limit for large or expensive inputs. Cancellation is cooperative. An unresponsive callback or slow session close can delay return. Test downward cancellation during nested group creation to catch missed notifications.

## Dependencies

Reuse the standard library, [session API](../../crates/agent-harness/src/session.rs) and existing fake server. No new runtime or live-provider requirement.

## Open questions

The implementer can choose the internal cancellation mechanism and module layout. The public examples and observable behavior above define the contract.
