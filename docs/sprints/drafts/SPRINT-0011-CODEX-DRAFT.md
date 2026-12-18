# Sprint 0011 · A compiled sprint planner with Scope

## Pyramid index

- **L0** — A calling agent uses one foreground Rust process to turn saved, competing Sprint 0010 drafts and a stakeholder decision into an inspected, explicitly approved Markdown file.
- **L1** — Fresh critics review their peers. An editor surfaces consequential disagreements. The caller answers once, inspects the synthesized candidate, then controls publication.
- **L2** — Phases 1–3 define the inputs and turn boundaries. Phase 4 defines the approval contract. The definition of done distinguishes deterministic checks from live proof.

## Use cases

A coding agent starts the planner with a saved intent, author-labelled Markdown drafts, configured routes and a new destination. It receives a batch of interview questions on stdout and answers through stdin. For the Sprint 0010 replay, the consequential question is how many local-review and live-search routes must qualify. The answer should tell an implementer both what to build and what evidence will count.

At approval, the caller can open the candidate while the planner is still running. Approval publishes that file. Decline or closed stdin leaves the candidate available for inspection. A caller that loses the process can start a fresh run.

## Architecture and phased tasks

1. **Package the replay and entry point.** Add a compiled Cargo example under `crates/agent-harness/examples/sprint_plan/`, with a thin `main.rs` and planner-specific modules alongside it. Copy the original Sprint 0010 intent and saved Markdown drafts from `c9143c0` into a fixture directory. Record source paths, revision and author mapping. Exclude prior critiques, interview answers, merge notes and the final plan from turn inputs. Use a caller-supplied destination so replay can run in a temporary project without allocating a sprint number.

2. **Implement Scope and peer critique.** Export a small `workflow::Scope` through `crates/agent-harness/src/lib.rs`. Support named context, isolated child additions and typed structured turns. Follow the public consumer pattern in `consumers/downstream`, using `fresh_selection`, `Store::start`, `MODE_PLAN` and the schema-validated turn path. Keep lane scheduling and planner response types in the example. Seed the root brief from the intent. For each saved author, create a child containing the brief and every other author’s draft. Bind critic identity before launch, start a fresh session and verify one review per expected peer ID. Join every lane and identify any failed critic before proceeding. Use a clean turn workdir so repository browsing cannot disclose withheld material.

3. **Interview and synthesize.** After critique, add all drafts and attributed reviews to the editor scope. Request a typed briefing and up to four questions. Flush one JSONL `questions` record, accept exactly the requested answer IDs, permit empty strings and skip the exchange for zero questions. Start a fresh editor session with the question-answer pairs. Render its typed synthesis once into Markdown with ordered tasks, observable acceptance criteria and brief merge notes tracing consequential choices to the reviewer, target and stakeholder answer.

4. **Gate one publication.** Persist the rendered candidate at a unique path on the destination filesystem. Flush an `approval` record containing both paths. Accept only an object with one boolean `approved` field. On `true`, verify the candidate still matches the offered bytes and publish with an atomic no-overwrite operation. A collision or changed candidate preserves the existing destination and reports an error. Emit a final JSONL result, reserving stderr for progress, debug output and diagnostics. Use exit codes 0 for publication, 2 for decline and 1 for errors.

## Definition of done

- **Deterministic checks** inspect each rendered critic prompt for the inherited brief, complete peer set and absence of self-draft or sibling reviews. Cover duplicate or missing targets, malformed replies, answer-key mismatch, approval EOF, decline, changed candidate and destination collision.
- **Live proof** runs the compiled example from a calling agent using the materialized fixture and real harness turns. Record actual routes and reviewer-target pairs. Have the caller supply a concrete route-count decision, open the candidate before approval and cite the task and acceptance criterion that embody that decision. Verify byte equality after publication. Preserve the interaction transcript separately from fixture-test results.

## Dependencies, risks and decisions

Execution needs access to `c9143c0` for fixture capture and authenticated structured-output routes for live proof. Planning-lane model selections impose no runtime requirement. A valid schema can still contain a vague synthesis, so caller inspection must check the decision’s practical effect.

The implementation interview should settle which configured routes must participate in live qualification and whether approval EOF should report decline or error. Candidate retention applies either way. The historical route-count question belongs in the replay interview. Live drafting, research, chapter matching, ledgers, full packets and workflow recovery services remain future work.
