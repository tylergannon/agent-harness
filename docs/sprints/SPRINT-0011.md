# Sprint 0011 · A compiled sprint planner with Scope

## Pyramid index

- **L0** Give Rust programs a small workflow API and show how to use it in a complete, readable sprint planner.
- **L1** The example starts with saved drafts, runs peer reviews in the caller’s project, asks the caller one batch of questions, and publishes the exact sprint file the caller approves.
- **L2** [Workflow API](#workflow-api) describes the library. [Planner example](#planner-example) describes its consumer. [Trying it in practice](#trying-it-in-practice) describes how to use it on real work.

## Workflow API

Start with the critic loop in the [original proposal](../../ephemeral/sprint-planner-proposal/sprint_plan.rs). A workflow author should be able to take a child scope, bind the peers’ drafts, and ask the model for a typed review in a few lines of ordinary Rust.

Expose named Serde bindings, child scopes, deterministic prompt rendering, and a typed model turn in the harness’s Unix workflow module. A child inherits the parent’s bindings when created. Changes in the child stay local. Derive the response schema from the Rust type with Schemars, use the existing harness to run and validate a fresh turn in the supplied worktree with the caller’s resolved `Selection`, and decode the result. Close the session on success or failure. Reuse the harness’s [session](../../crates/agent-harness/src/session.rs) and [schema](../../crates/agent-harness/src/turn.rs) APIs.

Keep public API additions tied to calls the example actually makes. The example owns its prompts, route choices, parallelism, caller exchange, and file handling.

## Planner example

Deliver a Cargo example under `crates/agent-harness/examples/sprint_plan/` that a caller can point at another project.

Reuse and simplify the peer review loop, batched interview, and candidate publication code from the [previous implementation](https://github.com/tylergannon/agent-harness/pull/11).

1. Read the supplied intent and author-labelled Markdown drafts. Validate them and resolve the participating routes using existing harness configuration. Critics and the editor inherit role access, then global access, then `full`. Use the caller’s project directory directly as the model workdir.
2. Put the intent in the root scope. Run Claude and Codex peer reviews in parallel, with an optional third critic when a Gemini draft participates. Bind just the other authors’ drafts in each critic’s child scope. Check that each review covers its assigned peers and attribute it to the critic that ran.
3. Give the editor the drafts and reviews. It returns a briefing and up to four questions. Send the whole batch to the caller and match replies by question ID. Skip the exchange when the batch is empty. Use a fresh editor turn to synthesize the sprint from this material and the caller’s answers.
4. Render a candidate the caller can open while the planner waits. On explicit approval, publish the exact offered bytes to a new destination. If the candidate changes or the destination exists, preserve both paths and report the problem. Decline or interrupted approval leaves the candidate available. Use the existing [JSONL exchange](../../ephemeral/sprint-planner-proposal/README.md#caller-exchange) on stdin and stdout, with progress on stderr.

## Trying it in practice

Run the example by hand with real models and saved drafts. Answer its questions, inspect the candidate, and check that approval publishes the file you reviewed. Test access resolution with local configuration fixtures. Leave the historical replay and repository copier out of this implementation.
