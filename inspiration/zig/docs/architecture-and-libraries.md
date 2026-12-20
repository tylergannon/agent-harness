# Zig 0.17.1 Architecture & Library Notes

Status: **working design notes** *(not immutable rules — revise freely when code or Zig `0.17.1` stdlib facts show a simpler path)* · Pinned compiler: [Zig 0.17.1](../.zigversion) · Target hosts: Bob (`x86_64-linux`) + macOS `arm64`

This document records the Zig dependency stack, verified Zig `0.17.1` findings, component boundaries (`AgentHarness`, `EventSink`, `SessionStore`, `agent` CLI, and `Workflow`), and embedded Pi plan for [CHAPTER-0002](../../docs/chapters/CHAPTER-0002-headless-zig-harness.md). `Workflow` design notes and the Phase 1 Rex contract live in [workflow-and-rex.md](workflow-and-rex.md), with empirical Rex observations in [rex-api-rev41-notes.md](rex-api-rev41-notes.md).

## 1. Strategic Direction & Zig Guidelines

- **Zig 0.17.1 is the leading ("tip") implementation.** Go and Rust remain supported in this repository, while active forward development centers on Zig. Once Zig reaches best-in-class capability, qualification, and memory characteristics, it will become the distributed `agent` CLI.
- **Lean pure-Zig dependency stack.** Zero C networking libraries and zero third-party JSON Schema validators on either platform. Keep OS-edge shims minimal and shared across POSIX targets instead of duplicating per-OS implementations.
- **Prefer closed tagged unions and simple comptime over VTable frameworks.** Enforced by code review judgment, never mechanical `rg` checks. Use closed tagged unions + `switch` or simple comptime generics wherever they produce the cleanest API.
- **Use `std.Io` by default, with clean comptime abstractions for genuine OS calls.** Use Zig `0.17.1` `std.Io` / `std.process` natively first. Put genuine OS-level guarantees behind clean comptime platform abstractions without duplicating shared POSIX logic, and never leak raw OS descriptors into public APIs.
- **Assume polite consumers.** Deliver provider events inline via a simple comptime `EventSink` (`onEvent(Event) void`) rather than mandatory cross-thread queues or stalled-consumer backpressure killers. Keep async queuing strictly opt-in if a caller ever needs it.
- **Nuanced product parity, zero quirk-for-quirk parity.** Match the union of Go and Rust product capabilities, `~/.agent/config.json`, provider wire protocols (Codex CLI JSONL, Codex app-server UDS WebSocket JSON-RPC, Claude Code, Antigravity `agy`, and embedded Pi Chat Completions + Diffusion `/models`), and clean JSON contracts (union discriminator first, remaining fields in declaration order — provided by [`tylergannon/json.zig`](https://github.com/tylergannon/json.zig)). Reject Go/Rust CLI parser quirks, `_turn` self-re-exec, `--steer-file` polling, and internal transcript/store layouts.
- **Three ownership and concurrency promises.** Follow the [three promises](../README.md#three-promises) pragmatically: allocate by real lifetime (run/turn/branch, not per-event arenas), communicate by value without needless synchronous deep-cloning, and join started workers before returning without inventing concurrent-teardown machinery for owner-only sequential scopes.

## 2. Verified Pure-Zig 0.17.1 Dependency Stack

Keep external Zig dependencies to **two** pinned pure-Zig packages in [build.zig.zon](../build.zig.zon) plus two standard CLI search tools on `PATH`.

### Adopted Stack

| Component | Pin / Source | License | Zig 0.17.1 Status | Libc / C Deps | Role |
| --- | --- | --- | --- | --- | --- |
| [`tylergannon/json.zig`](https://github.com/tylergannon/json.zig) | Pinned in [build.zig.zon](../build.zig.zon) | MIT | **PASS** — comptime `Codec(T)` + `Map(V)` + JSON Schema writer (0 leaks) | None (pure Zig) | Project-owned typed struct decoding, declaration-order encoding (discriminator first), diagnostics, and closed JSON Schema emission (`@import("codec")`, re-exported as `agent.codec`). Replaces third-party JSON Schema validators for typed Zig structs. |
| [`Hejsil/zig-clap`](https://github.com/Hejsil/zig-clap) | **`0.13.0`** (`1653611`) — **NOT `main`** | MIT | **PASS** on `0.13.0` (0 leaks); **`main` (`dd42665`) FAILS** on `0.17.1` | None (pure Zig) | CLI flag and argument parsing. Keep pinned to `0.13.0` while on Zig `0.17.1`. |
| **Zig `0.17.1` standard library** | Pinned [`.zigversion`](../.zigversion) | MIT | Built-in | None (pure Zig) | `std.Io` concurrency/cancellation/queues/files, `std.http.Client` + `std.crypto.tls.Client` (TLS 1.3/1.2 + PQ `x25519_ml_kem768`, automatic redirects disabled for credential isolation) for embedded Pi HTTPS/SSE, `std.Io.net.UnixAddress` for UDS transport, and `std.crypto`. |
| **`rg` & `fd` on `PATH`** | External CLI tools | MIT/Apache | Runtime subprocess | N/A | Embedded Pi `grep` (`rg --json`, decoded via `Codec(T)`) and `find` (`fd`), matching upstream Pi with zero retained search RSS in-process. |

### Evaluated & Rejected Candidates

| Candidate | Empirical Finding on Zig 0.17.1 | Verdict |
| --- | --- | --- |
| `lalinsky/dusty` (`ac5e6c0`) | Pulls vendored C `llhttp` (`link_libc = true` always) and C/asm `aws-lc` via `ztls`. | **Reject for `agent-harness`** — breaks the pure-Zig, zero-libc Linux commitment. Leave `dusty` to `z-kit`'s own repository. |
| `h0rv/jsonschema.zig` (`d7fa765`) | Draft 2020-12 runtime validator; unnecessary for typed Zig structs (`Codec(T)` owns typed validation; CLI `--output-schema` forwards natively and reports honest capability/validation status). | **Reject** — zero third-party JSON Schema validators. |
| `muhammad-fiaz/regex.zig`, `dmtrKovalenko/zlob`, `mnemnion/mvzr`, `xcaeser/glob.zig` | Unnecessary once Pi delegates search to `rg` and `fd` (`mvzr` also warns against ReDoS; `zlob` links libc). | **Reject / Not needed.** |
| `karlseguin/websocket.zig`, `nikneym/ws`, `karlseguin/http.zig` | Either TCP-only (cannot inject a Unix domain socket stream) or fails to compile on Zig `0.17.1`. | **Reject** — implement a minimal pure-Zig RFC 6455 WebSocket client directly over `std.Io.net.UnixAddress` for Codex app-server. |
| `joelreymont/pz` (`83aa0ae`) | Targets Zig `0.15.1`, macOS-only sandbox (`sandbox.zig:43`), OpenAI Responses API, sequential single-tool loop, and heavy TUI/audit coupling (~75%+ baggage). | **Reject as a base** — build embedded Pi natively in pure Zig `0.17.1`, harvesting only targeted ~250–350 LOC pure-Zig helper patterns. |

## 3. Verified Zig 0.17.1 Technical Findings

- **Unix domain socket WebSocket (`connectUnix` limitation):** `std.http.Client.connectUnix` fails to compile in Zig `0.17.1` (`Client.zig:1492,1511`), whereas `std.Io.net.UnixAddress` works directly. Codex app-server therefore uses a minimal pure-Zig RFC 6455 WebSocket client over `std.Io.net.UnixAddress` with a bounded inbound queue, a JSON-RPC `id` map, and honest `DeliveryUncertain` on disconnect or lost acknowledgement.
- **HTTPS + SSE for embedded Pi:** `std.http.Client` + `std.crypto.tls.Client` provides pure-Zig, zero-libc HTTPS streaming with automatic redirects disabled (`redirect_behavior = .unhandled` / zero cross-host credential forwarding) and explicit timeout/cancellation handling.
- **`std.Io`-by-default vs. platform-edge syscalls:**
  - **Use `std.Io` natively:** `flock` (`File.tryLock`), `O_NOFOLLOW` (`follow_symlinks = false`), atomic temp-file write + `File.sync` + `Atomic.{link,replace}`, `base_dir.statFile`, `io.checkCancel()`, `io.randomSecure`, `Io.Clock.{awake,real}`, `Io.Queue`, `Io.Group.concurrent`, and `Io.Select(U)` (remember `Select(U)` already embeds its own `Group` + `Queue`, and cancellation must use `cancelDiscard()` to avoid full-queue deadlocks). Never plumb raw `wake_fd` or `stdin_eof_fd` descriptors through public APIs.
  - **Genuine Zig `0.17.1` OS gaps isolated behind a single clean comptime platform abstraction in `zig/src/os.zig`:** Share common POSIX logic rather than duplicating per-OS files, keeping only the real OS deltas (~60 LOC for Linux vs. macOS): (1) directory `fsync` (`O_PATH` trap on Linux `openDir(.iterate = false)`; `F_FULLFSYNC` fallback on macOS); (2) supervised process-group spawn/teardown (Zig `0.17.1` `Threaded.zig:15627-15655` leaks pipes/zombie on child exec failure and lacks child signal reset, collision-safe `dup2`, `waitid(WNOWAIT)`, and `kill(-pgid)` — on macOS, avoid unserialized `pipe()` + `fcntl(FD_CLOEXEC)` + `fork()` races via `posix_spawn` or a fork lock); (3) `SignalTrap` (`sigaction` self-pipe preserving inherited `SIG_IGN` on `SIGHUP`/`SIGINT`); and (4) `waitReadable` for inherited `O_NONBLOCK` stdin pipes. Do **not** wrap `openDirNoFollow`, `mkdirAt`, `openFileNoFollow`, or `flock` in `os.zig` when `std.Io` already provides them natively. Above `os.ProcessGroup`, `transport/proc.zig` runs portably on native `std.Io` concurrent pipe tasks (`readStreaming` / `writeStreamingAll`, event-driven `idle_timeout_ms` watchdog, instant cancellation, and bounded post-exit drain on grandchild-held pipes).
- **`Codec(T)` wire-vs-resource error boundary:** `Codec(T).decodeWithWorkspace(result_alloc, &ws, raw, &diag)` allocates decoded strings/slices into a single exact aligned block in `result_alloc` (never borrowing from `raw` or `ws`). `codec.Diagnostic` fields (`reason`, `offset`, `path`) are `undefined` on `codec.ResourceError` (`OutOfMemory`, `PlanFull`, `DepthLimit`, `ProbeLimit`, `SizeOverflow`, `Inconsistent`) — check error membership without hardcoding a partial list, only read `diag` on `WireError`, copy `diag.path` before stack segment storage unwinds, and never trigger corrective model turns on local resource errors.
- **`z-kit` boundary:** `z-kit` owns its own HTTP server and UI in its own repository (and makes its own networking choices). Across the boundary, align solely on shared [`tylergannon/json.zig`](https://github.com/tylergannon/json.zig) wire conventions (union discriminator first, declaration order, optional null-key omission when declared) and versioned headless JSON artifacts — zero server, UI, or C networking code inside `agent-harness`.

## 4. Component Architecture & Boundaries

Each Zig component has one clear charter and strict dependency direction — keeping `AgentHarness` store-free, event delivery inline by default, `SessionStore` lean and provider-agnostic, and `Workflow` clean orchestration above `AgentHarness`:

```mermaid
flowchart TB
  WF["Workflow (zig/src/workflow/)<br/>Scope, Session, Context, fanOut (std.Io.Select), Codec(T) decode & wire repair,<br/>cmd/check, watchable run.jsonl"]
  CLI["agent CLI & Config (zig/src/cli/ + config.zig)<br/>~/.agent/config.json, zig-clap 0.13.0, std.Io.Select signal/stdin-EOF,<br/>OSC 7501 REX_BLOCK seam"]
  SS["SessionStore (CLI session persistence)<br/>~/.agent/sessions/&lt;id&gt;/ (0700), owner.lock, atomic session.json,<br/>events.jsonl"]
  AH["AgentHarness & Events (zig/src/agent_harness.zig + events.zig)<br/>Store-free closed tagged union (codex_exec; future codex_app/claude/agy/pi),<br/>single raw runTurn(req + optional schema), inline EventSink (11-variant Event),<br/>Continuation, std.Io-only cancel"]

  WF --> AH
  WF -. "optional durable sessions" .-> SS
  CLI --> SS
  SS --> AH
```

| Component | Responsibility & Boundary |
| --- | --- |
| **`AgentHarness` (`zig/src/agent_harness.zig`)** | Closed tagged union over supported upstream AI harnesses (`codex_exec` today; `codex_app`, `claude`, `agy`, `pi` next) dispatched via `switch`, delegating cleanly to each provider's own `runTurn`/`close` methods (no friend-class private-field mutation). Exposes **one** raw `runTurn(req + optional schema, sink)` seam (no duplicated `runTurnTyped(T)` across harnesses or drivers — typed `Codec(T)` decoding lives once above the seam in `Workflow` after raw usage is recorded), `capabilities`, `continuation`, idempotent `close`, and `deinit`. Requires explicit per-turn `Access` (no `.full` default). **Zero `~/.agent/` disk files** (only ephemeral `0600` temp `schema-*.json` files unlinked on `defer`); **never imports `config.zig`, `store.zig`, or `catalog.zig`; never retries.** |
| **`Events` & `EventSink` (`zig/src/events.zig`)** | Canonical **11-variant tagged-union `Event`** (`session_bound`, `step_started`, `step_ended`, `text_delta`, `reasoning_delta`, `tool_started`, `tool_progress`, `tool_finished`, `retry_scheduled`, `diagnostic`, `raw_native`) plus optional `NativeRef`. Delivered **inline** via a simple comptime duck-typed `EventSink` (`onEvent(event: Event) void`) borrowing slices from the provider's per-line scratch arena — zero mandatory cross-thread ring buffers, zero per-event heap arenas, zero background drainer threads, and zero stalled-consumer backpressure killers (assume polite consumers; keep async queues strictly opt-in if a caller ever needs one). |
| **`SessionStore` (CLI session store)** | Lean, provider-agnostic persistence shim above `AgentHarness` owning `~/.agent/sessions/<id>/` (`0700`): `owner.lock` (`flock`, `O_CLOEXEC`, never unlinked), `follow_symlinks = false` atomic `session.json` (turn-level `idle \| running \| uncertain` state, single inline `Continuation`, stateless per-turn access), best-effort `events.jsonl` append written inline via `EventSink`, crash recovery (`running -> uncertain`), and retryable `--close`. No background drainer threads, no `statx` TOCTOU theater, no production `FaultHooks`. |
| **`agent` CLI & Config (`zig/src/cli/` + `config.zig`)** | Single-process pure-Zig executable (no `_turn` self-re-exec) using `zig-clap` `0.13.0`, `Codec(T)` `~/.agent/config.json`, atomic `--create-config`, `--idle-timeout` inactivity duration parsing (default `10m`; no default blanket wall-clock turn timeout), `std.Io.Select` over signals (`os.SignalTrap`) + piped-stdin EOF (`os.waitReadable`), and an optional zero-dep OSC 7501 `REX_BLOCK` status seam. |
| **`Workflow` (`zig/src/workflow/`)** | Clean orchestration owning lexical `*Scope` and `*Session`, single-write context (`set`/`setJson`), `Codec(T)` decoding + bounded 3-attempt wire repair over single raw `runTurn`, bounded `fanOut` (`std.Io.Select` + `defer sel.cancelDiscard()`), `cmd`/`check`, and readable streaming `run.jsonl` with verdicts. See [workflow-and-rex.md](workflow-and-rex.md). |
| **Optional Rex Adapter (Above `Workflow`)** | Zero Rex dependency in `agent` core. Executes Phase 1 explicitly targeted remote agent turns over Rex detached blocks with file-based results and label reconciliation inside `LiveDriver`. See [workflow-and-rex.md](workflow-and-rex.md#4-distributed-execution-via-rex-phase-1) and [rex-api-rev41-notes.md](rex-api-rev41-notes.md). |

## 5. Embedded Pi Strategy (Pure Zig 0.17.1)

Embedded Pi is built natively in pure Zig `0.17.1` (Linux + macOS native from day one) on `std.Io` + `std.http.Client`/`std.crypto.tls.Client` + `Codec(T)` + `rg`/`fd` subprocesses, emitting the canonical 11-variant `Event` inline via `EventSink` with zero translation layer. We do **not** port `joelreymont/pz` (`83aa0ae`) as a base; we reference only targeted pure-Zig helper patterns:

| Pi Subsystem | Targeted Reference (`pz` `83aa0ae`) | Clean Pure-Zig 0.17.1 Plan (Est. Prod LOC) |
| --- | --- | --- |
| **Workspace tools** (`read`, `write`, `edit`, `bash`, `grep`, `find`, `ls`) | `fs_secure.zig` (`O_NOFOLLOW` + `nlink==1`, `0700`/`0600`), `path_guard.zig` (`ensureStableFile`), `bash.zig` (`pgid=0`), `utf8.zig` lossy sanitizer (~120 LOC). | **~650–850 LOC**: `read` (2k lines / 50 KiB window, magic-byte image base64 ≤256 KiB), `edit` (multi-edit with uniqueness/non-overlap/CRLF/BOM preservation), `write`, `bash` (direct supervised spawn, `pgid=0`, 300s cap, tail truncation + 1 MiB redacted spill), `rg --json` (decoded via `Codec(T)`), `fd`, and native `ls` (500 entries / 50 KiB). |
| **LLM client, SSE, Chat Completions & `/models`** | Optional small reference: capped retry backoff and JSON error message extraction. | **~600–800 LOC** on pure-Zig `std.http.Client` + `std.crypto.tls.Client` (automatic redirects disabled for credential isolation) + `Codec(T)` for fragmented tool args, multi-line SSE, Diffusion `/models` discovery + fallback catalog, and credential redaction. |
| **Agent loop, parallel tools, steering w/ receipts** | None. | **~450–600 LOC** on `std.Io` (`Io.Group.concurrent`, cancellation, deadlines), 4-slot parallel tool pool (`full` = `read,bash,edit,write`, `read-only` intersects `read,grep,find,ls`, reject `workspace`), call-order result emission, bounded steering FIFO with consumption receipts, and `Codec(T)` tool schemas. |
| **Linear history, copy-on-fork, compaction & crash safety** | `session_file.zig` orphan `.tmp` sweep, `compact.zig` (`escapeXml`, read/modified file tracking) (~175 LOC). | **~500–650 LOC**: copy-on-fork linear JSONL (trimming incomplete trailing tool batches on fork) + turn-level `idle \| running \| uncertain` state + in-turn mutation flags (no auto-retry after side effects; mid-mutation crash → `uncertain`) + single-call turn-start compaction (`16_384` reserve / `20_000` keep-recent, `<read-files>`/`<modified-files>` footer). |
| **Instructions (`AGENTS.md`/`CLAUDE.md`) & `.pi/skills`** | `core/skill.zig` frontmatter parser (8 KiB limit, metadata catalog, `O_NOFOLLOW`, on-demand body read; ~100 LOC). | **~200–300 LOC**: outermost-first 64-ancestor loader (`AGENTS.override.md` > `AGENTS.md` > `CLAUDE.md`, 128 KiB budget), `.pi/SYSTEM.md` & `.pi/APPEND_SYSTEM.md` (32 KiB, `O_NOFOLLOW`), and `.pi/skills/*/SKILL.md` catalog. |

Worked-example references for Mission Control's token cache per [Before each feature](../README.md#before-each-feature): pinned Zig `0.17.1` stdlib, `vercel-labs/fx` (Zig `0.17.1`, 0 deps — `std.Io` HTTP/SSE and process idioms), `Hejsil/zig-clap` (`0.13.0`), and targeted `joelreymont/pz` (`83aa0ae`) helpers only.

## 6. Current State & Sequenced Workstreams

- **Landed foundation:** [`tylergannon/json.zig`](https://github.com/tylergannon/json.zig) (`Codec(T)`), pinned `zig-clap` `0.13.0`, offline model catalog (`catalog.zig`), `~/.agent/config.json` + `--explain`, per-turn `Access`, `transport/proc.zig` on native `std.Io` with `--idle-timeout`, empirical `codex-cli 0.177.3` wire/sandbox/rollout handling, `agent` CLI (`std.Io.Select`, `O_NONBLOCK` stdin-EOF, `SIG_IGN`, OSC 7501), and `fake_codex.zig`.
- **Active seam resets before new features:**
  1. **Unified OS abstraction:** Consolidate duplicated Linux/macOS POSIX code into a single clean comptime platform abstraction, delete dead `os.fs` wrappers, and fix the macOS concurrent-spawn `pipe`/`fork` race.
  2. **Inline `EventSink` + single raw `runTurn` seam:** Delete mandatory `EventStream` queuing and `runTurnTyped` duplication; keep `events.zig` + inline `EventSink` and let `codex_cli.zig` own its own `runTurn`/`close` cleanly.
  3. **Clean `Workflow` core + real consumer:** Replace PR #77's `workflow/` with a clean, readable implementation (rich `run.jsonl`, verdicts, mandatory write-ahead `turn_started`, `Run`-arena results, owner-only `close()`, comptime prompts/keys/names, panic-on-misuse) proven against a real workflow consumer (sprint planner/critic).
- **Next feature workstreams:**
  1. **`fanOut` + `cmd`/`check` + spillover:** Bounded `fanOut` (`std.Io.Select` + `defer sel.cancelDiscard()` + `.until` + arena adoption), `Driver`-routed `cmd`/`check`, and sandbox-safe context spillover.
  2. **Multi-provider harnesses, unified `--session` CLI, Rex Phase 1 & qualification:** Collapse/simplify `SessionStore` so it is provider-agnostic, add `.codex_app` (pure-Zig UDS WS), `.claude`, `.agy`, and native embedded `.pi`, add unified `--session`/`--steer` + `--prompt-file`/`--result-file`, wire Rex Phase 1 remote execution into `LiveDriver`, and qualify Bob + macOS independently before transitioning the distributed `agent` CLI to Zig.
