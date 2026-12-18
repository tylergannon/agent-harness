# Zig 0.17.1 Architecture & Library Alignment Plan

Status: **active** · Pinned compiler: [Zig 0.17.1](../.zigversion) · Target hosts: Bob (`x86_64-linux`) + macOS `arm64`

This document defines the Zig-specific constraints, ownership promises, verified dependency decisions, high-level component boundaries and technical findings for [CHAPTER-0002](../../docs/chapters/CHAPTER-0002-headless-zig-harness.md). Product capabilities and chapter acceptance live in [CHAPTER-0002](../../docs/chapters/CHAPTER-0002-headless-zig-harness.md); workflow semantics and the Rex Phase 1 boundary live in [workflow-and-rex.md](workflow-and-rex.md); the immediate next workflow deliverable is specified in [first-workflow-slice-plan.md](first-workflow-slice-plan.md).

## 1. Strategic Direction & Zig Constraints

- **Zig 0.17.1 is the leading ("tip") implementation.** Go and Rust remain supported in this repository, while active forward development centers on Zig. Once Zig reaches best-in-class capability, qualification and memory characteristics, it will become the distributed `agent` CLI.
- **100% pure Zig, zero C networking dependencies, zero `libc` on Linux.** `agent-harness/zig` links zero `libc` and zero dynamic libraries on Linux (macOS links the OS system library as required by the platform), with zero C networking or third-party schema dependencies on either platform.
- **Nuanced product parity, zero quirk-for-quirk parity.** Match the union of Go and Rust product capabilities, `~/.agent/config.json` semantics, provider wire protocols and clean JSON contracts (union discriminator first, remaining fields in declaration order), without porting legacy Go/Rust CLI parser quirks, process self-re-exec, polling steer files or internal transcript/store layouts.
- **Three ownership and concurrency promises.** Every Zig component upholds the [three promises](../README.md#three-promises): allocate by lifetime, communicate by value and join every started worker before returning on every exit path (including errors and cancellation).
- **Standalone project-owned JSON codec.** The Zig JSON codec landed in Sprints 0014–0018 is being extracted in parallel (`extract_json_codec`) into a standalone **project-owned** Zig library package. Once extracted, `zig/build.zig` remains owned by `agent-harness/zig` and imports the codec strictly as a named Zig module dependency (distinct from third-party dependencies), so harness and workflow code never rely on an in-tree codec directory layout (and existing `src/*.zig` links in `zig/README.md` and `AGENTS.md` update with the extraction merge). Coordinate dynamic map/alias decoding (`providers`, `callers`, `access`, `aliases`, `roles`, `router`/`routers` in `~/.agent/config.json`) with that extraction rather than assuming closed-struct decoding covers dynamic keys.

## 2. Verified Dependency Decisions

Keep third-party Zig dependencies to **one** pure-Zig package plus two standard CLI search tools on `PATH`.

### Adopted Stack

| Component | Pin / Source | License | Zig 0.17.1 Status | Libc / C Deps | Role |
| --- | --- | --- | --- | --- | --- |
| **Project-owned Zig JSON codec** | Extracted in parallel (`extract_json_codec`), imported as named module | Project-owned | **PASS** on Zig `0.17.1` | None (pure Zig) | Owned typed struct decoding, declaration-order encoding (discriminator first), diagnostics and closed JSON Schema emission. Replaces third-party JSON Schema validators for typed Zig structs. |
| [`Hejsil/zig-clap`](https://github.com/Hejsil/zig-clap) | **`0.13.0`** (`1653611`) — **NOT `main`** | MIT | **PASS** on `0.13.0` (0 leaks); **`main` (`dd42665`) FAILS** on `0.17.1` | None (pure Zig) | CLI flag and argument parsing. Keep pinned to `0.13.0` while on Zig `0.17.1`. |
| **Zig `0.17.1` standard library** | Pinned [`.zigversion`](../.zigversion) | MIT | Built-in | None (pure Zig) | Async I/O, HTTPS/TLS client (with automatic redirects disabled for credential isolation), Unix domain sockets, child process management and crypto primitives. |
| **`rg` & `fd` on `PATH`** | External CLI tools | MIT/Apache | Runtime subprocess | N/A | Embedded Pi `grep` (`rg --json`) and `find` (`fd`), matching upstream Pi without adding regex/glob packages. |

### Evaluated & Rejected Candidates

| Candidate | Empirical Finding on Zig 0.17.1 | Verdict |
| --- | --- | --- |
| `lalinsky/dusty` (`ac5e6c0`) | Pulls vendored C `llhttp` (`link_libc = true` always) and C/asm `aws-lc` via `ztls`. | **Reject for `agent-harness`** — breaks the pure-Zig, zero-libc binary commitment. Leave to `z-kit`'s own repository. |
| `muhammad-fiaz/regex.zig`, `dmtrKovalenko/zlob`, `mnemnion/mvzr`, `xcaeser/glob.zig` | Unnecessary once Pi delegates search to `rg` and `fd` (`mvzr` also warns against ReDoS; `zlob` links libc). | **Reject / Not needed.** |
| `karlseguin/websocket.zig`, `nikneym/ws`, `karlseguin/http.zig` | Either TCP-only (cannot inject a Unix domain socket stream) or fails to build on Zig `0.17.1`. | **Reject** — implement a minimal pure-Zig RFC 6455 client directly over Unix domain sockets for Codex app-server. |
| `joelreymont/pz` (`83aa0ae`) | Targets Zig `0.15.1`, macOS-only sandbox, OpenAI Responses API, sequential single-tool loop and heavy TUI/audit coupling. | **Reject** — build embedded Pi natively in pure Zig `0.17.1`. |

## 3. Verified Zig 0.17.1 Technical Findings

- **Unix domain socket HTTP/WebSocket:** Zig `0.17.1`'s built-in HTTP client does not reliably connect over Unix domain sockets (`connectUnix` limitation), so Codex app-server should run a small pure-Zig RFC 6455 WebSocket client directly over a Unix domain socket stream with bounded inbound buffering and explicit delivery-uncertainty reporting.
- **Process supervision and OS differences:** Zig `0.17.1`'s `std.process` exposes process-group selection (`pgid`), not a cross-platform parent-death signal option. Require the behavioral guarantee (every spawned child process group is cleanly terminated and reaped on timeout, cancellation or signal exit) and qualify Linux and macOS separately rather than prescribing a single syscall in the architecture doc.
- **Codec error boundary:** The Zig JSON codec cleanly separates wire/validation errors (with byte offset and path diagnostics) from local resource errors (`OutOfMemory`, depth/size limits). Workflow and session layers must treat wire errors and resource errors differently so local resource failures never trigger corrective model calls.
- **`z-kit` boundary:** `z-kit` owns its own HTTP server and UI in its own repository. Across the boundary, align solely on shared JSON wire conventions (union discriminator first, declaration order, optional null-key omission when declared) and versioned headless JSON artifacts—zero server or UI code inside `agent-harness`.

## 4. Architectural Boundaries & Runtime Design Choices

Keep internal file splits and module layouts free to evolve during implementation; commit only to these component boundaries and runtime simplifications:

| Component | Responsibility & Boundary |
| --- | --- |
| **Configuration & access resolution** | Reads `~/.agent/config.json` (`default`, `providers`, `callers`, `access`, `aliases`, `roles`, `router`/`routers`, Pi compaction settings), resolves effective provider/model/effort/access, explains choices with zero dispatch and enforces continuation access non-escalation. |
| **Durable session store & admission** | Owns one private directory per session with exclusive ownership locking, atomic state persistence (intent before dispatch, outcome before continuation) and durable follow-up admission. Uses a **single short runtime socket location always recorded in the session directory** for live steering (no dual primary/fallback socket scheme). Every acknowledged submission has a guaranteed owner or recoverable disposition, verified under concurrency race tests. |
| **Single-process CLI & supervision** | Runs as one pure-Zig executable (no self-re-exec trampoline) with simple duration parsing (`300s`/`20m`/seconds), unified `--session` / `--steer`, file-based prompt/result I/O (`--prompt-file`, `--output-schema`, `--result-file`), clean child process-group teardown and an optional, non-gating OSC 7501 status seam (zero Rex dependency in core). |
| **Transport layer** | Encapsulates local child process groups, pure-Zig HTTPS/SSE with automatic redirects disabled (credential isolation) and pure-Zig RFC 6455 WebSocket over Unix domain sockets. |
| **Provider routes & embedded Pi** | Implements the five routes (Codex CLI, Codex app-server, Claude Code, Antigravity, embedded Pi) with explicit capability gating and clean rejection of unsupported operations. Embedded Pi is staged independently and matches [upstream Pi tool, instruction, skill, history and compaction behavior and safety limits](../../docs/rust-index/sources/pi-loop.md) ([tools](../../docs/rust-index/sources/pi-tools.md), [history](../../docs/rust-index/sources/pi-history.md)) natively in pure Zig. |
| **Workflow engine** | Layered cleanly above the session boundary through a compile-time duck-typed driver interface (zero runtime vtables), enabling identical compiled workflow functions to run offline against scripted outcomes or live against native sessions. See [workflow-and-rex.md](workflow-and-rex.md). |
| **Optional Rex adapter** | Layered above the workflow engine (zero Rex coupling in core) to execute Phase 1 explicitly targeted remote agent turns over Rex detached blocks with file-based results and label reconciliation. Empirical preview API details live in [rex-api-rev41-notes.md](rex-api-rev41-notes.md). |

## 5. Parallel Repository State & Integration Sequence

- **Current branch state:** On `origin/dev` (`2060476`), `zig/` contains the JSON codec and tests. In parallel, `extract_json_codec` is extracting the codec into a standalone project-owned library, and parallel local branches (`dev` / `new_chapter_slice` at `8716173`, also present in `extract_json_codec` at `7bca177`) already implement Sprint 0019: configuration, durable session store, Codex CLI start/`--resume`/close, inline `--output-schema`, single-process CLI and `fake-codex` fixture suite (without `--prompt-file`, `--result-file` or `--session` queueing yet).
- **Reconciliation items before live-driver integration:**
  1. Reconcile `docs/sprints/ledger.yaml` across the parallel branches.
  2. Unify Sprint 0019's `--resume` into `--session` queueing/`--steer` and add `--prompt-file` and atomic `--result-file`.
  3. Reconcile the chapter/workflow 6-state outcome model (`ok`, `invalid_output`, `provider_error`, `cancelled`, `timed_out`, `uncertain`) with Sprint 0019's interim 5-state `zig/src/types.zig` outcome set (`completed`, `invalid_schema`, `invalid_output`, `failed`, `uncertain`).
  4. Confirm continuation access non-escalation against Sprint 0019's CLI and settle `--output-schema` file-path vs inline JSON input.
  5. Coordinate dynamic config map/alias decoding with codec extraction.
- **Delivery order:**
  1. **Offline workflow slice (may start immediately from current `dev`):** Build and prove the **offline compiled sprint-planning peer-review workflow** ([first-workflow-slice-plan.md](first-workflow-slice-plan.md)) against the named `codec` module already exposed by `zig/build.zig`, in parallel with landing codec extraction and Sprint 0019.
  2. **Land codec extraction & Sprint 0019 into `dev`:** Establish the standalone project-owned codec import and the Codex CLI foundation.
  3. **Reconcile & wire live execution:** Complete the reconciliation items above (`--session`/`--steer`, `--prompt-file`/`--result-file`, outcome alignment, continuation access, schema input), wire the live workflow driver to native Zig sessions, complete the remaining native routes and ship the full live sprint planner.
  4. **Stage Rex Phase 1 & embedded Pi:** Deliver Phase 1 Rex remote turns and native embedded Pi independently, then qualify Linux (Bob) and macOS before transitioning the distributed `agent` CLI to Zig.
