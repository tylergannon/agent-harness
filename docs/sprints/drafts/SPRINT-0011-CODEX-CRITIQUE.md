# Sprint 0011 · Saved-draft sprint planner with Scope

Build one foreground Rust example that takes an intent, saved Markdown drafts keyed by author, and an explicit destination. A calling agent must be able to answer one interview batch, inspect the resulting Markdown on disk, and approve those exact bytes for publication. Sprint 0010 supplies the replay inputs. This document plans later implementation. No files were changed or models run.

## Claude’s draft

Keep Claude’s public-consumer perspective, fresh session per turn, and paired live runs with different stakeholder answers. The latter supplies evidence that the interview affects implementation tasks and acceptance criteria. Bringing schema compatibility forward is also sound, but qualifying every provider before the first end-to-end run makes optional routes a critical dependency. Start with one representative typed review through the real turn API. [Session implementation](crates/agent-harness/src/session.rs:1262)

Drop the proposed task and acceptance heading check. The saved Codex draft at `c9143c0` uses `Implementation Plan` and `Definition of Done`. Validate unique author IDs and nonblank Markdown while preserving the original text. Claude’s fixture filename test also proves too little. Inspect the actual critic prompts and their working directories. Finally, `hard_link(candidate, destination)` can fail across filesystems, and linking a mutable candidate would publish edits made after inspection. Stage beside the destination and verify the reviewed content at approval.

## Gemini’s draft

Keep Gemini’s thin `agent-cli` example over a callable planner module. It gives a future subcommand the same entry point without adding Claude’s workspace package. The existing foreground worker drains stdin for cancellation, so the example should own caller I/O and invoke harness sessions directly. Also keep Gemini’s use of persisted `run.json` prompts to verify what each critic received. [Worker stdin handling](crates/agent-cli/src/worker.rs:86) · [Session records](crates/agent-harness/src/session.rs:1306)

Gemini identifies working-directory leakage, but putting only the historical answers elsewhere still leaves the critic’s own saved draft discoverable if it runs in the fixture tree. Give turns a clean working directory and supply documents through Scope. Drop the parallel `"ok"` preflight, generic thread map, and `create_new` copy fallback. The first real review exercises the route, sequential critics satisfy the prototype, and a failed copy could expose a partial destination. Gemini’s scripted answer mutation and single live run prove different things. Keep both kinds of evidence and strengthen the live comparison.

## Implementation sequence and acceptance

1. **Materialize the inputs and prove one critic.** Copy `SPRINT-0010-INTENT.md` and the three `*-DRAFT.md` files from `c9143c0`, recording their source revision. Add a minimal `agent_harness::workflow::Scope`. Bind the brief on the root and peer Markdown in a critic’s child. Run a fresh plan-mode session with `run_turn_with_schema`, validate and decode its review, and close the session on success or error. Require exactly one review per expected peer author. [Proposed critic flow](ephemeral/sprint-planner-proposal/sprint_plan.rs:75) · [Schema parser](crates/agent-harness/src/turn.rs:215)

2. **Complete the foreground exchange.** Run each critic before binding the complete draft and review sets for the interview. Emit one flushed JSONL question batch with unique IDs, validate the returned answer keys, and pass both questions and answers to a fresh editor. Render its typed sprint once. Keep role prompts, Markdown rendering, and file handling in the planner module. Route progress and debug output to stderr.

3. **Gate publication.** Emit the persistent candidate path and destination in the approval request. Retain the rendered bytes. On explicit `true`, verify the candidate still matches and atomically publish those bytes from private same-filesystem staging with no overwrite. Decline, EOF, malformed approval, changed candidate, and destination collision preserve the candidate. Return a JSONL result identifying the outcome.

4. **Demonstrate the result.** Use the downstream fake-server pattern to inspect peer markers, reject missing or duplicate reviews, check JSONL framing, and exercise approval failures and byte equality. For live proof, hold fixtures and routes fixed across two runs. Give different local-review and live-search count answers, quote the resulting task and acceptance clauses, and have the calling agent read one candidate before approving it. Compare its digest with the published file. Report live observations separately from deterministic checks. [Downstream session tests](consumers/downstream/tests/sessions.rs)

## Stakeholder decision

Confirm whether live sign-off requires distinct provider families or whether independently scoped critics on available routes suffice. The three authors selected for this planning exercise establish the replay material. The route counts *inside Sprint 0010* belong to the prototype’s caller interview. Entrypoint placement, exit codes, and staging location can remain engineering decisions.
