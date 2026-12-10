# Sprint 0011 intent · A compiled sprint planner with Scope

## Seed

Plan the smallest useful implementation of the [proposed sprint planner](../../../ephemeral/sprint-planner-proposal/README.md). Use Scope directly. A critic inherits the brief, adds the other authors’ drafts in its own child scope, and returns its review. The stakeholder wants a plan in this proposal worktree. Execution requires a later request.

## Pyramid index

- L0 · Prove a coding agent can use one foreground Rust workflow to turn actual competing drafts and a stakeholder decision into an approved sprint file.
- L1 · Use real peer critique, typed interviews and synthesis, and one approval-gated file write.
- L2 · See the source material, proof and scope below.

## Orientation and lanes

- The Rust library already resolves providers, starts plan-mode turns and validates a supplied JSON schema. Read crates/agent-harness/src/{lib,session,turn}.rs and consumers/downstream. The proposed API and protocol live in ephemeral/sprint-planner-proposal/{sprint_plan.rs,README.md}.
- Sprints 0007–0009 finished retained Pi, release qualification and workspace-aware prompts. Chapter 0001 is done. This is a standalone sprint.
- Sprint 0010 is reserved in the adjacent checkout at c9143c0. Its real intent, Markdown drafts, critiques and merge notes sit in docs/sprints/drafts at that revision. Use intent and saved drafts as replay inputs, withhold previous answers and final plan from model turns. Materialize fixtures so execution is independent of that other checkout. Known open question concerns the required count of local review and live-search routes.
- Planning uses three independent authors and three peer reviews through agent in this checkout. The user selected Claude Fable 5.2 and Codex Astra 6.2 and explicitly included Gemini. Use the established Gemini 4 Carbon High route. The invoking chat handles interview and synthesis. These planning assignments do not set model requirements for the future planner.
- The primary evidence is local. No cache provisioning or index research is needed for this sprint.

## Outcome and boundaries

Use ordinary Rust and the real harness turn path. Give fresh critics only peer inputs in their prompt scopes. Follow with a batched caller interview and a fresh editor synthesis. Approve the candidate with one explicit boolean; an approved result publishes exactly the reviewed file at a new destination. Decline or EOF at approval leaves the candidate available. Questions and results use JSONL on stdout, answers use stdin, and progress and optional debug details go to stderr. A lost process can start over. Test an answer which changes actual tasks and acceptance criteria, inspect the candidate from a calling agent before approval, and distinguish live observations from fixture checks.

Default to the saved-draft prototype and a single output file. Evaluate how to place the example and helpers so the same code could later serve the full command. Live original drafting, automatic research, optional chapter matching, full sprint packets and ledgers are later product work unless an unavoidable dependency emerges. No workflow state service, replay engine, generalized event system or UI. Identify consequential remaining choices for the interview.
