# CHAPTER-0002 · The headless Zig harness

Chapter `CHAPTER-0002` · Status **active**

Build the leading ("tip") pure-Zig library and CLI for running coding agents and composing them into local or Rex-distributed workflows. Go and Rust remain supported, while Zig is designed to become the distributed `agent` CLI once it reaches best-in-class capability, qualification and memory characteristics. A script can ask one agent to inspect a project, obtain a structured answer and continue or steer the same session later. A Zig program can write workflows as ordinary Zig functions, rehearse real decisions and rendered prompts offline against deterministic scripted outcomes, run parallel reviews with safe cancellation and execute remote agent steps over Rex. Deliver the public session and workflow APIs, the `agent` CLI, five provider routes including embedded Pi, Phase 1 Rex remote execution and a compiled sprint planner on top of the project-owned Zig JSON codec library.

## Pyramid Index

| L0 | Run one retained conversation or coordinate local and Rex-distributed agent workflows from ordinary pure-Zig code. |
| --- | --- |
| L1 · Workflow authors | L2 · [Workflow API](#workflow-api), [Distributed execution via Rex](#distributed-execution-via-rex) and [Compiled sprint planner](#compiled-sprint-planner) |
| L1 · Scripts and embedders | L2 · [Configuration and CLI](#configuration-and-cli) and [Session API](#session-api) |
| L1 · Provider capabilities | L2 · [Five routes](#five-routes) and [Embedded Pi](#embedded-pi) |
| L1 · Zig design | L2 · [Parity and library alignment](#parity-and-library-alignment) and [Ownership and concurrency](#ownership-and-concurrency) |
| L1 · Delivery | L2 · [Milestones](#milestones) and [Chapter acceptance](#chapter-acceptance) |

## Workflow API

A workflow author writes loops, decisions and retries in ordinary Zig without a workflow DSL, static code extractor or custom linter (detailed in [workflow-and-rex.md](../../zig/docs/workflow-and-rex.md)). The [Rust workflow API](../rust-index/sources/workflow.md) illustrates baseline scope and fan-out behavior; Zig owns its idiomatic signatures and lifetime model.

- **Runs, scopes and role independence.** A run separates its run-evidence location from the target workspace and binds logical workflow roles to concrete providers, models, effort levels, hosts and access levels at run startup, keeping workflow code provider- and host-agnostic. Named child scopes carry deterministic identities independent of concurrent completion order. Exiting a scope automatically cleans up child scopes and owned sessions within bounded time, even under cancellation, while preserving cleanup errors without hiding the primary workflow outcome.
- **Scoped context and bounded prompts.** Writing a context entry twice in the same scope is rejected; revision happens by shadowing in a child scope, while sibling-local values stay private. Concurrently executing children observe a stable snapshot of inherited parent context. Context inputs are bounded with an actionable oversized-input error rather than silently truncating or inventing implicit file paths.
- **Owned sessions, prose and typed answers.** A session belongs to the scope that creates it, is opened lazily on first use (unused handles perform no provider work), is reachable only within that scope's subtree and rejects competing concurrent turns on the same session. Workflows request either schema-free plain prose (bypassing JSON decoding) or typed structured outputs validated locally by the project-owned JSON codec. On a completed answer that fails local wire validation on a continuable session, the workflow layer alone owns bounded corrective follow-up turns (never triggered by local resource errors, never triggered by workflow-level semantic/coverage rejections and never silently repeating the original assignment). Raw provider bytes are discarded on accepted turns across results, events and recordings, while rejected raw output and actionable codec diagnostics remain inspectable for every failed wire-validation attempt (including one followed by a successful repair), and workflow-level rejections retain the rejected evidence plus a clear explanation of the rule violated.
- **Substitutable execution and offline rehearsal.** Workflows execute through a compile-time substitutable driver boundary (no runtime vtable framework) so the same compiled workflow runs against live sessions or deterministic scripted outcomes. Rehearsal intercepts driver-routed effects without live provider credentials or network access (ordinary Zig code remains responsible for isolating its own external effects) and records literal rendered prompts, validated answers, rejected outputs and final outcomes for inspection.
- **Structured concurrency and command evidence.** Parallel work cancels cleanly, joins every started local worker before returning and preserves accepted results after worker cleanup. Exhaustive failure collection (such as peer review) collects and attributes all definite branch failures without indiscriminate fail-fast cancellation; early-completion quorum cancellation is staged when a workflow demonstrates a need for it. Command execution returns exit status and captured output as evidence (a nonzero exit status is data, not an orchestration error) and is staged as workflows require it.

## Distributed execution via Rex

Keep **zero Rex dependency inside `agent` core** (an optional, non-gating terminal status seam may report progress when running inside a Rex block). Delegate remote execution transport, host targeting and detached process survival to an optional Rex adapter layered above the workflow boundary—no custom remote worker daemon, RPC protocol or transport plugin layer (see [workflow-and-rex.md](../../zig/docs/workflow-and-rex.md#4-distributed-execution-via-rex-phase-1) and the dated empirical [Rex API rev 41 notes](../../zig/docs/rex-api-rev41-notes.md)).

- **Phase 1 remote execution.** Target remote hosts explicitly (never silently falling back to local), verify remote `agent` capability compatibility and fail cleanly if the target workspace does not exist rather than creating an empty directory. Pass the resolved route, model, effort and access explicitly (never delegating model choice to an opaque remote role name) and confirm the effective selection.
- **Durable file-based results and reconciliation.** Exchange prompts, steering payloads and structured results through files rather than scraping terminal scrollback or placing sensitive material in command arguments or environment variables. Result files are published atomically (complete on disk or absent, never partial) and carry run/step and session identity plus the final outcome. After a transport disconnect, reconcile by deterministic step label; a missing remote block is reported as uncertain rather than assumed never to have run. Cancellation requests bounded remote termination and reports an unconfirmed stop honestly if the remote host is unreachable.
- **Credential and trust boundary.** Never pass secrets in command arguments or remote environment overrides. Rely on host-local logins or private host-local key files inside a single-user, OS-authenticated trust domain.

## Compiled sprint planner

Ship a [standalone example](../rust-index/sources/planner.md) a coding agent can drive from an existing chat, authored as an ordinary Zig workflow and verified first through offline compiled rehearsal ([first-workflow-slice-plan.md](../../zig/docs/first-workflow-slice-plan.md)). Give it a project, intent, saved Claude and Codex drafts, an optional Gemini draft and a destination. Each critic sees the intent and only the other authors’ drafts. Run reviews in parallel, verify coverage of every assigned peer and report all definite failures by critic before involving the editor.

The editor sees the drafts and valid reviews, may ask up to four questions in one JSONL exchange over stdin/stdout (matching answers by ID, skipping an empty interview), and produces a typed plan with tasks and acceptance checks. Stage readable Markdown for inspection and publish exactly the approved bytes to a new destination. Decline or interruption leaves the candidate available; refuse a changed candidate or an existing destination. Keep prompts, roles, interview, rendering and publication in the example.

## Configuration and CLI

Use the existing [home configuration](../rust-index/sources/configuration.md) at `~/.agent/config.json` (including `default`, `providers`, `callers`, `access`, `aliases`, `roles`, `router`/`routers` and Pi compaction settings). Create private defaults without overwriting an existing file, validate settings and explain the selected provider, transport, model, effort, access and their sources without dispatching any turn. Support config roles, caller and provider defaults, model aliases, native IDs, Pi router profiles and literal native arguments where supported.

For new sessions resolve [access](../rust-index/sources/configuration.md) from explicit choice, role, configuration, then full. A config role may narrow tools with an allow or deny list; reject unsupported access levels or tool filters before launch with zero dispatch. Preserve the resolved choice through reviews and structured turns. On continuation or fork, an explicit access choice applies to that invocation only; omitting it must never silently escalate a restricted or read-only session to higher authority (coordinate this invariant with the parallel Sprint 0019 CLI implementation before integration).

The [CLI](../rust-index/sources/cli.md) runs as a single pure-Zig executable with simple timeout syntax (`300s`, `20m` or integer seconds—no legacy `--mode` flags or Go/Rust CLI parser quirks). Accept a project, independent state directory, prompt or `--prompt-file`, timeout, `--output-schema` and `--result-file` (atomic structured result file). Print the answer on stdout and diagnostics, session ID and continuation command on stderr.

- **Schema forwarding vs typed validation.** Typed Zig workflows guarantee local validation via the project-owned JSON codec. The CLI `--output-schema` flag forwards the schema to the provider and guarantees syntactically valid JSON plus whatever schema enforcement the chosen provider supplies, explicitly rejecting unsupported schema features per route (reconcile file-path vs inline JSON schema input with parallel Sprint 0019 before integration).
- **Unified `--session <id>` and `--steer` messaging.** Unify continuation, follow-up submission and steering behind `--session <id>` (replacing `--resume` and a separate `steer` subcommand):
  - `agent --session <id> "msg"` runs immediately when the session is idle. Before follow-up queueing lands, a busy session is refused cleanly with a distinct status and zero dispatch. Once queueing lands, a busy submission returns an immediate explicit queued receipt while the active owner drains accepted follow-ups in order and owns `--result-file`, rejecting incompatible follow-up settings cleanly. Every acknowledged submission must have an owner or a recoverable disposition—never stranded by a lock/drain race and never silently replayed on failure, timeout or uncertainty.
  - `agent --session <id> --steer "msg"` attempts to interrupt an active steerable turn over the session's private runtime socket and returns a receipt distinguishing steered, queued, unsupported and uncertain. Ambiguous steering delivery (such as a lost acknowledgement after possible consumption) reports uncertainty and **never** automatically resubmits; queue fallback is permitted **only** when non-delivery is established (for example, the turn had already ended before delivery). When a close races with submission, one operation wins cleanly and the other reports an explicit disposition.
  - When a turn with an active output schema drains steers or queued follow-ups, keep the schema active across follow-ups and return the final structured result once drained, stopping immediately on failure, cancellation or uncertainty.

Support fork, close, signals, deadlines, clean child process-group teardown and opt-in cancel-on-stdin-EOF.

## Session API

An embedder can start, continue, fork or close a [session](../rust-index/sources/sessions.md), observe incremental text and tool events through a bounded observer queue (with explicit overload behavior that never stalls execution or drops terminal outcomes), steer a live turn and request cancellation. Cleanup and close complete within bounded time even under cancellation. Library steering never silently starts a new turn and never automatically resubmits on ambiguous delivery; its receipt distinguishes landed, turn already ended, unsupported and uncertain.

Return the final turn outcome separately from progress, with native identity and provider-reported usage and cost when available, using one consistent outcome model across sessions, CLI and workflows: `ok`, `invalid_output`, `provider_error`, `cancelled`, `timed_out` and `uncertain` (invalid configuration, access, tool filters or unsupported capabilities are rejected pre-dispatch).

Give each retained session one exclusive owner inside one private directory. Persist intent before dispatch and persist the outcome before allowing continuation. After a disconnect, timeout or cancellation where completion cannot be confirmed, reconcile with the native conversation or surface `uncertain`—never silently replay an unresolved assignment. Tell the caller separately whether the session remains continuable and whether close confirmed release.

## Five routes

All five routes support start, continuation and close, while keeping [provider differences](../rust-index/topics.md#choose-among-five-routes) explicit and rejecting unsupported operations cleanly with zero dispatch.

| Route | Access levels | Tool filters | Fork | Live steer | Notes |
| --- | --- | --- | --- | --- | --- |
| Codex CLI | full, workspace, read-only | No | No | No | Direct JSONL execution, retained thread and rollout archival. |
| Codex app-server | full, workspace, read-only | No | Yes | Yes | Shared daemon, isolated threads, recovery of interrupted connections; closing an owned thread leaves other clients running. |
| Claude Code | full, read-only | Built-in names | Yes | Yes | Preserves native login, user settings and nested tool progress. |
| Antigravity | full | No | No | Yes (interrupt + continue) | Runs `agy`; no headless fork. |
| Pi | full, read-only | Configured registry | Yes (copy-on-fork) | Yes (with receipt) | Runs in-process with independent forked history. |

## Embedded Pi

Own the [model and tool loop](../rust-index/sources/pi-loop.md) natively in pure Zig (staged independently alongside the native CLI routes). Discover Diffusion capabilities or use a custom Chat Completions router, stream text, reasoning and fragmented tool arguments, enforce strict credential isolation (no automatic cross-host redirects) and execute multi-request tool turns.

Support lean [workspace tools](../rust-index/sources/pi-tools.md) matching upstream Pi behavior and safety limits: streaming file read (including vision image detection), multi-edit with line-ending/BOM preservation, file write, bounded shell execution with process-group teardown, native directory listing and `rg`/`fd` search intersected with access and role filters. Load project instructions (`AGENTS.override.md` > `AGENTS.md` > `CLAUDE.md`) and on-demand skills, retain copy-on-fork linear [history](../rust-index/sources/pi-history.md) with clean-boundary compaction and enforce crash/mutation safety so recovery never repeats an unresolved or completed mutation.

## Parity and library alignment

The [Zig architecture and library alignment plan](../../zig/docs/architecture-and-libraries.md) and [workflow and Rex design](../../zig/docs/workflow-and-rex.md) record the verified Zig constraints and boundaries governing this chapter:

- **Pure Zig, zero libc on Linux, minimal stack.** Depend only on the project-owned standalone Zig JSON codec library (extracted in parallel), one pinned pure-Zig CLI argument parser (`zig-clap`) and `rg`/`fd` on `PATH` for Pi search. Keep zero C networking libraries and zero third-party JSON Schema validators.
- **Nuanced product parity, zero quirk-for-quirk parity.** Match the union of Go and Rust product capabilities, `~/.agent/config.json`, provider wire protocols and clean JSON contracts (union discriminator first, remaining fields in declaration order), without porting legacy Go/Rust CLI flags, process self-re-exec or internal storage quirks.
- **External UI ownership.** `agent-harness` remains headless; any canvas or graphical viewer (such as `z-kit`) consumes versioned JSON outputs externally.

## Ownership and concurrency

Develop on Bob with the [pinned Zig compiler](../../zig/.zigversion). Follow the [three promises](../../zig/README.md#three-promises): allocate by lifetime, communicate by value and join before returning. A retained event, prompt or review must own its bytes after the producer reuses its buffer. Bound queued bytes and define what a stalled reader observes. Keep worker management inside the library.

[Andrew Kelley’s example 7](https://codeberg.org/andrewrk/async-io-examples/src/commit/3b2e8ec165172e9115ee23383481df7d3caf0ff5/example7.zig#L6-L23) shows why cancellation still needs result cleanup: a late worker may return allocated bytes, so every result has one owner who transfers or frees it exactly once.

## Milestones

Parallel repository context: the Zig JSON codec foundation landed in Sprints 0014–0018 and is being extracted into a standalone project-owned library in parallel (`extract_json_codec`), while a core Codex CLI and Zig executable slice (Sprint 0019) already exists on parallel local branches pending merge into `origin/dev`. Subsequent sprint IDs are assigned after reconciling `docs/sprints/ledger.yaml`.

1. **Codec extraction & Codex CLI foundation (in progress on parallel branches):** Standalone project-owned codec imported as a named module; `~/.agent/config.json` resolution and `--explain`; single-directory durable session store; Codex CLI start, `--resume` continuation and close; inline `--output-schema`; single-process CLI and `fake-codex` fixture suite.
2. **Offline compiled workflow rehearsal ([first-workflow-slice-plan.md](../../zig/docs/first-workflow-slice-plan.md)):** Depends only on the named `codec` module already present in `zig/build.zig` and may start immediately from current `dev`. Proves the core ordinary-Zig workflow engine (scopes, context isolation, lazy owned sessions, schema-free prose + typed codec outputs, bounded wire-validation correction, parallel exhaustive peer reviews with safe cancellation and literal prompt inspection) by compiling and rehearsing the sprint planner's peer-review stage completely offline.
3. **Unified CLI messaging, remaining routes & full live planner:** Unify `--resume` into `--session` queueing and `--steer` runtime socket (with race tests), add `--prompt-file` and atomic `--result-file`, reconcile continuation access, schema input and outcome types with Sprint 0019, wire the live workflow driver to native Zig sessions, complete the live sprint planner (interview, staging, approval, exact publication) and deliver Codex app-server, Claude Code and Antigravity routes.
4. **Phase 1 Rex remote execution & embedded Pi (staged independently):** Explicitly targeted remote agent turns over Rex detached blocks with file-based results, label reconciliation and bounded cancellation; native pure-Zig embedded Pi runtime.
5. **Qualification & CLI handoff:** Independent qualification on Bob and macOS (fixture + live suites, stalled reader, lost acknowledgement, credential isolation, memory/handle/lifetime budgets), Zig release/install path and transition of the distributed `agent` CLI to Zig.

## Chapter acceptance

| Demonstration | Evidence required |
| --- | --- |
| Run a real project across routes | Start, continue and close sessions on all five routes via the Zig CLI (including prompt file, schema forwarding and atomic result file). Exercise fork and live steer on every route that supports them and verify clean, side-effect-free rejection on routes that do not (Codex CLI fork/steer; Antigravity fork). Verify busy/queued receipts, late-steer distinction, continuation access non-escalation and zero dispatch on rejected settings. |
| Embed the library | From a separate Zig project, observe Pi using a tool, steer it and obtain the final result. Interrupt after a recorded effect and verify recovery never repeats it. |
| Rehearse a compiled workflow offline | Compile and run the sprint planner's peer-review workflow against deterministic scripted scenarios (two- and three-author happy paths, schema-free plain prose turn, literal prompt inspection, context isolation, multi-turn wire-validation repair, exhausted repair, incomplete review coverage failing without repair, multiple critic failures skipping synthesis, uncertain delivery without retry and cancellation with a held worker). Verify zero allocator leaks in Debug and ReleaseSafe. |
| Compose live planner | Drive the live sprint planner through exhaustive peer review, interview, staging and exact approved publication (including refusal on changed candidate or existing destination). Verify cancellation while a worker is held open waits for cleanup and preserves accepted results. |
| Distribute over Rex (Phase 1) | Execute explicitly targeted remote agent turns over Rex detached blocks with file-based results, verify rejection of an absent remote workdir, recover from a transport disconnect via label reconciliation (reporting missing blocks as uncertain) and verify bounded cancellation reporting unconfirmed stop when unreachable. |
| Qualify the build | Exercise a stalled observer, lock/queue submission races, lost acknowledgement, credential isolation and repeated close cycles. Measure retained memory, handles and worker lifetimes on Bob and macOS. Record the revision, compiler, artifact digest and separate fixture and live results. |

## Non-goals and deferred scope

Outside this chapter: custom web or desktop frontends (`z-kit` owns UI externally), hosted orchestration control planes, custom remote worker daemons or transport plugins, Rex coupling inside `agent` core, AST workflow extractors or purity linters, automatic crash-recovery workflow replay VMs, compiler-instrumentation coverage gates (`cov.zig`/sancov) or graph-completeness claims, generalized trace-to-graph projection (`ShapeGraph`) and Mermaid/ASCII viewers, live tape branching or overlay replay, automatic transparent context spillover or content-addressed artifact sync, adaptive tactic wrappers (`PromiseLoop`), scope-owned long-lived `Service` supervision, separate `supervise` frameworks, early-completion quorum abstractions before a concrete consumer needs one, Rex operational control planes (pointer-file attach/status/wait/cancel, `gc`, socket forwarding), `link_libc` on Linux or C networking dependencies, migration of existing Go or Rust session stores, quirk-for-quirk Go/Rust parity and third-party JSON Schema validation. Zig owns its public API and release schedule.

Use the [Rust feature inventory](../rust-index/topics.md) for product behavior and provider wire-protocol evidence (not internal implementation parity), and follow [architecture-and-libraries.md](../../zig/docs/architecture-and-libraries.md), [workflow-and-rex.md](../../zig/docs/workflow-and-rex.md) and [first-workflow-slice-plan.md](../../zig/docs/first-workflow-slice-plan.md). Before designing each feature, follow the [worked-example method](../../zig/README.md#before-each-feature) and check the pinned Zig sources and tests. Sprint documents and the [sprint ledger](../sprints/ledger.yaml) own sequence and status. Update the [feature grid](../../README.md#implementations-and-features) as capabilities become available.
