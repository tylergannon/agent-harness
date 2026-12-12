# Sprint 0013 · Cross-Critique (Gemini)

Both drafts converge on the right core shape: `Scope::fan_out(name, items)` using `std::thread::scope` for borrowed inputs, uncapped parallel dispatch by default, `concurrency(0)` rejected, `FnMut(&[T]) -> bool` evaluated on the coordinator in completion order, and replacing only `run_peer_reviews` in `examples/sprint_plan/main.rs`. Their real differences are in nested cancellation, early-stop result semantics, and edge-case rigor.

## Codex Draft

- **Strengths:** Strongest concurrency design. Adding weak-linked child tokens to `CancelToken` in `src/turn.rs` gives immediate, race-free nested cancellation while preserving `unless_cancelled` and avoiding polling. Freezing the exact slice that satisfied `until` (discarding late/cancelled deliveries after join) gives callers predictable results without cancelled-turn `Err` noise. Thorough edge-case coverage: empty input, predicate panics, panics during late drain, and preserving resolved `Selection`.
- **Gaps:** Keeps all fan-out code inside `src/workflow.rs` (already 499 lines) instead of a submodule. Does not explicitly verify type inference for inline `.until(...)` closures or mention `just install-dev` from `AGENTS.md`.
- **Ordering, Risk, Feasibility, DoD:** Clean 1→2→3 ordering, low risk, high feasibility. DoD is strong on barriers, registration races, and fake app-server `Start::Hold` interrupt/archive checks, but omits an explicit borrowed-input compile test.

## Claude Draft

- **Strengths:** Clearest structure and module boundary (`src/workflow/fan_out.rs`). Smartly puts type-inference verification for `.until(...)` first in step 2, and includes `just install-dev` in DoD. Explicit DoD items for borrowed inputs and nested fan-out cancellation.
- **Gaps:** Polling the parent token via `recv_timeout(25ms)` in the coordinator is a workaround—it adds wakeups/latency and doesn't propagate immediately during dispatch. Keeping *every* started worker's return value on early stop leaks cancelled-turn `Err`s into the returned `Vec<T>` and makes length/contents depend on join timing. Omits empty-input behavior, predicate-panic handling, and explicit `Selection` preservation.
- **Ordering, Risk, Feasibility, DoD:** Good ordering and high feasibility. DoD is well-scoped, though missing registration-race and predicate-panic checks.

## Recommendation (Simplest Strong Solution)

1. **Architecture:** Use Codex's weak-linked child `CancelToken` (~30 lines in `src/turn.rs`, no polling) and Codex's early-stop rule (return the exact slice that triggered `until`; exhaustive runs return all items in input order).
2. **Structure & Implementation:** Use Claude's `src/workflow/fan_out.rs` split and early inference check for `.until(...)`. Handle both worker and predicate panics by cancelling, joining, and resuming unwind.
3. **DoD:** Merge both offline test lists—overlap, reverse-order restoration, bounded dispatch, borrowed inputs, fake app-server `turn/interrupt` + archive + parent continuation, nested cancellation, registration races, and panic cleanup—followed by `just check` and `just install-dev` after merge.
