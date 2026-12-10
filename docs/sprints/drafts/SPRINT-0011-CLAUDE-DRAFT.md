# Sprint 0011 draft · Saved-draft sprint planner on `Scope`

Plan mode asked for a plan file and `ExitPlanMode`, but this session has only read-only tools, so this document is the plan. Nothing was written or run.

## Overview

Build one foreground Rust program that replays the Sprint 0010 intent and saved Markdown drafts through real peer critique, a batched caller interview, a fresh editor synthesis and an approval-gated publish of one file. The library gains a small `workflow` module; everything sprint-specific stays in the command.

## Use cases

1. **Calling agent plans from saved drafts.** It runs the binary, relays one question batch, reads the candidate file, and sends `{"approved":true}`. The reviewed file appears at a new destination.
2. **Decline or disconnect.** `{"approved":false}` or EOF at approval leaves the candidate in `tmp/sprint-plan-*/` and nothing at the destination.
3. **An answer steers the plan.** Different answers to the open 0010 question (how many local-review and live-search routes are required) produce different tasks and acceptance criteria.
4. **Lost process.** Rerun from the start; there is no resume state.

## Architecture

- **Library: `agent_harness::workflow`** (unix-only, like `session`).
  - `Scope::new`, `child` and `set` hold named Serde values in insertion order. Child writes stay local, and visible values render deterministically into a prompt preamble.
  - `run_prompt` and `run_structured::<T>` run one fresh turn each via `Store::start` → `OpenSession::run_turn` → `Store::close` (`session.rs:507`, `:1236`, `:844`). The route is a resolved `Selection` with `mode = "plan"` and the project workdir.
  - `run_structured` derives the schema with Schemars, passes it through the existing `OutputSchema` validation (`turn.rs:208`), then decodes the same type with Serde.
  - `exchange` and `ask_all` are generic over `BufRead`/`Write` for tests, with thin stdin/stdout wrappers. They handle one outstanding request, require exact answer keys, and treat EOF or malformed input as an error.
  - `--debug` traces scope name, value and result to stderr.
- **Command: new workspace member `consumers/sprint-planner`** (lib plus bin `sprint-plan-replay`).
  - It uses only the public API, as `consumers/downstream` does, so the sprint also proves the library surface.
  - The lib exposes `plan(args, io) -> Outcome`. A later `agent sprint-plan` can call or absorb it without touching the hand-rolled flag parser in `agent-cli` (`main.rs:90`) now.
- **Flow:** preflight routes in parallel → load intent and drafts → `critique_peers` → `INTERVIEW` → `ask_all` → `MERGE` → render → write candidate → approval exchange → publish.
- **Saved-draft deviation from the sketch:** a draft is a Markdown body keyed by lane ID, checked for non-blank content with task and acceptance headings. `Review`, `Interview` and `Sprint` stay typed.
- **Publish:** `fs::hard_link(candidate, destination)` then remove the candidate. This fails if the destination exists and moves the reviewed bytes unchanged. `--output FILE` is required and must not exist. There is no ID allocation or ledger.
- **Protocol:** JSONL on stdout, answers on stdin, progress on stderr. Exit 0 published, 2 declined, 1 error. EOF at approval exits 1 and names the retained candidate on stderr.

## Phases, files and tasks

**Phase 1 — workflow primitives**
- `crates/agent-harness/src/workflow.rs`, `lib.rs`, `Cargo.toml` (add `schemars`).
- Unit tests cover scope inheritance and isolation, prompt rendering order, exchange framing, EOF, and missing or extra answer keys.
- Run a schema spike first: confirm a Schemars-derived schema for `Review` passes `OutputSchema::parse` and each provider's structured-output path.

**Phase 2 — fixtures**
- `consumers/sprint-planner/fixtures/sprint-0010/{intent.md,drafts/<lane>.md,PROVENANCE.md}`, copied from `c9143c0:docs/sprints/drafts`.
- Exclude the prior answers, critiques, merge notes and final plan. A test asserts none of those filenames exist in the fixture tree.

**Phase 3 — command**
- `consumers/sprint-planner/src/{lib.rs,main.rs,prompts.rs,render.rs}`, plus the root `Cargo.toml` member entry.
- Contents: roles (Claude and Codex, plus `--gemini`, plus an editor), the scoped-thread `parallel` map, `critique_peers` with `require_one_per`, `Interview::ask_caller` (at most four questions, empty skips), `render_sprint`, `write_candidate`, `publish`.

**Phase 4 — hermetic tests**
- `consumers/sprint-planner/tests/replay.rs`, using the fake-Codex-program pattern from `consumers/downstream/tests/sessions.rs:44-70`.
- Critic prompts contain only peers' drafts (a marker string per draft).
- A review with a wrong or duplicate author is rejected.
- Approve publishes identical bytes; decline and EOF leave the candidate and no destination; an existing destination fails.
- Exit codes and stdout purity (JSONL only).

**Phase 5 — live observation**
- A calling agent drives two live runs with opposite answers to the route-count question and reads the candidate before approving one.
- Record the commands, routes and the task and acceptance differences in `docs/sprints/` notes, labelled *live*; label Phase 4 results *fixture*.

## Definition of done

- `cargo test --workspace` and clippy pass with the existing lints (no `unwrap`, no `unsafe`).
- Fixture tests prove peer-only critic scopes, typed review validation, the batched interview, and the approve, decline, EOF and collision behaviours.
- One live run publishes a file byte-identical to the inspected candidate.
- Two live runs show an answer changing actual tasks and acceptance criteria.
- The report separates live observations from fixture checks.
- No state service, replay engine, event system, ledger writes or `agent-cli` changes.

## Risks

- **Schema compatibility.** Schemars output may use `$defs`, `$ref` or optional fields that a provider's structured mode rejects. The Phase 1 spike mitigates this; fall back to flat types with all fields required.
- **Plan-mode turns may not be read-only on every route.** Verify per provider in preflight notes.
- **Session litter.** Each fresh turn creates state, so close it after every turn, including failures.
- **Fixture tests prove plumbing only.** A fake editor that echoes answers says nothing about steering, so only the live runs count as evidence for use case 3.
- **Parallel lanes share one `Store`.** Confirm concurrent `start` is safe; otherwise use one store root per lane.

## Dependencies

- New crate: `schemars`. `anyhow`, `tempfile`, `serde_json` and `jsonschema` are already in the workspace.
- Read access to `c9143c0` once, during Phase 2.
- Configured Claude, Codex and Gemini routes for the live runs.

## Decisions

Made here:
- Markdown drafts rather than typed ones.
- Hard-link publish.
- No ID allocation.
- Start-over only.
- Command lives outside `agent-cli`.

For the interview:
1. Should the command live in `consumers/sprint-planner` (recommended) or as a hidden `agent sprint-plan` subcommand now?
2. Should the destination be an explicit `--output` (recommended), or `next_sprint_id` under `docs/sprints/`? The second risks colliding with the reserved 0010.
3. Should EOF at approval exit 1 (recommended) or exit 2 with a `declined` result line?
4. Is Gemini required for the live proof, or are two lanes sufficient with the third optional?
5. Which route serves as editor, and where does the session state directory live (the default `agent` state, or a per-run temp directory)?
