# CHAPTER-0002 · The headless Zig harness

Chapter `CHAPTER-0002` · Status **active**

Build a Zig library for running coding agents and composing them into workflows. A script can ask one agent to inspect a project, get a JSON answer and continue the same conversation tomorrow. A Zig program can send different drafts to several critics, collect typed reviews in parallel and ask an editor to reconcile them. Deliver the public session and workflow APIs, the `agent` CLI, five provider routes including embedded Pi, and a compiled sprint planner that uses the library.

## Pyramid Index

| L0 | Run one retained conversation or coordinate many agents from ordinary Zig code. |
| --- | --- |
| L1 · Workflow authors | L2 · [Workflow API](#workflow-api) and [Compiled sprint planner](#compiled-sprint-planner) |
| L1 · Scripts and embedders | L2 · [Configuration and CLI](#configuration-and-cli) and [Session API](#session-api) |
| L1 · Provider capabilities | L2 · [Five routes](#five-routes) and [Embedded Pi](#embedded-pi) |
| L1 · Zig design | L2 · [Ownership and concurrency](#ownership-and-concurrency) |
| L1 · Delivery | L2 · [Sprint horizon](#sprint-horizon) and [Chapter acceptance](#chapter-acceptance) |

## Workflow API

A workflow author writes loops, decisions and retries in Zig. The library supplies the operations that need to understand prompts, model turns and cancellation. The [Rust workflow API](../rust-index/sources/workflow.md) illustrates the behavior. Choose Zig signatures around the lifetimes of the inputs and results.

- **Scopes and bindings.** Start with a project directory and session store. Bind named values and render them deterministically with the prompt. A named child inherits a snapshot. Its changes stay local, even though siblings share the filesystem. Allow an author to trace which scope ran which turn.
- **Typed turns.** Let an author request a Zig value such as a review containing findings and suggested changes. Derive the response schema from the supported result type, run a fresh turn with the caller’s resolved settings, validate the answer and decode it. Close the session on every exit and preserve both the primary error and any cleanup failure.
- **Parallel work.** Fan out over items with one child scope per callback. Return ordinary values, including failures the caller wants to count or retry. A caller can collect every result, cap active callbacks, or supply a stopping predicate. Refill available slots as work finishes.
- **Early completion.** Evaluate the predicate after each accepted result, before dispatching more work. On a match, keep exactly the results the predicate saw. Stop dispatch, cancel nested work in that group, discard late results and join all workers. Leave the parent and unrelated groups usable. If the input runs out first, return everything collected.

## Compiled sprint planner

Ship a [standalone example](../rust-index/sources/planner.md) a coding agent can drive from an existing chat. Give it a project, intent, saved Claude and Codex drafts, an optional Gemini draft and a destination. Each critic sees the intent and only the other authors’ drafts. Run the reviews in parallel, verify coverage of every assigned peer and report all failures by critic before involving the editor.

The editor sees the drafts and reviews. It may ask up to four questions in one JSONL exchange over stdin and stdout. Match answers by ID and skip an empty interview. A fresh editor turn produces a typed plan with tasks and acceptance checks. Stage readable Markdown for inspection. Publish exactly the approved bytes to a new destination. Decline or interruption leaves the candidate available. Refuse a changed candidate or an existing destination.

Keep prompts, role choices, interview, rendering and publication in the example. Approval controls publication. The caller separately chooses each agent’s access before work begins.

## Configuration and CLI

Use the existing [home configuration](../rust-index/sources/configuration.md). Create private defaults without overwriting a file, validate settings and explain the selected provider, transport, model, effort, access and their sources without dispatch. Support roles, caller and provider defaults, model aliases and versions, native IDs, Pi router profiles and literal native arguments where supported.

For new sessions resolve [access](../../AGENTS.md#agent-access) from explicit choice, role, configuration, then full. A role may narrow tools with an allow or deny list. Reject unsupported combinations before launch. Preserve the resolved choice through reviews and structured turns. On resume or fork, apply explicit access for that invocation only. Otherwise leave the provider’s permissions and tools intact.

The [CLI](../rust-index/sources/cli.md) uses the public library. Accept a project, independent state directory, prompt, timeout and optional JSON Schema. Print the answer on stdout and diagnostics, session ID and usable continuation command on stderr. Support resume, fork, close and file-based live steering. Handle signals, deadlines and loss of the invoking process.

## Session API

An embedder can start, resume, fork or close a [session](../rust-index/sources/sessions.md), observe incremental text and tool events, steer a live turn and request cancellation. Report whether a steer landed. Return the final turn outcome separately from progress, with native identity and provider-reported usage and cost when available. Distinguish an invalid schema, a completed but invalid answer, a definite failure and an uncertain outcome.

Give retained state one owner. Store private run and event records, checkpoint intent before dispatch and persist the outcome before allowing continuation. After a disconnect, reconcile with the native conversation or expose the uncertainty. Never replay an unresolved assignment. Tell the caller separately whether it can resume and whether close confirmed release.

## Five routes

All five support start, continuation and close. Keep [provider differences](../rust-index/topics.md#choose-among-five-routes) visible through both interfaces.

| Route | Caller-visible contract |
| --- | --- |
| Codex CLI | Direct JSONL execution, retained thread and rollout archival. Full, workspace or read-only access. No fork or live steer. |
| Codex app-server | Share a daemon, isolate threads, fork, steer and [recover interrupted connections](../rust-index/sources/app-server-recovery.md). Support all three access levels. Closing an owned thread leaves other clients running. |
| Claude Code | Preserve native login and expose user settings, built-in tool filters, nested tool progress, fork and live input. Full or read-only access. |
| Antigravity | Run `agy` with full access. Steer by interrupting and continuing the same conversation. No headless fork. |
| Pi | Run in process with full or read-only access, tool filters, independent forks and steering receipts on consumption. |

## Embedded Pi

Own the [model and tool loop](../rust-index/sources/pi-loop.md) in the Zig process. Discover Diffusion capabilities or use a custom Chat Completions router. Stream text, reasoning and tool arguments across fragmented responses. Scope credentials to the intended endpoint. A turn may need several model requests after tool results arrive.

Support [workspace tools](../rust-index/sources/pi-tools.md) for reading text and images, listing, search, exact edits, writes and shell commands. Intersect the active registry with access and role restrictions. Load project instructions and local skill metadata, read skill bodies on demand and preserve captured context on resume. Retain [branch history](../rust-index/sources/pi-history.md), compact older context and record tool effects so recovery cannot repeat a completed mutation.

## Ownership and concurrency

Develop on Bob with [Zig 0.17.1](../../zig/.zigversion). Follow the [three promises](../../zig/README.md#three-promises). Allocate by lifetime, communicate by value and join before returning. A retained event or review must own its bytes after the producer reuses its buffer. Bound queued bytes and define what a slow reader observes. Keep worker management inside the library.

[Andrew Kelley’s example 7](https://codeberg.org/andrewrk/async-io-examples/src/commit/3b2e8ec165172e9115ee23383481df7d3caf0ff5/example7.zig#L6-L23) shows why cancellation still needs result cleanup. A late worker may return allocated bytes. Give each result one owner who transfers or frees it exactly once.

## Sprint horizon

- Establish the public session API and CLI with a working native route and existing configuration.
- Exercise typed workflows and the planner early, then extend them across providers and cancellation paths.
- Complete the five routes, retained state, steering, recovery and the embedded Pi runtime.
- Qualify the Zig library and executable independently with their own installation, checks and release artifacts.

## Chapter acceptance

| Demonstration | Evidence required |
| --- | --- |
| Run a real project | Use the Zig CLI to start, resume and close on each route. Verify native identity, access and supported branches and steering. Show rejected settings cause no dispatch. |
| Embed the library | From a separate Zig project, observe Pi using a tool, steer it and obtain the final result. Interrupt after a recorded effect and verify recovery never repeats it. |
| Compose a workflow | Drive the planner through review, interview and approval. Verify exact publication and refusal cases. Separately stop at two successful reviews while a third worker is held open. Prove the call waits and the accepted results survive cleanup. |
| Qualify the build | Exercise a stalled reader, lost acknowledgement, credential isolation and repeated close cycles. Measure retained memory, handles and worker lifetimes on Bob. Record the revision, compiler, artifact digest and separate fixture and live results. |

## Non-goals and sprint planning

Frontends, hosted orchestration, restartable workflow execution and migration of existing Go or Rust session stores are outside this chapter. Zig owns its public API and release schedule.

Start from the [Rust feature inventory](../rust-index/topics.md) at `8bbae0d` for behavioral evidence. Before designing each feature, follow the [worked-example method](../../zig/README.md#before-each-feature) and check the pinned Zig sources and tests. State what fits or where the search came up empty. Sprint documents and the [sprint ledger](../sprints/ledger.yaml) own sequence and status. Update the [feature grid](../../README.md#implementations-and-features) as capabilities become available.
