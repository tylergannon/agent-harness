# CHAPTER-0002 · The headless Zig harness

Chapter `CHAPTER-0002` · Status **active**

Build the leading ("tip") pure-Zig `0.17.1` library and CLI for running coding agents and composing them into local or Rex-distributed workflows. Go and Rust remain supported, while Zig is designed to become the distributed `agent` CLI once it reaches best-in-class capability, qualification and memory characteristics. A script can ask one agent to inspect a project, get a JSON answer and continue or steer the same session later. A Zig program can write workflows as ordinary Zig functions, rehearse its logic and rendered prompts in milliseconds for $0, fan out across hosts over Rex, inspect unified run shapes and feed recorded runs back into tests or live prompt iteration. Deliver the public session and workflow APIs, the `agent` CLI, five provider routes including embedded Pi, Rex-backed distributed workflow execution, and a compiled sprint planner (building on the landed `Codec(T)` foundation in [zig/src/](../../zig/src/root.zig)).

## Pyramid Index

| L0 | Run one retained conversation or coordinate multi-host agent workflows from ordinary pure-Zig code. |
| --- | --- |
| L1 · Workflow authors | L2 · [Workflow API](#workflow-api), [Distributed execution via Rex](#distributed-execution-via-rex) and [Compiled sprint planner](#compiled-sprint-planner) |
| L1 · Scripts and embedders | L2 · [Configuration and CLI](#configuration-and-cli) and [Session API](#session-api) |
| L1 · Provider capabilities | L2 · [Five routes](#five-routes) and [Embedded Pi](#embedded-pi) |
| L1 · Zig design | L2 · [Parity and library alignment](#parity-and-library-alignment) and [Ownership and concurrency](#ownership-and-concurrency) |
| L1 · Delivery | L2 · [Sprint horizon](#sprint-horizon) and [Chapter acceptance](#chapter-acceptance) |

## Workflow API

A workflow author writes loops, decisions and retries in ordinary Zig. The library supplies the operations that understand prompts, typed model turns, commands, cancellation, recording and replay chaining (see [workflow-and-rex.md](../../zig/docs/workflow-and-rex.md)). The [Rust workflow API](../rust-index/sources/workflow.md) illustrates core scope and fan-out semantics; choose Zig signatures around input and result lifetimes.

- **Named `Step` and `Cmd` definitions.** Group reusable agent steps and named commands in a simple comptime `Steps` struct with names, roles, `HostTarget`, access, `@embedFile` prompts and `Codec(T)` `.in`/`.out` types—no nested control-flow skeleton. Render `.in` deterministically under `# Inputs` (sorted fields, raw strings, compact `Codec(F).encode` JSON) ahead of `# Task`, or opt into comptime-checked `{{field}}` interpolation that rejects missing fields at compile time. Spill oversized bindings (>32 KiB per field / >96 KiB total) atomically into content-addressed `artifacts/` stubs before rendering `prompt.md`.
- **Scopes and deterministic paths.** Start with a project directory, run directory and `Driver`. Named children inherit immutable binding snapshots while keeping writes local; siblings share the filesystem. Every turn and command receives a deterministic hierarchical `step_path` (such as `root/critics/0/review#1`).
- **Comptime duck-typed `Driver` (zero `VTable`/`*anyopaque`).** `Scope(Driver)` delegates through a two-method comptime contract (`turn`, `cmd`) with four composable implementations: `LiveDriver` (local Zig `Session`/shell or remote Rex blocks), `RecordDriver(Inner)` (writes the unified run directory), test/rehearsal-only `ScriptDriver` (evaporates from release builds; order-independent 3-tier matching by `step_path`, predicate/`fan_out_index`/`iter` or safe default, plus mutex-safe `.holdUntilCancelled` gates), and `TapeDriver(Fallback)` (`.strict`, `.overlay_script`, and KISS `.branch_live` that hashes `$RUN_DIR`-normalized `prompt.md` and `cmd` `argv`+`rel_workdir`, evaluates concurrent `fan_out` siblings independently before latching `branched = true` at the join, preserves `DeliveryUncertain`, and hands off live with a one-line stderr note—no `git` tree policing).
- **Typed turns (`TurnOutcome(Out)`).** Derive the response schema via `Codec(Out).writeSchema` and decode into caller-owned storage via `Codec(Out).decodeWithWorkspace` (using a scratch `ExpandableWorkspace` whenever `!C.Workspace.is_fixed`). Return typed `TurnOutcome(Out)` preserving `session_id`, `usage`, `source` (`live|script|tape`) and the 4-way error taxonomy (`invalid_schema`, `invalid_output`, `failed`, `uncertain`, plus `cancelled`). Discard raw provider bytes with the scratch arena on `.ok` (`RecordDriver` writes canonical `response.json` via `Codec(Out).encodeWithOptions(..., .{ .validate_utf8 = false })` for already-validated live outputs); retain `raw_output` and `codec.Diagnostic` strictly on `.invalid_output`. Close the session on every exit under cancel protection and preserve cleanup failures.
- **Parallel work and early completion.** Fan out over items across local or remote hosts with one child scope per callback, bounded `concurrency` refilling freed slots immediately, and an optional synchronous `until` predicate evaluated before further dispatch. On a match, keep exactly the slice the predicate saw, stop dispatch, cancel nested local and remote work, drain and free late results, and join all workers while leaving parent and unrelated groups usable.
- **Unified run directory and `ShapeGraph` readouts.** Every live, rehearsed or chained run writes the same private layout (`run.json`, write-ahead `run.jsonl` `intent`/`settled`/`warning`, `artifacts/`, `steps/<seq>-<path>/{input.json, prompt.md, response.json | raw_output.txt, stdout.log, stderr.log, meta.json}`, `graph.json`). Project one run or merged rehearsal scenarios into flat, non-recursive `ShapeGraph` (`graph.json`, plain structs + exhaustive enums with `require_nullable_fields = false`) for external `z-kit` viewers, Mermaid/ASCII CLI views and comptime step-coverage checks against `Steps`.

## Distributed execution via Rex

Keep **zero Rex dependency inside `agent` core** (only a ~30–50 LOC OSC 7501 `REX_BLOCK` status seam). Delegate remote workflow transport, host addressing and process keepalive to Rex (`1.0.2-preview.3`, API rev 41) from an optional `workflow/rex.zig` adapter shelling out to the `rex` CLI—no custom remote worker daemon, RPC protocol or transport plugin layer.

- **Detached blocks and file harvest.** Maintain one headless `orch` session per remote host (`session.create` without `initial_windows`), validate/create remote `workdir` explicitly (`cwd` falls back to `$HOME` if absent), push deduped spilled artifacts via `rex cp`, and spawn steps via `rex -S HOST api call session.new_block` (`options: { shell: "none", command: [...], cwd: "<verified>", exit: { on_completion: false } }`, deterministic `label: "<run-id>:<step-path>"`). Never parse PTY stdout/stderr or 64 MiB scrollback: remote `agent` turns (`--prompt-file`, `--output-schema`, `--result-file`) and redirected `cmd` steps (`>stdout.log 2>stderr.log`) write files harvested via `rex cp`, then call `block.close`.
- **Keepalive, reconnect and cleanup.** Running the orchestrator inside a Rex block on an always-on host (`loginctl enable-linger` on Linux) survives laptop sleep and network drops without a replay engine. Reconcile >60s network drops by listing `session.list_blocks` by label and querying `com.superlogical.terminal.process` (`last_exit`). On cancellation, send `ctrl+c`, wait a bounded grace window (5s) for `terminal.child_exited`, then `block.close` (10s unreachable timeout logging `orphan_block`). Provide `gc` to sweep dead-run blocks.
- **Secrets and trust boundary.** Never pass secrets via Rex `--env`/`options.env` or CLI argv (persisted plaintext in `0600` snapshots). Require host-local CLI logins, `~/.agent/config.json` or `0600` key files (noting `shell: "none"` skips shell profiles for embedded Pi). Treat Rex as a single-user OS-account transport-only trust domain—never `--allow-anonymous`.

## Compiled sprint planner

Ship a [standalone example](../rust-index/sources/planner.md) a coding agent can drive from an existing chat, authored with named `Step` definitions and accompanied by `$0` `ScriptDriver` scenario rehearsals. Give it a project, intent, saved Claude and Codex drafts, an optional Gemini draft and a destination. Each critic sees the intent and only the other authors’ drafts. Run reviews in parallel, verify coverage of every assigned peer and report all failures by critic before involving the editor.

The editor sees the drafts and reviews, may ask up to four questions in one JSONL exchange over stdin/stdout (matching answers by ID, skipping an empty interview), and produces a typed plan with tasks and acceptance checks. Stage readable Markdown for inspection and publish exactly the approved bytes to a new destination. Decline or interruption leaves the candidate available; refuse a changed candidate or an existing destination. Keep prompts, roles, interview, rendering and publication in the example.

## Configuration and CLI

Use the existing [home configuration](../rust-index/sources/configuration.md) with straightforward `~/.agent/config.json` (`default`, `aliases`, `roles`, `routers`, plus Pi compaction settings) decoded via `Codec(T)`. Create private defaults without overwriting a file, validate settings and explain the selected provider, transport, model, effort, access and their sources without dispatch. Support roles, caller and provider defaults, model aliases, native IDs, Pi router profiles and literal native arguments where supported.

For new sessions resolve [access](../rust-index/sources/configuration.md) from explicit choice, role, configuration, then full. A role may narrow tools with an allow or deny list; reject unsupported combinations before launch. Preserve the resolved choice through reviews and structured turns. On continuation or fork, apply explicit access for that invocation only; otherwise leave provider permissions and tools intact.

The [CLI](../rust-index/sources/cli.md) uses the public library as a single pure-Zig process on `std.Io` (no `_turn` self-re-exec) with `Hejsil/zig-clap` `0.13.0` and simple `--timeout` (`300s`/`20m`/seconds—no `pflag` mimicry, Go `%q`/fractional-duration parsing, legacy `--mode` or env-sniffer baggage). Accept a project, independent state directory, prompt or `--prompt-file`, timeout, `--output-schema` (forwarded to providers) and `--result-file` (atomic structured result file so remote Rex blocks never scrape PTY output). Print the answer on stdout and diagnostics, session ID and continuation command on stderr.

Unify continuation, queuing and steering behind `--session <id>` (replacing `--resume` and a separate `steer` subcommand):
- `agent --session <id> "msg"` runs immediately if the session is idle; if busy, it enqueues into `<session_dir>/queue/` (using a brief `owner.lock` double-check so no queued file is orphaned) and the active owner drains `queue/` FIFO before releasing `owner.lock`.
- `agent --session <id> --steer "msg"` interrupts mid-turn over `<session_dir>/steer.sock` (`0600`, `$XDG_RUNTIME_DIR`/`/tmp` + `steer.addr` fallback when `sun_path > 96B`); if it arrives after the turn just ended, it falls cleanly into `queue/` as a follow-up instead of dropping or erroring.
- When a turn with an output schema drains steers or queued follow-ups, keep the same schema active across follow-ups and return the final validated JSON object once `queue/` is empty (stopping on `uncertain`, `cancelled` or `failed`; document provider quirks empirically as each route lands).

Support fork, close, signals, deadlines, `pgid = 0` + Linux `PR_SET_PDEATHSIG` child cleanup, opt-in `--cancel-on-stdin-eof` and the zero-dependency OSC 7501 `REX_BLOCK` seam.

## Session API

An embedder can start, continue, fork or close a [session](../rust-index/sources/sessions.md), observe incremental text and tool events, steer a live turn and request cancellation. `Session.runTurn` accepts `io: std.Io` directly and honors `std.Io.Cancelable`; `Session.close` runs under `io.swapCancelProtection(.blocked)` with a bounded timeout so cancellation still releases native threads cleanly. Report whether a steer landed. Return the final turn outcome separately from progress, with native identity and provider-reported usage and cost when available. Distinguish an invalid schema, a completed but invalid answer, a definite failure and an uncertain outcome.

Give retained state one owner inside one private directory per session (`~/.agent/sessions/<id>/`: `owner.lock` via `flock` opened with `O_CLOEXEC`, atomic `session.json` with turn-level `idle | running | uncertain` state, linear `events.jsonl`, `steer.sock` and `queue/`—no multi-tree `sessions/`+`runs/` sprawl). Checkpoint intent before dispatch and persist the outcome before allowing continuation. After a disconnect, reconcile with the native conversation or expose honest uncertainty. Never replay an unresolved assignment. Tell the caller separately whether it can continue and whether close confirmed release.

## Five routes

All five support start, continuation and close. Keep [provider differences](../rust-index/topics.md#choose-among-five-routes) visible through both interfaces.

| Route | Caller-visible contract |
| --- | --- |
| Codex CLI | Direct JSONL execution, retained thread and rollout archival. Full, workspace or read-only access. No fork or live steer. |
| Codex app-server | Share a daemon over a minimal pure-Zig RFC 6455 WebSocket client directly on `std.Io.net.UnixAddress` (bounded inbound queue + JSON-RPC `id` map + honest `DeliveryUncertain`), isolate threads, fork, steer and [recover interrupted connections](../rust-index/sources/app-server-recovery.md). Support all three access levels. Closing an owned thread leaves other clients running. |
| Claude Code | Preserve native login and expose user settings, built-in tool filters, nested tool progress, fork and live input. Full or read-only access. |
| Antigravity | Run `agy` with full access. Steer by interrupting and continuing the same conversation. No headless fork. |
| Pi | Run in process with full or read-only access, tool filters, independent copy-on-fork sessions and steering receipts on consumption. |

## Embedded Pi

Own the [model and tool loop](../rust-index/sources/pi-loop.md) natively in pure Zig `0.17.1` (`std.Io`, `std.http.Client` + `std.crypto.tls.Client` with manual redirect refusal, `Codec(T)`, `rg`/`fd` — ~2.4k–3.2k prod LOC). Discover Diffusion capabilities or use a custom Chat Completions router. Stream text, reasoning and tool arguments across fragmented responses. Scope credentials to the intended endpoint. A turn may need several model requests after tool results arrive.

Support lean [workspace tools](../rust-index/sources/pi-tools.md) preserving full real capability: streaming `read` with magic-byte image detection (base64 for vision), native `ls`, `rg --json` (decoded via `Codec(T)`) / `fd` search, multi-edit `edit` with CRLF/BOM preservation and concise span hunks, `write`, and direct `std.process.spawn` `bash` (`pgid = 0`, tail truncation + 1 MiB redacted spill). Intersect the active registry with access and role restrictions. Load `AGENTS.override.md` > `AGENTS.md` > `CLAUDE.md` project instructions and `.pi/skills` frontmatter metadata, read skill bodies on demand and preserve captured context on resume. Retain copy-on-fork linear JSONL [history](../rust-index/sources/pi-history.md) (trimming incomplete trailing tool batches on fork), run single-call compaction at clean user turn starts, and enforce crash/mutation safety via turn-level `idle | running | uncertain` state and in-turn mutation flags so recovery cannot repeat an unresolved or completed mutation.

## Parity and library alignment

The [Zig architecture and library alignment plan](../../zig/docs/architecture-and-libraries.md) and [workflow and Rex design](../../zig/docs/workflow-and-rex.md) record the verified stack and runtime contracts governing this chapter:

- **Pure-Zig, zero-libc, single external dependency.** Adopt only **`Hejsil/zig-clap`** pinned to **`0.13.0`** (`1653611`, pure Zig, zero libc, 0 leaks on Zig `0.17.1`) plus `rg` and `fd` on `PATH` for Pi search. Keep `agent-harness` 100% pure Zig with zero `link_libc` and zero C networking dependencies (`lalinsky/dusty` is rejected for `agent-harness` and left to `z-kit`'s own repo). Use Zig `0.17.1` `std.http.Client` + `std.crypto.tls.Client` for Pi HTTPS/SSE and a minimal pure-Zig RFC 6455 WebSocket client directly over `std.Io.net.UnixAddress` for Codex app-server (bypassing `std.http.Client.connectUnix`).
- **Nuanced product parity, zero quirk-for-quirk parity.** Match the union of Go and Rust product capabilities, `~/.agent/config.json`, provider wire protocols and clean JSON contracts (union discriminator first, remaining fields in declaration order—[encode.zig](../../zig/src/encode.zig), [schema.zig](../../zig/src/schema.zig)). `Codec(T)` owns all typed struct validation (no third-party JSON Schema validator).
- **`z-kit` alignment.** Align solely on shared `Codec(T)` wire contracts (`require_nullable_fields = false` omitting null optional keys, plain structs + exhaustive enums) so `z-kit` consumes `ShapeGraph`, `StepEvent` and `RunManifest` cleanly with zero server/routing coupling.
- **Native Zig embedded Pi.** Do not base embedded Pi on `joelreymont/pz` (Zig `0.15.1`, macOS-only sandbox, Responses API, sequential loop); write a clean ~2.4k–3.2k LOC pure-Zig `0.17.1` runtime natively.

## Ownership and concurrency

Develop on Bob with [Zig 0.17.1](../../zig/.zigversion). Follow the [three promises](../../zig/README.md#three-promises): allocate by lifetime, communicate by value and join before returning. Use Zig `0.17.1` `std.Io.Group`, bounded `std.Io.Queue`, `std.Io.Mutex`, `std.Io.Event`, `std.Io.Cancelable` and `io.swapCancelProtection(.blocked)`. A retained event or review must own its bytes after the producer reuses its buffer. Bound queued bytes and define what a slow reader observes. Keep worker management inside the library.

[Andrew Kelley’s example 7](https://codeberg.org/andrewrk/async-io-examples/src/commit/3b2e8ec165172e9115ee23383481df7d3caf0ff5/example7.zig#L6-L23) shows why cancellation still needs result cleanup. A late worker may return allocated bytes. Give each result one owner who transfers or frees it exactly once.

## Sprint horizon

- **Done (Sprints 0014–0018):** Clean-sheet comptime `Codec(T)` with recursive types (`$defs`/`$ref`), single exact-block allocation, discriminator-first declaration-order encoding, `EncodeOptions` (`encodeWithOptions`), text-only fast paths and diagnostic paths.
- **Track A (Core Harness):** Pin `zig-clap` `0.13.0`; implement `Codec(T)` `~/.agent/config.json` + `--explain` + simple `--timeout`, single-dir `~/.agent/sessions/<id>/` store (`owner.lock` `O_CLOEXEC`, atomic `session.json`, linear `events.jsonl`, `steer.sock`, `queue/`), unified `--session`/`--steer` + `--prompt-file`/`--output-schema`/`--result-file` CLI with OSC 7501 `REX_BLOCK` seam, pure-Zig `transport/` (`proc.zig`, `http_sse.zig`, `ws_unix.zig`), public `Session` API, Codex CLI, remaining native routes and embedded Pi.
- **Track B (Parallel now — zero throwaway Rust-CLI bridge):** Build and unit-test the pure-Zig `workflow/` engine (`steps`, `scope`, `spill`, `fan_out`, comptime duck-typed `driver`/`record`/`script`/`tape`, `shape`) immediately against `Codec(T)` + `std.Io` (unblocking Z-Boy `graph.json` fixtures right away), then wire `LiveDriver`, `workflow/rex.zig` and the compiled sprint planner straight onto Track A’s native Zig `Session` and CLI once Track A’s first route (`codex-cli`) lands.
- **Qualification:** Qualify the Zig library and executable independently on Bob and macOS, establish Zig release/install paths and transition the distributed `agent` CLI to Zig.

## Chapter acceptance

| Demonstration | Evidence required |
| --- | --- |
| Run a real project | Use the Zig CLI to start, continue/queue (`--session`), steer (`--session ... --steer`), fork and close on each route, including `--prompt-file`, `--output-schema` and `--result-file`. Verify native identity, access, late-steer queue fallback, final structured answer after queued follow-ups and zero dispatch on rejected settings. |
| Embed the library | From a separate Zig project, observe Pi using a tool, steer it and obtain the final result. Interrupt after a recorded effect and verify recovery never repeats it. |
| Rehearse and inspect a workflow | Run the sprint planner’s `$0` `ScriptDriver` scenarios (happy path, blocker/fix loop, `.holdUntilCancelled` quorum cancel, `DeliveryUncertain`). Verify literal rendered `prompt.md` contents, zero leaked bytes under `testing.allocator`, merged `ShapeGraph` (`graph.json`) and `Steps` coverage. |
| Chain and replay tapes | Replay a recorded run through `TapeDriver` in `.overlay_script` (overriding one step) and KISS `.branch_live` (editing a downstream prompt so upstream replays and downstream runs live). Verify `$RUN_DIR`-normalized spill hashes, concurrent `fan_out` determinism and `DeliveryUncertain` preservation. |
| Distribute over Rex | Execute a multi-host `fan_out` over Rex detached blocks (`exit.on_completion: false`, `rex cp` file harvest), survive a >60s disconnect via label reconciliation, cancel a losing remote branch with bounded grace and sweep orphaned blocks with `gc`. |
| Compose live planner | Drive the live planner through review, interview and approval. Verify exact publication and refusal cases. Stop at two successful reviews while a third worker is held open; prove the call waits and accepted results survive cleanup. |
| Qualify the build | Exercise a stalled reader, lost acknowledgement, credential isolation and repeated close cycles. Measure retained memory, handles and worker lifetimes on Bob. Record the revision, compiler, artifact digest and separate fixture and live results. |

## Non-goals and sprint planning

Custom web or desktop frontends (`z-kit` owns UI externally), hosted orchestration control planes, custom remote worker daemons / RPC / transport plugins, Rex dependency or coupling inside `agent` core, AST workflow extractors or purity linters, automatic crash-recovery workflow replay VMs (explicit developer `TapeDriver` chaining is in scope), workspace filesystem snapshotting or `git` tree policing, `link_libc` or C networking dependencies in `agent-harness`, migration of existing Go or Rust session stores, quirk-for-quirk Go or Rust parity (such as `_turn` self-re-exec, `--steer-file` polling, in-file v3 DAG history, multi-tree session stores, `pflag` parsing quirks, Go `%q`/fractional-duration formatting, legacy `--mode` flags or internal transcript/diff mimicry), and third-party JSON Schema validation are outside this chapter. Zig owns its public API and release schedule.

Use the [Rust feature inventory](../rust-index/topics.md) at `8bbae0d` for product behavior and provider wire-protocol evidence (not internal implementation parity), and follow the [Zig architecture and library alignment plan](../../zig/docs/architecture-and-libraries.md) and [workflow and Rex design](../../zig/docs/workflow-and-rex.md). Before designing each feature, follow the [worked-example method](../../zig/README.md#before-each-feature) and check the pinned Zig sources and tests. State what fits or where the search came up empty. Sprint documents and the [sprint ledger](../sprints/ledger.yaml) own sequence and status. Update the [feature grid](../../README.md#implementations-and-features) as capabilities become available.
