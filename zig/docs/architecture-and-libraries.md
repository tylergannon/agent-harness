# Zig 0.17.1 Architecture & Library Alignment Plan

Status: **active** · Pinned compiler: [Zig 0.17.1](../.zigversion) · Target hosts: Bob (`x86_64-linux`) + macOS `arm64`

This document defines the Zig-specific architectural rules, three-layer component boundaries, verified pure-Zig dependency stack, technical findings, and embedded Pi build-vs-borrow strategy for [CHAPTER-0002](../../docs/chapters/CHAPTER-0002-headless-zig-harness.md). Workflow semantics, Gimbal heritage, and the Phase 1 Rex contract live in [workflow-and-rex.md](workflow-and-rex.md), with empirical Rex Preview observations in [rex-api-rev41-notes.md](rex-api-rev41-notes.md).

## 1. Strategic Direction & Locked Zig Constraints

- **Zig 0.17.1 is the leading ("tip") implementation.** Go and Rust remain supported in this repository, while active forward development centers on Zig. Once Zig reaches best-in-class capability, qualification, and memory characteristics, it will become the distributed `agent` CLI.
- **100% pure Zig, zero `libc` on Linux, zero C networking dependencies.** `agent-harness/zig` links zero `libc` and zero dynamic libraries on Linux (macOS links the OS system library as required by the platform), with zero C networking libraries and zero third-party JSON Schema validators on either platform.
- **No VTable objects.** Never build `*anyopaque` + vtable structs or hand-rolled dynamic trait objects. Use a closed tagged union + `switch` for closed runtime dispatch (such as Layer 1's `Driver` union across providers + `tape`, and Layer 2's `Sink` union), and comptime duck typing only at outer substitution boundaries where genuinely needed.
- **Use `std.Io` by default.** Do not drop to raw OS syscalls (`std.os.linux.*`, raw `poll`, `wake_fd`, etc.) for anything Zig `0.17.1` `std.Io` already handles natively. Drop to OS syscalls only when genuinely needed for a kernel guarantee `std.Io` cannot express, isolate them at the platform edge, and never leak raw OS descriptors into public APIs.
- **Nuanced product parity, zero quirk-for-quirk parity.** Match the union of Go and Rust product capabilities, `~/.agent/config.json`, provider wire protocols (Codex CLI JSONL, Codex app-server UDS WebSocket JSON-RPC, Claude Code, Antigravity `agy`, and embedded Pi Chat Completions + Diffusion `/models`), and clean JSON contracts (union discriminator first, remaining fields in declaration order — provided by [`tylergannon/json.zig`](https://github.com/tylergannon/json.zig)). Reject Go/Rust CLI parser quirks, `_turn` self-re-exec, `--steer-file` polling, and internal transcript/store layouts.
- **Three ownership and concurrency promises.** Every Zig component upholds the [three promises](../README.md#three-promises): allocate by lifetime, communicate by value, and join every started worker before returning on every exit path (including errors and cancellation).

## 2. Verified Pure-Zig 0.17.1 Dependency Stack

Keep external Zig dependencies to **two** pinned pure-Zig packages in [build.zig.zon](../build.zig.zon) plus two standard CLI search tools on `PATH`.

### Adopted Stack

| Component | Pin / Source | License | Zig 0.17.1 Status | Libc / C Deps | Role |
| --- | --- | --- | --- | --- | --- |
| [`tylergannon/json.zig`](https://github.com/tylergannon/json.zig) | Pinned in [build.zig.zon](../build.zig.zon) | MIT | **PASS** — comptime `Codec(T)` + `Map(V)` + JSON Schema writer (0 leaks) | None (pure Zig) | Project-owned typed struct decoding, declaration-order encoding (discriminator first), diagnostics, and closed JSON Schema emission (`@import("codec")`, re-exported as `agent.codec`). Replaces third-party JSON Schema validators for typed Zig structs. |
| [`Hejsil/zig-clap`](https://github.com/Hejsil/zig-clap) | **`0.13.0`** (`1653611`) — **NOT `main`** | MIT | **PASS** on `0.13.0` (0 leaks); **`main` (`dd42665`) FAILS** on `0.17.1` | None (pure Zig) | CLI flag and argument parsing. Keep pinned to `0.13.0` while on Zig `0.17.1`. |
| **Zig `0.17.1` standard library** | Pinned [`.zigversion`](../.zigversion) | MIT | Built-in | None (pure Zig) | `std.Io` concurrency/cancellation/files, `std.http.Client` + `std.crypto.tls.Client` (TLS 1.3/1.2 + PQ `x25519_ml_kem768`, automatic redirects disabled for credential isolation) for embedded Pi HTTPS/SSE, `std.Io.net.UnixAddress` for UDS transport, and `std.crypto`. |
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
  - **Use `std.Io` natively:** `flock` (`File.tryLock`), `O_NOFOLLOW` (`follow_symlinks = false`), atomic temp-file write + `File.sync` + `Atomic.{link,replace}`, `base_dir.statFile`, `io.checkCancel()`, `io.randomSecure`, `Io.Clock.{awake,real}`, `Io.Group.concurrent`, and `Io.Select(U)`. Never plumb raw `wake_fd` or `stdin_eof_fd` descriptors through public APIs.
  - **Platform-edge syscalls only where `std.Io` lacks the kernel guarantee:** (1) `transport/proc.zig` process supervision (`PR_SET_PDEATHSIG` + `getppid()` race check, `err_pipe` pre-exec boundary, `setpgid`, `waitid(WNOWAIT)` + `-pgid` `SIGKILL` escalation, single reap, child env allowlist) bridged cleanly into `std.Io` cancellation; (2) `store.zig` confinement checks (`uid`/`dev` ownership and directory `fsync`); and (3) `cli/signals.zig` async-signal-safe `sigaction` self-pipe strictly at the CLI edge. Qualify Linux and macOS separately.
- **`Codec(T)` wire-vs-resource error boundary:** `Codec(T).decodeWithWorkspace(result_alloc, &ws, raw, &diag)` allocates decoded strings/slices into a single exact aligned block in `result_alloc` (never borrowing from `raw` or `ws`). `codec.Diagnostic` fields (`reason`, `offset`, `path`) are `undefined` on `codec.ResourceError` (`OutOfMemory`, `PlanFull`, `DepthLimit`, `ProbeLimit`, `SizeOverflow`, `Inconsistent`) — only read `diag` on `WireError`, copy `diag.path` before stack segment storage unwinds, and never trigger corrective model turns on local resource errors.
- **`z-kit` boundary:** `z-kit` owns its own HTTP server and UI in its own repository (and makes its own networking choices). Across the boundary, align solely on shared [`tylergannon/json.zig`](https://github.com/tylergannon/json.zig) wire conventions (union discriminator first, declaration order, optional null-key omission when declared) and versioned headless JSON artifacts — zero server, UI, or C networking code inside `agent-harness`.

## 4. Strict Three-Layer Architecture & Boundaries

Separating pure provider execution from durable session storage and workflow orchestration eliminates the Layer-1/Layer-2 seam leaks observed in Go and in earlier workflow prototypes:

```mermaid
flowchart TB
  L2A["Layer 2A: Workflow API (zig/src/workflow/)<br/>Concrete non-generic Run, Scope, Session, Context,<br/>fanOut (std.Io.Select), wire repair, cmd/check, run.jsonl"]
  L2B["Layer 2B: CLI & User Config (zig/src/cli/ + config.zig)<br/>~/.agent/config.json, zig-clap 0.13.0, unified --session/--steer,<br/>signals, stdin-EOF watcher, OSC 7501 REX_BLOCK seam"]
  RET["Retained Session Service (zig/src/retained.zig + store.zig)<br/>~/.agent/sessions/&lt;id&gt;/ (0700): owner.lock, confined atomic session.json,<br/>events.jsonl, runtime steering socket, crash recovery"]
  L1["Layer 1: Pure Agent Harness (zig/src/harness/)<br/>Store-free Session, closed Driver = union(enum) + switch<br/>(codex_exec, codex_app_server, claude, agy, pi, tape),<br/>value Continuation snapshots, runTurn / runTurnTyped(T),<br/>steer / fork / detach / close / deinit, std.Io cancel, catalog"]

  L2A --> L1
  L2A -. "optional durable sessions" .-> RET
  L2B --> RET
  RET --> L1
```

| Layer / Component | Responsibility & Hard Boundary |
| --- | --- |
| **Layer 1 — Pure Agent Harness (`zig/src/harness/`)** | Owns provider transports, supervision (`transport/proc.zig`), RPC/SSE/UDS-WS, rollout folding, and the closed tagged union `Driver = union(enum) { codex_exec, codex_app_server, claude, agy, pi, tape }` + `switch`. Exposes store-free `Session` lifecycle (`runTurn`, single-pass `runTurnTyped(T)` via `Codec(T).decodeWithWorkspace`, `steer -> SteerResult{landed}`, `fork`, `detach`, `close`, `deinit`), value-based `Continuation` snapshot/restore (zero file I/O), required per-turn `Access` (no `.full` default), streaming `Event` + `NativeRef` + dedicated durability milestone callbacks, `std.Io`-only cancellation, and zero-alloc comptime `catalog.zig`. **Never imports `config.zig` or `store.zig`; never retries.** |
| **Retained Session Service (`zig/src/retained.zig` + `store.zig`)** | Owns one private directory per retained session (`~/.agent/sessions/<id>/`, `0700`): `owner.lock` (`flock`), `O_NOFOLLOW`-confined atomic `session.json` (persisting Layer-1 `Continuation` snapshots + turn-level `idle \| running \| uncertain` state), linear `events.jsonl`, durable follow-up admission, and a **single short runtime steering socket path always recorded in the session directory** (no dual primary/fallback socket scheme). Persists intent before dispatch and outcome before continuation. |
| **Layer 2A — Workflow API (`zig/src/workflow/`)** | Pure orchestration built strictly on Layer 1's concrete closed `Driver` union (including `tape`). Exposes concrete non-generic `Run`, pointer-stable tombstoned `*Scope` and `*Session`, lexical context (`set`/`setJson`, all visible by default), bounded 3-attempt wire-error repair, `fanOut` (`std.Io.Group.concurrent` + `std.Io.Select(U)`), `cmd`/`check` (via `transport/proc.zig` supervised byte-capture), and streaming `run.jsonl` (`Sink = union(enum)`). **Never defines parallel `Driver`, `Outcome`, or `Event` types; never imports `config.zig`, `store.zig`, or `providers/`.** See [workflow-and-rex.md](workflow-and-rex.md). |
| **Layer 2B — Single-Process CLI (`zig/src/cli/` + `config.zig`)** | Runs as one pure-Zig executable (no `_turn` self-re-exec) using `zig-clap` `0.13.0`, `Codec(T)` `~/.agent/config.json` (`default`, `providers`, `callers`, `access`, `aliases`, `roles`, `router`/`routers`, Pi compaction settings), simple duration parsing (`300s`/`20m`/seconds), unified `--session` / `--steer`, `--prompt-file`, `--output-schema`, atomic `--result-file`, CLI-edge signal/stdin-EOF bridges to `std.Io` cancel, and an optional zero-dep OSC 7501 `REX_BLOCK` status seam. |
| **Optional Rex Adapter (Above Layer 2)** | Zero Rex dependency in `agent` core. Executes Phase 1 explicitly targeted remote agent turns over Rex detached blocks with file-based results and label reconciliation. See [workflow-and-rex.md](workflow-and-rex.md#4-distributed-execution-via-rex-phase-1) and [rex-api-rev41-notes.md](rex-api-rev41-notes.md). |

## 5. Embedded Pi Strategy (Pure Zig 0.17.1)

Embedded Pi is built natively in pure Zig `0.17.1` (~2,400–3,200 prod LOC, Linux + macOS native from day one) on `std.Io` + `std.http.Client`/`std.crypto.tls.Client` + `Codec(T)` + `rg`/`fd` subprocesses. We do **not** port `joelreymont/pz` (`83aa0ae`) as a base; we reference only ~250–350 LOC of targeted pure-Zig helper patterns:

| Pi Subsystem | Targeted Reference (`pz` `83aa0ae`) | Clean Pure-Zig 0.17.1 Plan (Est. Prod LOC) |
| --- | --- | --- |
| **Workspace tools** (`read`, `write`, `edit`, `bash`, `grep`, `find`, `ls`) | `fs_secure.zig` (`O_NOFOLLOW` + `nlink==1`, `0700`/`0600`), `path_guard.zig` (`ensureStableFile`), `bash.zig` (`pgid=0`), `utf8.zig` lossy sanitizer (~120 LOC). | **~650–850 LOC**: `read` (2k lines / 50 KiB window, magic-byte image base64 ≤256 KiB), `edit` (multi-edit with uniqueness/non-overlap/CRLF/BOM preservation), `write`, `bash` (direct supervised spawn, `pgid=0`, 300s cap, tail truncation + 1 MiB redacted spill), `rg --json` (decoded via `Codec(T)`), `fd`, and native `ls` (500 entries / 50 KiB). |
| **LLM client, SSE, Chat Completions & `/models`** | Optional small reference: capped retry backoff and JSON error message extraction. | **~600–800 LOC** on pure-Zig `std.http.Client` + `std.crypto.tls.Client` (automatic redirects disabled for credential isolation) + `Codec(T)` for fragmented tool args, multi-line SSE, Diffusion `/models` discovery + fallback catalog, and credential redaction. |
| **Agent loop, parallel tools, steering w/ receipts** | None. | **~450–600 LOC** on `std.Io` (`Io.Group.concurrent`, cancellation, deadlines), 4-slot parallel tool pool (`full` = `read,bash,edit,write`, `read-only` intersects `read,grep,find,ls`, reject `workspace`), call-order result emission, bounded steering FIFO with consumption receipts, and `Codec(T)` tool schemas. |
| **Linear history, copy-on-fork, compaction & crash safety** | `session_file.zig` orphan `.tmp` sweep, `compact.zig` (`escapeXml`, read/modified file tracking) (~175 LOC). | **~500–650 LOC**: copy-on-fork linear JSONL (trimming incomplete trailing tool batches on fork) + turn-level `idle \| running \| uncertain` state + in-turn mutation flags (no auto-retry after side effects; mid-mutation crash → `uncertain`) + single-call turn-start compaction (`16_384` reserve / `20_000` keep-recent, `<read-files>`/`<modified-files>` footer). |
| **Instructions (`AGENTS.md`/`CLAUDE.md`) & `.pi/skills`** | `core/skill.zig` frontmatter parser (8 KiB limit, metadata catalog, `O_NOFOLLOW`, on-demand body read; ~100 LOC). | **~200–300 LOC**: outermost-first 64-ancestor loader (`AGENTS.override.md` > `AGENTS.md` > `CLAUDE.md`, 128 KiB budget), `.pi/SYSTEM.md` & `.pi/APPEND_SYSTEM.md` (32 KiB, `O_NOFOLLOW`), and `.pi/skills/*/SKILL.md` catalog. |

Worked-example references for Mission Control's token cache per [Before each feature](../README.md#before-each-feature): pinned Zig `0.17.1` stdlib, `vercel-labs/fx` (Zig `0.17.1`, 0 deps — `std.Io` HTTP/SSE and process idioms), `Hejsil/zig-clap` (`0.13.0`), and targeted `joelreymont/pz` (`83aa0ae`) helpers only.

## 6. Current Landed State & Sequenced Delivery Roadmap

- **Landed on `dev`:**
  - **Sprints 0014–0018 & extraction:** [`tylergannon/json.zig`](https://github.com/tylergannon/json.zig) (`Codec(T)` with recursive `$defs`/`$ref`, single-block allocation, discriminator-first encoding, path diagnostics), pinned in [build.zig.zon](../build.zig.zon) alongside `Hejsil/zig-clap` `0.13.0` and the shared offline model catalog (`zig/src/catalog.zig`).
  - **Sprint 0019 foundation:** `~/.agent/config.json` (`--create-config`, `--explain`), per-turn `Access`, single-dir session store (`owner.lock`, `session.json`, `events.jsonl`), Linux `transport/proc.zig` supervision, Codex CLI (`codex-exec`) route, public `Store`/`Session` API, and single-process static `agent` CLI with OSC 7501 status reporting.
- **Next Sequenced Milestones:**
  1. **Slice 0 — Layer-1 Seam Refactor (hard prerequisite before Layer-2 workflow code):** Extract store-free `zig/src/harness/` with closed `Driver = union(enum)` (`codex_exec` + `tape`), `runTurnTyped(T)`, `fork`/`detach`/`steer` lifecycle surface, value-based `Continuation`, `std.Io`-only cancellation (bridging `proc.zig` cleanly and removing public `WakePipe`/`stdin_eof_fd`), and fixes for confirmed Sprint 0019 seam bugs.
  2. **Slice 1 — Lean Layer-2 Workflow Core (≤ 600–900 prod LOC):** Concrete non-generic `Run`, `*Scope`, `*Session`, lexical `Context`, concise wire repair, and streaming `run.jsonl` proven on Day 1 against both a real 2-turn live `codex_exec` conversation and an identical offline `Driver.tape` rehearsal.
  3. **Slice 2 — Concurrency, Commands & Planner:** `fanOut` (`std.Io.Group.concurrent` + `std.Io.Select(U)` with `max_concurrent`, `.until`, and zero-copy arena adoption), `cmd`/`check` (via `transport/proc.zig`), context spillover, and the compiled sprint planner.
  4. **Slice 3 — Remaining Native Routes, Embedded Pi, Rex Phase 1 & Qualification:** Unified CLI `--session`/`--steer` queueing + `--prompt-file`/`--result-file`, Codex app-server (pure-Zig UDS WS), Claude Code, Antigravity, pure-Zig embedded Pi, Phase 1 Rex remote execution, and independent Bob + macOS qualification before transitioning the distributed `agent` CLI to Zig.
