# Sprint 0013 intent · Fan-out for Rust workflows

## Seed

> But some sort of controlled iteration (sequential) and some kind of controlled fan-out concept might be nice, right? Or should we just let implementers manage fan-out?

Tyler settled on `cx.fan_out("reviews", reviewers).concurrency(3).until(enough_reviews).run(review)`. Make ordinary orchestration programs easy to write, read and maintain. Keep sequential work, retries and other decisions in Rust.

## Planning lanes

Tyler requested Astra 6.3, Fable 5.2 and explicitly opted into Gemini Neon. Use `agent` with `gpt-6.3-astra`, `claude-fable-5-2` and `gemini-4-neon-low` (the installed Neon alias) for independent drafts and cross-critiques.

## Pyramid index

- **L0** Give Rust callers one way to run independent work concurrently and finish early when they have enough answers.
- **L1**
  - Keep the common call short and return the callback's values directly.
  - Limit concurrency only on request. Check for enough results as work finishes.
  - Cancel within this fan-out, join all workers and preserve session cleanup.
- **L2** See [Context](#context), [Constraints](#constraints), [Success criteria](#success-criteria) and [Open questions](#open-questions).

## Context

- **Recent sprints** — 0010 was abandoned after extra requirements expanded scope. [0011](../SPRINT-0011.md) shipped Scope and a compiled planner. [0012](../SPRINT-0012.md) kept permissions with the caller. Preserve the resolved Selection unchanged.
- **Relevant code** — [Scope](../../../crates/agent-harness/src/workflow.rs) snapshots bindings and shares a workdir. Each structured turn creates a private token and closes its own session. [run_peer_reviews](../../../crates/agent-harness/examples/sprint_plan/main.rs) manages scoped threads, attributed results, panics and failures by hand.
- **Semantic prior art** — The indexed Rust process engine distinguishes bounded event delivery from explicit cancellation. Our [CancelToken](../../../crates/agent-harness/src/turn.rs) already supports waiting and spawn coordination. [Session](../../../crates/agent-harness/src/session.rs) takes a token on turn dispatch.
- **Chapter context** — No chapter link selected. The only chapter is complete.

## Semantic index

Available at `/Users/tyler/Projects/agent-harness-token-cache/semantic-index/README.md` under cache root `/Users/tyler/Projects/agent-harness-token-cache`. Before drafting, read the entrypoint, follow `routes/compare/topics.md` to `sources/agent-harness-rust/streaming-parser-proof.md`, run targeted `rg` and inspect cited `cli-stream/src/process.rs` lines 196–228 and 345–410. Use local harness code to decide implementation.

## Constraints

- Follow AGENTS.md. Both builder options are optional. Default to parallel execution with no built-in cap. Accept IntoIterator including borrowed inputs where possible. Give each invocation its own child Scope and item. Writes to bindings stay local. The working directory stays shared.
- Return Vec<T> for arbitrary callback output, including Vec<Result<T, E>>. The caller decides what counts as success, how to handle errors and how to aggregate. Exhaustive runs join everyone and return in input order.
- The point of until is wall time. Evaluate accumulated results as workers finish. When satisfied, stop dispatching, request cooperative cancellation down this fan-out subtree into agent turns, join all workers and return collected results. Preserve the parent and unrelated work.
- Keep child(name), ordinary Rust loops and lifetime-based cleanup. Capture timing or execution information only where natural. Drop cannot observe an ordinary Err. Defer a dedicated iterator, PromiseLoop and mandatory scope callbacks. Exclude replay, checkpointing, recovery and repeatability guarantees.

## Success criteria

Show the simplest exhaustive and early-stop calls, how a real caller handles failures and how offline checks demonstrate overlap, ordering, bounded dispatch, prompt cancellation and cleanup. Keep the plan proportionate to the API.

## Open questions

Recommend a simple predicate signature and precise result rule for races at early stop. How should nested cancellation reach existing turns? Which changes to the planner example earn their place? Identify genuine trade-offs without reopening settled decisions.
