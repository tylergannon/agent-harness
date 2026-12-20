# CHAPTER-0002 · The headless Zig harness

Chapter `CHAPTER-0002` · Status **active**

Build the leading ("tip") pure-Zig library and CLI for running coding agents and composing them into local or Rex-distributed workflows. Go and Rust remain supported, while Zig is designed to become the distributed `agent` CLI once it reaches best-in-class capability, qualification, and memory characteristics. A script can ask one agent to inspect a project, obtain a structured answer, and continue or steer the same conversation later. A Zig program can write workflows as ordinary Zig functions, run them live or offline on tape, stream readable `run.jsonl` evidence, coordinate parallel reviews with safe cancellation, and execute remote agent steps over Rex. Deliver the store-free `AgentHarness`, lean `SessionStore`, `Workflow` API, single-process `agent` CLI, five provider routes including embedded Pi, Phase 1 Rex remote execution, and a compiled sprint planner on top of [`tylergannon/json.zig`](https://github.com/tylergannon/json.zig) (re-exported via [zig/src/root.zig](../../inspiration/zig/src/root.zig)).

## Pyramid Index

| L0 | Run one retained conversation or coordinate local and Rex-distributed agent workflows from ordinary pure-Zig code. |
| --- | --- |
| L1 · Workflow authors | L2 · [Workflow API](#workflow-api), [Distributed execution via Rex](#distributed-execution-via-rex) and [Compiled sprint planner](#compiled-sprint-planner) |
| L1 · Scripts and embedders | L2 · [Configuration and CLI](#configuration-and-cli) and [Session API](#session-api) |
| L1 · Provider capabilities | L2 · [Five routes](#five-routes) and [Embedded Pi](#embedded-pi) |
| L1 · Zig design | L2 · [Parity and library alignment](#parity-and-library-alignment) and [Ownership and concurrency](#ownership-and-concurrency) |
| L1 · Delivery | L2 · [Milestones](#milestones) and [Chapter acceptance](#chapter-acceptance) |

## Workflow API

A workflow author writes loops, decisions, domain checks, and retries in ordinary Zig without a workflow DSL, static AST extractor, custom linter, or VTable framework (working notes in [workflow-and-rex.md](../../inspiration/zig/docs/workflow-and-rex.md)).

- **Runs, lexical scopes, and role independence.** `Run` separates its evidence directory (`run.jsonl`) from the target workspace (`workdir`) and binds logical workflow roles to concrete driver configurations (`provider`, `model`, `effort`, required `access`, optional `host`) at startup, with per-session `workdir` overrides. Named child scopes derive deterministic ordinal paths independent of completion order, tear down owned children and started sessions in reverse order under one cancel-protected shared deadline, and persist explicit run and scope verdicts without hiding the primary outcome behind cleanup errors.
- **Lexical context and bounded prompts.** `set` and `setJson` (`Codec(T)`) provide single-write lexical context; revision happens by shadowing in a child scope while sibling-local values stay private. Turns deliver **all visible lexical context by default** (outermost-first, nearest-wins on shadow) with opt-in narrowing filters, enforcing prompt budgets before dispatch with sandbox-safe context spillover.
- **Session-centric verbs and concise wire repair.** Workflows address sessions directly (`session.generate` / `session.prompt`) with explicit active `scope` attribution and lazy native creation. `Workflow` decodes typed answers via `Codec(T)`, owns bounded 3-attempt concise diagnostic follow-ups strictly on continuable wire rejections (never on local resource errors or domain rejections), and preserves honest `.uncertain` without auto-retry.
- **Parallel work and early completion.** `fanOut` coordinates bounded concurrent child scopes (`max_concurrent`) with optional `.until` early completion: evaluate the predicate after each accepted result before dispatching more work; on a match, keep only results the predicate saw, stop dispatch, cancel remaining work, discard late results, and join all workers before returning.
- **Command evidence and readable live watchability.** `Driver`-routed `cmd` and `check` capture exit status, stdout, and stderr (nonzero exit is normal evidence, not an error) and replay cleanly on tape. Append-only lifecycle events stream to `run.jsonl` with readable execution evidence and mandatory write-ahead intent before provider dispatch, and the identical compiled workflow runs live or offline on tape.

## Distributed execution via Rex

`agent` core keeps **zero Rex dependency** (an optional, non-gating OSC 7501 status seam reports progress when `REX_BLOCK` is set). Optional Rex distribution layers strictly above `Workflow` inside `LiveDriver` with zero custom remote daemon or RPC protocol (detailed in [workflow-and-rex.md](../../inspiration/zig/docs/workflow-and-rex.md#4-distributed-execution-via-rex-phase-1) and [rex-api-rev41-notes.md](../../inspiration/zig/docs/rex-api-rev41-notes.md)).

- **Phase 1 remote execution.** Target remote hosts explicitly (`-S HOST`; never silently falling back to local), verify remote `agent` capability compatibility, and fail cleanly if the target workspace does not exist rather than creating an empty directory. Pass the resolved route, model, effort, and access explicitly — never delegating model or permission choice to a remote host's local role table.
- **Private file I/O, atomic results, and disconnect reconciliation.** Exchange prompts, schemas, steering payloads, and structured results via private files (`--prompt-file`, `--output-schema`, `--result-file`, `rex cp`) rather than scraping PTY scrollback or passing sensitive material in argv or env overrides. Publish result files atomically; reconcile transport drops by deterministic step label (reporting missing blocks as `uncertain` rather than assuming non-execution); and on cancellation request bounded remote termination while reporting unconfirmed stops honestly.
- **Trust boundary.** Rely solely on host-local provider logins or private host-local key files inside a single-user, OS-authenticated trust domain.

## Compiled sprint planner

Ship a [standalone example](../rust-index/sources/planner.md) a coding agent can drive from an existing chat, authored as an ordinary Zig `Workflow` and exercised against both `TapeDriver` rehearsals and live routes via `LiveDriver`. Give it a project, intent, saved Claude and Codex drafts, an optional Gemini draft, and a destination. Each critic sees the intent and only the other authors’ drafts. Run reviews in parallel, verify coverage of every assigned peer, and report all definite failures by critic before involving the editor.

The editor sees the drafts and valid reviews, may ask up to four questions in one JSONL exchange over stdin/stdout (matching answers by ID, skipping an empty interview), and produces a typed plan with tasks and acceptance checks. Stage readable Markdown for inspection and publish exactly the approved bytes to a new destination. Decline or interruption leaves the candidate available; refuse a changed candidate or an existing destination. Keep prompts, role choices, interview, rendering, and publication in the example.

## Configuration and CLI

Use the existing [home configuration](../rust-index/sources/configuration.md) at `~/.agent/config.json` (`default`, `providers`, `callers`, `access`, `aliases`, `roles`, `router`/`routers`, and Pi compaction settings) decoded via `Codec(T)`. Create private defaults without overwriting an existing file, validate settings, and explain the selected provider, transport, model, effort, access, and their sources without dispatching any turn. Support config roles, caller and provider defaults, model aliases, native IDs, Pi router profiles, and literal native arguments where supported.

Zig resolves [access](../rust-index/sources/configuration.md) (`full`, `workspace`, or `read-only`) identically per turn — fresh, continuation, or fork — from explicit `--access`, then `--role`, then `"access"` in `~/.agent/config.json`, then built-in `full`, without storing an access policy in `session.json` (see [per-turn access](../../inspiration/zig/README.md#per-turn-access)). At the library seam, `AgentHarness` requires an explicit `Access` on every `HarnessTurnRequest` with no default. A config role may narrow tools with an allow or deny list; reject unsupported access levels or tool filters before launch with zero dispatch. On continuation or fork, explicit `--access` applies to that turn only; omitting it resolves via `--role`, then `"access"` in `~/.agent/config.json`, then built-in `full` (so restricted continuations pass `--access`/`--role` or configure `"access"` in `~/.agent/config.json`).

The [CLI](../rust-index/sources/cli.md) runs as a single pure-Zig executable on `std.Io` (no `_turn` self-re-exec) using `zig-clap` `0.13.0` and `--idle-timeout` inactivity syntax (`60s`, `10m`, `1h`, or integer seconds, default `10m`; no default blanket wall-clock turn timeout — wrap with OS `timeout` for a hard cap; no `pflag` mimicry, Go `%q`/fractional-duration parsing, or legacy `--mode` flags). Accept a project, independent state directory, prompt or `--prompt-file`, `--idle-timeout`, optional `--output-schema`, and atomic `--result-file`. Print the answer on stdout and diagnostics, session ID, and continuation command on stderr.

- **Schema forwarding vs. typed validation.** Typed Zig workflows guarantee local validation via `Codec(T)`. The CLI `--output-schema` flag forwards the schema to the provider and guarantees syntactically valid JSON plus whatever schema enforcement the chosen provider supplies, rejecting unsupported schema features honestly per route.
- **Unified `--session <id>` and `--steer` messaging.** Unify continuation, follow-up submission, and live steering behind `--session <id>` (evolving Sprint 0019's `--resume` and replacing separate `steer` subcommands and `--steer-file` polling):
  - `agent --session <id> "msg"` runs immediately when idle; before follow-up queueing lands, a busy session refuses cleanly with zero dispatch. Once queueing lands, a busy submission returns an explicit queued receipt while the active owner drains accepted follow-ups in order and owns `--result-file`, ensuring every acknowledged submission has an owner or recoverable disposition and never replays silently on failure, timeout, or uncertainty.
  - `agent --session <id> --steer "msg"` attempts to interrupt an active steerable turn over the session's private runtime socket and returns a `Codec(SteerResponse)` receipt distinguishing steered, queued, unsupported, and uncertain. Ambiguous steering delivery reports uncertainty and **never** automatically resubmits; queue fallback is permitted **only** when non-delivery is established.
  - When a turn with an active output schema drains steers or queued follow-ups, keep the schema active across follow-ups and return the final structured result once drained, stopping immediately on failure, cancellation, or uncertainty.

Support fork, close, CLI-edge signals and piped-stdin EOF coordinated via `std.Io.Select`, deadlines, clean child process-group teardown (`pgid = 0` + Linux `PR_SET_PDEATHSIG`), opt-in `--cancel-on-stdin-eof`, and a zero-dependency OSC 7501 status seam when running inside a Rex block (`REX_BLOCK`).

## Session API

Separate the store-free **`AgentHarness`** cleanly from the CLI **`SessionStore`**:

- **Store-free `AgentHarness`:** Closed tagged union over supported upstream AI harnesses (`codex_exec` today; `codex_app`, `claude`, `agy`, `pi` next) with zero disk-store, config, or catalog coupling. Exposes a single raw `runTurn` seam (accepting an optional output schema and an inline event sink assuming polite consumers), `capabilities`, `continuation`, idempotent `close`, and `deinit`, plus `steer`/`fork`/`detach` on routes that support them, using `std.Io` cancellation with zero public raw OS descriptors.
- **Lean `SessionStore`:** Gives each retained CLI session one exclusive owner inside one private directory (`~/.agent/sessions/<id>/`, `0700`: `owner.lock` via `flock`, symlink-safe atomic `session.json` with turn-level `idle | running | uncertain` state and inline `Continuation`, `events.jsonl`, and a private runtime steering socket path). Persists intent before dispatch, persists native session identity before completing observation, surfaces non-fatal log faults via `storage_warning`, and settles outcomes before continuation. After a disconnect, timeout, or cancellation where completion cannot be confirmed, reconciles with the native conversation or surfaces honest `uncertain` — never replaying an unresolved assignment — and reports separately whether the session remains continuable and whether close confirmed release.

## Five routes

All five routes sit behind `AgentHarness`'s closed tagged union, supporting start, continuation, and close while keeping [provider differences](../rust-index/topics.md#choose-among-five-routes) explicit and rejecting unsupported operations cleanly pre-dispatch:

| Route | Access levels | Tool filters | Fork | Live steer | Notes |
| --- | --- | --- | --- | --- | --- |
| Codex CLI | full, workspace, read-only | No | No | No | Direct JSONL execution, retained thread and rollout archival. |
| Codex app-server | full, workspace, read-only | No | Yes | Yes | Shared daemon over a minimal pure-Zig RFC 6455 UDS WebSocket client (`std.Io.net.UnixAddress`, bounded inbound queue, JSON-RPC `id` map, honest `DeliveryUncertain`); [recovers interrupted connections](../rust-index/sources/app-server-recovery.md); closing an owned thread leaves other clients running. |
| Claude Code | full, read-only | Built-in names | Yes | Yes | Preserves native login, user settings, and nested tool progress. |
| Antigravity | full | No | No | Yes (interrupt + continue) | Runs `agy`; no headless fork. |
| Pi | full, read-only | Configured registry | Yes (copy-on-fork) | Yes (with receipt) | Runs in-process natively in pure Zig, emitting canonical `Event` natively with independent forked history. |

## Embedded Pi

Own the [model and tool loop](../rust-index/sources/pi-loop.md) natively in pure Zig (staged independently alongside the native CLI routes) using `std.http.Client` + `std.crypto.tls.Client` (automatic redirects disabled for strict credential isolation). Discover Diffusion capabilities or use a custom Chat Completions router, stream text, reasoning, and fragmented tool arguments directly as canonical `Event` values, and execute multi-request tool turns.

Support lean [workspace tools](../rust-index/sources/pi-tools.md) preserving full real capability: streaming `read` with magic-byte image detection (base64 for vision), native `ls`, `rg --json` / `fd` search, multi-edit `edit` with CRLF/BOM preservation and concise span hunks, `write`, and supervised `bash` (`pgid = 0`, tail truncation + 1 MiB redacted spill), intersected with access and role restrictions. Load `AGENTS.override.md` > `AGENTS.md` > `CLAUDE.md` project instructions and `.pi/skills` frontmatter metadata (bodies on demand). Retain copy-on-fork linear JSONL [history](../rust-index/sources/pi-history.md) (trimming incomplete trailing tool batches on fork), run single-call compaction at clean user turn starts, and enforce turn-level crash/mutation safety so recovery never repeats an unresolved or completed mutation.

## Parity and library alignment

The [Zig architecture notes](../../inspiration/zig/docs/architecture-and-libraries.md) and [workflow and Rex notes](../../inspiration/zig/docs/workflow-and-rex.md) record current Zig design choices for this chapter:

- **Lean pure-Zig dependency stack.** Depend only on [`tylergannon/json.zig`](https://github.com/tylergannon/json.zig), `Hejsil/zig-clap` (`0.13.0`), Zig `0.17.1` stdlib, and `rg`/`fd` on `PATH` for Pi search. Zero C networking libraries (`lalinsky/dusty` rejected) and zero third-party JSON Schema validators (`h0rv/jsonschema.zig` rejected).
- **Idiomatic Zig & `std.Io` by default.** Prefer closed tagged unions and simple comptime over VTable frameworks; use `std.Io` first, isolating genuine OS calls behind clean comptime platform abstractions without duplicating shared POSIX logic.
- **Nuanced product parity, zero quirk-for-quirk parity.** Match the union of Go and Rust product capabilities, `~/.agent/config.json`, provider wire protocols, and clean JSON contracts (union discriminator first, remaining fields in declaration order), without porting Go/Rust CLI quirks, `_turn` self-re-exec, or internal storage layouts.
- **External UI ownership.** `agent-harness` remains headless; any graphical viewer (such as `z-kit`) consumes versioned JSON artifacts externally.

## Ownership and concurrency

Develop on Bob with [Zig 0.17.1](../../inspiration/zig/.zigversion). Follow the [architecture guidelines](../../inspiration/zig/README.md#architecture-guidelines) and [three promises](../../inspiration/zig/README.md#three-promises): allocate by lifetime, communicate by value, and join before returning. Assume polite consumers and keep worker management inside the library.

## Milestones

1. **Foundation (landed):** Extracted `Codec(T)` ([`tylergannon/json.zig`](https://github.com/tylergannon/json.zig)), pinned `zig-clap` `0.13.0`, shared offline model catalog, `~/.agent/config.json` + `--explain`, per-turn `Access`, `transport/proc.zig` on native `std.Io` with `--idle-timeout`, empirical `codex_exec` handling, and single-process `agent` CLI (`std.Io.Select`, `O_NONBLOCK` stdin-EOF, `SIG_IGN`, OSC 7501).
2. **Seam cleanup & clean `Workflow` core:** Unify platform OS abstractions (fixing the macOS concurrent-spawn race), replace mandatory `EventStream` with inline `EventSink`, collapse `AgentHarness` to a single raw `runTurn`, and rebuild `Workflow` cleanly with readable `run.jsonl`, verdicts, and mandatory write-ahead intent.
3. **`fanOut`, `cmd`/`check`, spillover & compiled sprint planner:** Bounded `fanOut` with `.until` early completion, `Driver`-routed `cmd`/`check`, sandbox-safe context spillover, and the compiled sprint planner proven live and on tape.
4. **Remaining routes, unified `--session` CLI, Rex Phase 1 & qualification:** Add `.codex_app`, `.claude`, `.agy`, and pure-Zig embedded `.pi` to `AgentHarness`, simplify `SessionStore` to be provider-agnostic with unified `--session`/`--steer` + `--prompt-file`/`--result-file`, wire Phase 1 Rex remote execution into `LiveDriver`, and qualify Bob + macOS independently before transitioning the distributed `agent` CLI to Zig.

## Chapter acceptance

| Demonstration | Evidence required |
| --- | --- |
| Run a real project across routes | Start, continue, and close sessions on all five routes via the Zig CLI (including `--prompt-file`, `--output-schema` forwarding, and atomic `--result-file`). Exercise fork and live steer on every route that supports them and verify clean, side-effect-free rejection on routes that do not (Codex CLI fork/steer; Antigravity fork). Verify busy/queued receipts, late-steer distinction, and zero dispatch on rejected settings. |
| Embed the library | From a separate Zig project, observe Pi using a tool via inline events, steer it, and obtain the final result. Interrupt after a recorded effect and verify recovery never repeats it. |
| Run and rehearse a compiled workflow | Run the same compiled `Workflow` live on `codex_exec` and offline on tape with readable mid-turn `run.jsonl` and verdicts, zero leaks in `Debug` and `ReleaseSafe`, and verification of wire repair, `codec.ResourceError`, domain rejection, `.uncertain`, and cleanup errors. Drive the sprint planner through review, interview, and exact approved publication. Separately stop `fanOut` at two successful reviews via `.until` while a third worker is held open, proving the call waits for cleanup and accepted results survive. |
| Distribute over Rex (Phase 1) | Execute explicitly targeted remote agent turns over Rex detached blocks with file-based results, verify rejection of an absent remote workdir, recover from a transport disconnect via label reconciliation (reporting missing blocks as `uncertain`), and verify bounded cancellation reporting unconfirmed stops when unreachable. |
| Qualify the build | Exercise lock/queue submission races, lost acknowledgement, credential isolation, and repeated close cycles. Measure retained memory, handles, and worker lifetimes on Bob and macOS. Record the revision, compiler, artifact digest, and separate fixture and live results. |

## Non-goals and deferred scope

Outside this chapter: custom web or desktop frontends (`z-kit` owns UI externally), hosted orchestration control planes, custom remote worker daemons or transport plugins, Rex coupling inside `agent` core, VTable trait-object frameworks, AST workflow extractors or purity linters, automatic crash-recovery workflow replay VMs (`.branch_live`/`.overlay_script`), compiler-instrumentation coverage gates (`cov.zig`/sancov), generalized `ShapeGraph` projection and Mermaid/ASCII viewers, adaptive tactic wrappers (`PromiseLoop`), scope-owned long-lived `Service` supervision, separate `supervise` frameworks, Rex operational control planes (pointer-file `attach`/`status`/`wait`/`cancel`, `gc`, socket forwarding), C networking dependencies, migration of existing Go or Rust session stores, quirk-for-quirk Go/Rust parity, and third-party JSON Schema validation. Zig owns its public API and release schedule.

Use the [Rust feature inventory](../rust-index/topics.md) for product behavior and provider wire-protocol evidence (not internal implementation parity), and follow [architecture-and-libraries.md](../../inspiration/zig/docs/architecture-and-libraries.md) and [workflow-and-rex.md](../../inspiration/zig/docs/workflow-and-rex.md). Before designing each feature, follow the [worked-example method](../../inspiration/zig/README.md#before-each-feature) and check the pinned Zig sources and tests. Sprint documents and the [sprint ledger](../sprints/ledger.yaml) own sequence and status. Update the [feature grid](../../README.md#implementations-and-features) as capabilities become available.
