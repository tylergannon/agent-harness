# CHAPTER-0002 · The headless Zig harness

Chapter `CHAPTER-0002` · Status **active**

Build the leading ("tip") Zig 0.17.1 library and CLI for running coding agents and composing them into workflows. Go and Rust remain supported, while Zig is designed to become the distributed `agent` CLI once it reaches best-in-class capability, qualification, and memory characteristics. A script can ask one agent to inspect a project, get a JSON answer and continue the same conversation tomorrow. A Zig program can send different drafts to several critics, collect typed reviews in parallel and ask an editor to reconcile them. Deliver the public session and workflow APIs, the `agent` CLI, five provider routes including embedded Pi, and a compiled sprint planner that uses the library (building on the `Codec(T)` foundation in [`tylergannon/json.zig`](https://github.com/tylergannon/json.zig), re-exported via [zig/src/root.zig](../../zig/src/root.zig)).

## Pyramid Index

| L0 | Run one retained conversation or coordinate many agents from ordinary Zig code. |
| --- | --- |
| L1 · Workflow authors | L2 · [Workflow API](#workflow-api) and [Compiled sprint planner](#compiled-sprint-planner) |
| L1 · Scripts and embedders | L2 · [Configuration and CLI](#configuration-and-cli) and [Session API](#session-api) |
| L1 · Provider capabilities | L2 · [Five routes](#five-routes) and [Embedded Pi](#embedded-pi) |
| L1 · Zig design | L2 · [Parity and library alignment](#parity-and-library-alignment) and [Ownership and concurrency](#ownership-and-concurrency) |
| L1 · Delivery | L2 · [Sprint horizon](#sprint-horizon) and [Chapter acceptance](#chapter-acceptance) |

## Workflow API

A workflow author writes loops, decisions and retries in Zig. The library supplies the operations that need to understand prompts, model turns and cancellation. The [Rust workflow API](../rust-index/sources/workflow.md) illustrates the behavior. Choose Zig signatures around the lifetimes of the inputs and results.

- **Scopes and bindings.** Start with a project directory and session store. Bind named values and render them deterministically with the prompt. A named child inherits a snapshot. Its changes stay local, even though siblings share the filesystem. Allow an author to trace which scope ran which turn.
- **Typed turns.** Let an author request a Zig value such as a review containing findings and suggested changes. Derive the response schema from the result type, run a fresh turn with the caller’s resolved settings, validate the struct shape, and decode it directly with [`Codec(T)`](https://github.com/tylergannon/json.zig) (supports bounded and recursive types, discriminator-first declaration-order JSON, exact single-block allocation, and path diagnostics — no third-party JSON Schema validator). Close the session on every exit and preserve both the primary error and any cleanup failure.
- **Parallel work.** Fan out over items with one child scope per callback. Return ordinary values, including failures the caller wants to count or retry. A caller can collect every result, cap active callbacks, or supply a stopping predicate. Refill available slots as work finishes.
- **Early completion.** Evaluate the predicate after each accepted result, before dispatching more work. On a match, keep exactly the results the predicate saw. Stop dispatch, cancel nested work in that group, discard late results and join all workers. Leave the parent and unrelated groups usable. If the input runs out first, return everything collected.

## Compiled sprint planner

Ship a [standalone example](../rust-index/sources/planner.md) a coding agent can drive from an existing chat. Give it a project, intent, saved Claude and Codex drafts, an optional Gemini draft and a destination. Each critic sees the intent and only the other authors’ drafts. Run the reviews in parallel, verify coverage of every assigned peer and report all failures by critic before involving the editor.

The editor sees the drafts and reviews. It may ask up to four questions in one JSONL exchange over stdin and stdout. Match answers by ID and skip an empty interview. A fresh editor turn produces a typed plan with tasks and acceptance checks. Stage readable Markdown for inspection. Publish exactly the approved bytes to a new destination. Decline or interruption leaves the candidate available. Refuse a changed candidate or an existing destination.

Keep prompts, role choices, interview, rendering and publication in the example. Approval controls publication. The caller separately chooses each agent’s access before work begins.

## Configuration and CLI

Use the existing [home configuration](../rust-index/sources/configuration.md) with straightforward `~/.agent/config.json` (`default`, `aliases`, `roles`, `routers`, plus Pi compaction settings) decoded via `Codec(T)`. Create private defaults without overwriting a file, validate settings and explain the selected provider, transport, model, effort, access and their sources without dispatch. Support roles, caller and provider defaults, model aliases, native IDs, Pi router profiles and literal native arguments where supported.

On every invocation (fresh, resume, or fork), resolve [access](../rust-index/sources/configuration.md) identically from explicit `--access`, `--role`, `"access"` in `~/.agent/config.json`, then `full`, and pass the resolved access explicitly to the provider for that turn. Sessions never store or enforce an access policy across turns. A role may narrow tools with an allow or deny list. Reject unsupported combinations before launch. Preserve the caller’s chosen access through reviews and structured turns.

The [CLI](../rust-index/sources/cli.md) uses the public library as a single process on `std.Io` (no `_turn` self-re-exec) with clean Zig ergonomics (`zig-clap` `0.13.0`, simple `--timeout` such as `300s`/`20m`/seconds — no `pflag` mimicry, Go `%q`/fractional-duration parsing, legacy `--mode`, or env-sniffer baggage). Accept a project, independent state directory, prompt, timeout and optional `--output-schema`. Print the answer on stdout and diagnostics, session ID and usable continuation command on stderr. Support resume, fork, close and **per-session Unix-socket live steering** (`agent steer <session-id> <message>` over `<session_dir>/steer.sock` returning a `Codec(SteerResponse)` receipt — replacing `--steer-file` 25ms polling). Handle signals, deadlines, `pgid = 0` + Linux `PR_SET_PDEATHSIG` child cleanup, opt-in `--cancel-on-stdin-eof`, and a zero-dependency OSC 7501 status seam when running inside a Rex block (`REX_BLOCK`).

## Session API

An embedder can start, resume, fork or close a [session](../rust-index/sources/sessions.md), observe incremental text and tool events, steer a live turn and request cancellation. Report whether a steer landed. Return the final turn outcome separately from progress, with native identity and provider-reported usage and cost when available. Distinguish an invalid schema, a completed but invalid answer, a definite failure and an uncertain outcome.

Give retained state one owner inside one clean private directory per session (`~/.agent/sessions/<id>/`: `owner.lock` via `flock`, atomic `session.json` with turn-level `idle | running | uncertain` state, linear `events.jsonl`, and `steer.sock` — no multi-tree `sessions/`+`runs/` sprawl). Checkpoint intent before dispatch and persist the outcome before allowing continuation. After a disconnect, reconcile with the native conversation or expose honest uncertainty. Never replay an unresolved assignment. Tell the caller separately whether it can resume and whether close confirmed release.

## Five routes

All five support start, continuation and close. Keep [provider differences](../rust-index/topics.md#choose-among-five-routes) visible through both interfaces.

| Route | Caller-visible contract |
| --- | --- |
| Codex CLI | Direct JSONL execution, retained thread and rollout archival. Full, workspace or read-only access. No fork or live steer. |
| Codex app-server | Share a daemon over a simple bounded UDS WebSocket client (`dusty.WebSocketClient` + bounded inbound queue + JSON-RPC `id` map + honest `DeliveryUncertain`), isolate threads, fork, steer and [recover interrupted connections](../rust-index/sources/app-server-recovery.md). Support all three access levels. Closing an owned thread leaves other clients running. |
| Claude Code | Preserve native login and expose user settings, built-in tool filters, nested tool progress, fork and live input. Full or read-only access. |
| Antigravity | Run `agy` with full access. Steer by interrupting and continuing the same conversation. No headless fork. |
| Pi | Run in process with full or read-only access, tool filters, independent copy-on-fork sessions and steering receipts on consumption. |

## Embedded Pi

Own the [model and tool loop](../rust-index/sources/pi-loop.md) in the Zig process. Discover Diffusion capabilities or use a custom Chat Completions router. Stream text, reasoning and tool arguments across fragmented responses. Scope credentials to the intended endpoint. A turn may need several model requests after tool results arrive.

Support lean [workspace tools](../rust-index/sources/pi-tools.md) preserving full real capability: streaming `read` with magic-byte image detection (base64 for vision), native `ls`, `rg --json` / `fd` search, multi-edit `edit` with CRLF/BOM preservation and concise span hunks, `write`, and direct `std.process.spawn` `bash` (`pgid=0`, tail truncation + 1 MiB redacted spill). Intersect the active registry with access and role restrictions. Load `AGENTS.override.md` > `AGENTS.md` > `CLAUDE.md` project instructions and `.pi/skills` frontmatter metadata, read skill bodies on demand and preserve captured context on resume. Retain copy-on-fork linear JSONL [history](../rust-index/sources/pi-history.md) (trimming incomplete trailing tool batches on fork), run single-call compaction at clean user turn starts, and enforce crash/mutation safety via turn-level `idle | running | uncertain` state and in-turn mutation flags so recovery cannot repeat an unresolved or completed mutation.

## Parity and library alignment

The [Zig architecture and library alignment plan](../../zig/docs/architecture-and-libraries.md) holds the full empirically verified dependency matrix, `z-kit` alignment notes, and embedded Pi build-vs-borrow breakdown. Key decisions governing this chapter:

- **Nuanced product parity, zero quirk-for-quirk parity.** Match the union of Go and Rust product capabilities, `~/.agent/config.json`, provider wire protocols, and clean JSON contracts (union discriminator first, remaining fields in declaration order — provided by [`tylergannon/json.zig`](https://github.com/tylergannon/json.zig)). Reject Go/Rust internal and CLI quirk mimicry.
- **Owned typed validation.** Typed Zig structs are validated directly by [`Codec(T)`](https://github.com/tylergannon/json.zig) (re-exported via `agent.codec` in [zig/src/root.zig](../../zig/src/root.zig)), not a third-party JSON Schema validator. `h0rv/jsonschema.zig` (`d7fa765`) is deferred as an optional drop-in only if CLI `--output-schema` later needs local validation of arbitrary user-supplied schema strings.
- **Unified HTTP/SSE/WS/UDS layer with `z-kit`.** Adopt `lalinsky/dusty` (`ac5e6c0`, `-Dtls=ztls -Dcompression=true`, `std.Io`-native, no `zio` required) behind thin domain adapters (`transport/sse.zig`, `transport/ws_unix.zig`) for both `agent-harness` and `z-kit` (the Zig rebirth of `tylergannon/skgo`). This commits binaries to `link_libc = true` (`llhttp` + AWS-LC) while avoiding Zig `0.17.1`'s broken `std.http.Client.connectUnix` and `std.http.Server` limits, and shares `Codec(T)`, JSON-RPC 2.0, SSE helpers, process-group/UDS IPC, CLI/signal handling, `std.crypto`, and typed config validation across both repos.
- **Minimal verified Zig 0.17.1 dependencies (only two external packages).** Alongside `lalinsky/dusty` (`ac5e6c0`), adopt only `Hejsil/zig-clap` pinned to **`0.13.0`** (`1653611`, not `main`). Matching upstream Pi, Pi's `grep` and `find` tools shell out to `rg` (`rg --json`, decoded directly with `Codec(T)`) and `fd` on `PATH` — keeping zero retained search RSS in-process and avoiding extra regex/glob dependencies (`regex.zig` and `zlob` were spike-verified but are not needed).
- **Zig-first runtime simplifications.** Single-process `std.Io` CLI with zero Rex dependency and a tiny (~30–50 LOC) OSC 7501 `REX_BLOCK` seam (no `_turn` self-re-exec); one private directory per session (`~/.agent/sessions/<id>/{owner.lock,session.json,events.jsonl,steer.sock}`); per-session UDS live steering (`agent steer <id> <msg>` + `Codec(SteerResponse)` receipt, with `$XDG_RUNTIME_DIR`/`/tmp` + `steer.addr` fallback for `sun_path` > 96B, working locally and over Rex); simple bounded Codex app-server UDS WS client (no 8-bucket QoS router); straightforward `Codec(T)` `~/.agent/config.json` + simple `--timeout`.
- **Clean Zig 0.17.1 embedded Pi.** Do **not** port `joelreymont/pz` (`83aa0ae`, Zig 0.15.1, macOS-only sandbox, OpenAI Responses API, sequential loop) as a base; harvest only ~250–350 LOC of pure-Zig helpers (confined atomic storage, `ensureStableFile`, `pgid=0` teardown, frontmatter parser, file-op tracking) and write a clean **~2.4k–3.2k LOC** Zig 0.17.1 Pi natively on `std.Io` + `dusty` + `Codec(T)` + `rg`/`fd`, using copy-on-fork linear JSONL history, turn-level crash/mutation safety, single-call turn-start compaction, and lean tools preserving 100% real capability. Use `vercel-labs/fx` (Zig `0.17.1`, 0 deps) as a Mission Control worked-example reference for `std.Io` idioms.

## Ownership and concurrency

Develop on Bob with [Zig 0.17.1](../../zig/.zigversion). Follow the [three promises](../../zig/README.md#three-promises). Allocate by lifetime, communicate by value and join before returning. A retained event or review must own its bytes after the producer reuses its buffer. Bound queued bytes and define what a slow reader observes. Keep worker management inside the library.

[Andrew Kelley’s example 7](https://codeberg.org/andrewrk/async-io-examples/src/commit/3b2e8ec165172e9115ee23383481df7d3caf0ff5/example7.zig#L6-L23) shows why cancellation still needs result cleanup. A late worker may return allocated bytes. Give each result one owner who transfers or frees it exactly once.

## Sprint horizon

- **Done (Sprints 0014–0018):** Clean-sheet comptime `Codec(T)` with recursive types (`$defs`/`$ref`), single exact-block allocation, discriminator-first declaration-order encoding, and diagnostic paths.
- Establish the pinned Zig 0.17.1 dependency foundation (`zig-clap` `0.13.0`, `dusty` `ac5e6c0`), `Codec(T)` `~/.agent/config.json` + `--explain` + simple `--timeout`, `~/.agent/sessions/<id>/` store (`owner.lock`, atomic `session.json`, linear `events.jsonl`), `steer.sock` + `agent steer`, single-process CLI with OSC 7501 `REX_BLOCK` seam, public `Session` API, and Codex CLI route.
- Exercise typed workflows (`Scope`, `Codec(T)` turns, `fan_out` with early completion) and the compiled sprint planner early.
- Complete the remaining native routes (simple bounded Codex app-server over `dusty` UDS WS + honest `DeliveryUncertain`, Claude Code, Antigravity) and the clean Zig 0.17.1 embedded Pi runtime (`dusty` SSE, Chat Completions + `/models`, parallel tool loop with steering receipts, lean workspace tools + `rg --json`/`fd`, copy-on-fork linear history + turn-level crash safety + single-call compaction, instructions/skills).
- Qualify the Zig library and executable independently on Bob and macOS, establish Zig release/install paths, and transition the distributed `agent` CLI to Zig.

## Chapter acceptance

| Demonstration | Evidence required |
| --- | --- |
| Run a real project | Use the Zig CLI to start, resume and close on each route. Verify native identity, access and supported branches and steering. Show rejected settings cause no dispatch. |
| Embed the library | From a separate Zig project, observe Pi using a tool, steer it and obtain the final result. Interrupt after a recorded effect and verify recovery never repeats it. |
| Compose a workflow | Drive the planner through review, interview and approval. Verify exact publication and refusal cases. Separately stop at two successful reviews while a third worker is held open. Prove the call waits and the accepted results survive cleanup. |
| Qualify the build | Exercise a stalled reader, lost acknowledgement, credential isolation and repeated close cycles. Measure retained memory, handles and worker lifetimes on Bob. Record the revision, compiler, artifact digest and separate fixture and live results. |

## Non-goals and sprint planning

Frontends, hosted orchestration, restartable workflow execution, direct Rex daemon coupling, migration of existing Go or Rust session stores, quirk-for-quirk Go or Rust parity (such as `_turn` self-re-exec, `--steer-file` polling, in-file v3 DAG history, multi-tree session stores, `pflag` parsing quirks, Go `%q`/fractional-duration formatting, legacy `--mode` flags, or internal transcript/diff mimicry), and third-party JSON Schema validation for typed Zig structs are outside this chapter. Zig owns its public API and release schedule.

Use the [Rust feature inventory](../rust-index/topics.md) at `8bbae0d` for product behavior and provider wire-protocol evidence (not internal implementation parity), and follow the [Zig architecture and library alignment plan](../../zig/docs/architecture-and-libraries.md). Before designing each feature, follow the [worked-example method](../../zig/README.md#before-each-feature) and check the pinned Zig sources and tests. State what fits or where the search came up empty. Sprint documents and the [sprint ledger](../sprints/ledger.yaml) own sequence and status. Update the [feature grid](../../README.md#implementations-and-features) as capabilities become available.
