# Sprint 0011 · A compiled sprint planner with Scope

## Pyramid index

- **L0** A coding agent runs one Rust process, answers its planning questions, inspects a candidate, and decides whether that exact sprint file gets published.
- **L1** Start with the saved Sprint 0010 drafts. Give each live critic the shared brief and its peers’ drafts through a child Scope. Synthesize after the caller answers.
- **L2** [Workflow and ownership](#workflow-and-ownership) defines the Rust boundaries. [Implementation plan](#implementation-plan) orders the work. [Definition of done](#definition-of-done) specifies what someone must observe.

## Overview and use cases

The [proposed command](../../ephemeral/sprint-planner-proposal/sprint_plan.rs) describes a complete replacement for the planning skill. This sprint exercises its distinctive parts in a small compiled consumer. The caller supplies an intent, author-labelled Markdown drafts, and a destination. It can answer several questions at once, inspect the resulting document in another tool while the process waits, and accept or decline it. A fresh invocation starts from the saved inputs.

The first fixture is Sprint 0010. Its drafts differ on what counts as sufficient proof for local Git review and live search. That gives the interview a real job. A reader should be able to point to a stakeholder answer, a task that implements it, and a completion criterion that tests it.

## Workflow and ownership

| Owner | Responsibility |
| --- | --- |
| Rust harness | Expose a small Unix workflow module with named Scope bindings, child scopes, deterministic prompt rendering and a typed model turn. A child inherits its parent's visible bindings at creation. Child writes stay local. Use existing selection, session, validation and close behavior. |
| Compiled planner | Own lane-to-route mapping, prompts, response types, review validation, interview, Markdown rendering and the single-file publish decision. Ordinary Rust controls ordering and failures. |
| Coding-agent caller | Launch once, keep stdin open, answer a question batch, inspect the file named by the later approval request, relay an explicit boolean and consume the final result. |

For two enabled authors the useful path costs four model turns: two reviews, one interview and one synthesis. A third critic adds one turn. Keep model turns fresh. The root begins with the brief. Each critic child gets the other enabled authors’ original Markdown and returns one review per target. Attribute the critic from the lane that ran. Reject missing, duplicate or unknown target IDs. Only after every critic succeeds does the parent add the full draft and review sets for the editor. The editor produces a typed interview, then a fresh turn receives the briefing, questions and answers to synthesize ordered tasks, affected files and observable acceptance checks.

## Implementation plan

1. **Start with a downstream consumer and a representative critic.** Add a Cargo example under `crates/agent-harness/examples/sprint_plan/`. Copy the historical intent and original drafts from `c9143c098f1514afcd9cda240cefea53e790f9f8:docs/sprints/drafts/` into a small fixture with provenance. Accept nonblank Markdown and unique author IDs, preserving original text and headings. Resolve the participating routes through the existing harness configuration. Run models in a scratch project with the relevant source available for inspection. Keep the historical final plan, answer material, drafts and harness state outside the turn workdir. Supply drafts through Scope. Record the submitted prompts and check any observed file reads in the live run. Scope controls prompt inputs. The scratch layout avoids putting answer material in the normal research path.
2. **Exercise the real typed turn path.** Add `workflow` to `crates/agent-harness/src/lib.rs` and a focused module beside `session.rs`. Serialize named inputs with Serde. Derive schemas from the same Rust response types with Schemars, compile an `OutputSchema`, start a fresh plan-mode session, call `run_turn_with_schema`, then decode the validated result. Close each owned session on success and failure using the existing lifecycle. Surface a lane-specific error and finish joining any started workers before exiting. Check an actual nested review schema early. Emit ordinary progress and optional scope assignments and results to stderr.
3. **Finish the foreground exchange.** Reuse the [proposal's JSONL messages](../../ephemeral/sprint-planner-proposal/README.md#caller-exchange). A nonempty interview emits one flushed line containing the briefing and up to four questions with stable IDs. One reply must contain exactly those IDs. Blank answers are valid. An empty interview skips this exchange. Produce a persistent candidate on the destination filesystem and flush an approval request naming both paths. The caller owns the time between request and reply. Keep stdin with the planner for the life of the process.
4. **Publish once.** A strictly typed true approval publishes the offered bytes to a previously absent destination using a same-filesystem no-overwrite operation on a fully written private staging file containing the reviewed bytes. Remove the public candidate after publication. Retain the bytes rendered for inspection and handle an edited candidate or destination collision without overwriting either path. False returns a declined result and exit 2. EOF or malformed input at approval exits 1 and reports the retained candidate on stderr. Success emits the published result and exits 0. The prototype writes one canonical output. Additional sprint artifacts and ledgers belong to the full command.
5. **Exercise the whole flow offline, then live.** Drive the compiled process through real pipes. Reuse the [fake app-server](../../crates/fake-app-server/src/lib.rs) or the downstream subprocess fixture and the public harness. Capture submitted prompts or actual turn requests. Run the live proof from a coding-agent chat with ordinary harness routes. Record the candidate content before approval and compare it with the published file.

## Files summary and dependencies

The harness module and its unit tests own scope and typed turns. Planner-specific stages, caller exchange, and rendering live with the example. Focused process tests and the 0010 fixture exercise the public boundary. Update the harness manifest and lockfile for Schemars. Existing references include the [turn API](../../crates/agent-harness/src/session.rs), [schema validation](../../crates/agent-harness/src/turn.rs), and [downstream tests](../../consumers/downstream/tests/sessions.rs). Live proof requires authenticated critic and editor routes. Routine tests use local fixtures.

## Definition of done

- At the turn boundary, each critic receives the same brief and exactly the expected peer markers. Parallel completion order preserves attribution. An invalid review stops the workflow before interview or publication.
- A scripted caller verifies batched questions, empty interviews, exact answer IDs, JSONL-only stdout, approval/decline/EOF, and no overwrite after a collision. A caller can open the candidate while the process waits. Approved bytes match the bytes read. Decline and interrupted approval leave the candidate available.
- A coding agent drives a live replay. Supply a deliberate route-count answer that differs from the historical recommendation. Quote that answer, the resulting implementation task, and the corresponding acceptance clause. The plan must remain internally consistent. Record the actual routes, the peer assignments, the inspected candidate and the published-byte check. For a contrasting answer, reuse the same captured drafts, reviews and questions in a second fresh synthesis. Compare the resulting task and acceptance wording. This needs one additional live turn and no new workflow feature. A canned model response qualifies only the plumbing.
- Run pinned formatting, strict workspace Clippy and locked workspace tests. Keep live evidence distinct from deterministic fixture results.

## Risks and scope

Model output can meet a schema while overlooking the stakeholder's decision. The live read-through is the check for that failure. A critic working in a checkout full of historical artifacts could read the answer key. Prepare the model workdir separately from the fixture archive. An ordinary replacing rename could destroy an existing file. Exercise the collision at the actual publish step.

Live draft generation, orientation and research automation, chapter selection, ledger updates, UI, and workflow recovery remain future work. The existing harness continues to own its native session records. This planning sprint authorizes a document for review. Implementation is a separate decision.

## Open questions for approval

The proposed entry point is a Cargo example. The proposed live qualification uses Claude and Codex as peer critics, with either route as editor. A Gemini critic can be included with a third saved draft. The planning interview offered the standalone binary and product subcommand as other entry points, and all three live critics as the wider qualification target. These two choices are awaiting stakeholder confirmation.
