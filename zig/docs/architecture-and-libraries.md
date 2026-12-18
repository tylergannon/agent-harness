# Zig 0.17.1 Architecture & Library Alignment Plan

Status: **active** · Pinned compiler: [Zig 0.17.1](../.zigversion) · Target host: Bob (`x86_64-linux`) + macOS `arm64`

This document defines the pure-Zig `0.17.1` architecture, single-dependency stack, `Codec(T)`/`z-kit` wire alignment, runtime simplifications and parallel delivery sequence for [CHAPTER-0002](../../docs/chapters/CHAPTER-0002-headless-zig-harness.md). For ordinary Zig workflows, the comptime duck-typed `Driver` stack, `$0` scenario rehearsals, KISS `TapeDriver` chaining, `ShapeGraph` and the Rex rev 41 transport contract, see [workflow-and-rex.md](workflow-and-rex.md).

## 1. Strategic Direction & Parity Policy

- **Zig 0.17.1 is the leading ("tip") implementation.** Go and Rust remain supported in this repository, while active forward development centers on Zig. Once Zig reaches best-in-class capability, qualification and memory characteristics, it will become the distributed `agent` CLI.
- **100% pure Zig, zero `link_libc`, zero C networking dependencies.** `agent-harness/zig` compiles as a standalone pure-Zig binary on Linux and macOS using Zig `0.17.1`'s `std.Io`, `std.http.Client`, `std.crypto.tls.Client` and `std.Io.net.UnixAddress`, plus one pure-Zig CLI flag parser.
- **Nuanced feature parity with the union of Go and Rust.** Zig matches product capabilities, `~/.agent/config.json`, provider wire protocols (Codex CLI JSONL, Codex app-server UDS WebSocket JSON-RPC, Claude Code, Antigravity `agy`, and embedded Pi Chat Completions + Diffusion `/models`) and clean JSON contracts — discriminator first, remaining fields in declaration order (implemented in [encode.zig](../src/encode.zig) and [schema.zig](../src/schema.zig)).
- **Zero quirk-for-quirk Go or Rust parity.** Do not port `pflag` parsing quirks, Go `%q` formatting, legacy `--mode` flags, `_turn` self-re-exec, `--steer-file` polling or internal Go/Rust transcript, diff or session-store layouts. Design idiomatic Zig `0.17.1` APIs directly around `std.Io` and the [three ownership and concurrency promises](../README.md#three-promises).
- **Owned typed validation via `Codec(T)`.** Typed Zig structs are validated and decoded directly by our comptime shape-specialized [Codec(T)](../src/root.zig) (landed in Sprints 0014–0018) — never through a third-party JSON Schema validator. The CLI forwards arbitrary `--output-schema` files directly to providers; workflows decode typed answers locally via `Codec(T).decodeWithWorkspace`.

## 2. Verified Zig 0.17.1 Library Stack (Single External Dependency)

Our external Zig dependency stack for `agent-harness` is strictly **one** pure-Zig package: **`Hejsil/zig-clap`** (`0.13.0` / `1653611`). Matching upstream Pi, embedded Pi's `grep` and `find` tools shell out to `rg` (`rg --json`, decoded directly with `Codec(T)`) and `fd` on `PATH` — keeping zero retained search RSS in-process and zero extra regex/glob dependencies.

### Adopted Stack

| Component | Pin / Source | License | Zig 0.17.1 Status | Libc / C Deps | Role |
| --- | --- | --- | --- | --- | --- |
| [`Hejsil/zig-clap`](https://github.com/Hejsil/zig-clap) | **`0.13.0`** (`1653611`) — **NOT `main`** | MIT | **PASS** on `0.13.0` (0 leaks); **`main` (`dd42665`) FAILS** on `0.17.1` (`0.18.0-dev` `b.package`) | None (pure Zig) | CLI flags and subcommand parsing. Keep pinned to `0.13.0` while on Zig `0.17.1`. |
| **Zig `0.17.1` stdlib** (`std.Io`, `std.http.Client`, `std.crypto.tls.Client`, `std.Io.net.UnixAddress`, `std.crypto`) | Pinned [`.zigversion`](../.zigversion) | MIT | Built-in | None (pure Zig) | HTTPS/SSE client for embedded Pi (`redirect_behavior = .unhandled` / manual redirect refusal for credential isolation), UDS transport for `steer.sock` and minimal pure-Zig RFC 6455 WebSocket client over `std.Io.net.UnixAddress` for Codex app-server (bypassing Zig `0.17.1`'s broken `std.http.Client.connectUnix`), process groups, crypto/SHA-256. |
| **`rg` & `fd` on `PATH`** | External CLI tools | MIT/Apache | Runtime subprocess | N/A | Embedded Pi `grep` (`rg --json` decoded with `Codec(T)`) and `find` (`fd`). |

### Evaluated & Rejected / Not Needed Candidates

| Candidate | Empirical Finding on Zig 0.17.1 | Verdict |
| --- | --- | --- |
| `lalinsky/dusty` (`ac5e6c0`) | Pulls vendored C `llhttp` (~12.2k LOC, **`link_libc = true` always**) and C/asm `aws-lc` via `ztls`. | **REJECT for `agent-harness`** — breaks our pure-Zig, zero-libc binary commitment. Leave `dusty` strictly to `z-kit`'s own repository. |
| `muhammad-fiaz/regex.zig`, `dmtrKovalenko/zlob`, `mnemnion/mvzr`, `xcaeser/glob.zig` | Unnecessary once Pi shells out to `rg --json` and `fd` (`mvzr` also warns against ReDoS; `zlob` links libc). | **Not needed / REJECT.** |
| `karlseguin/websocket.zig`, `nikneym/ws`, `karlseguin/http.zig` | TCP-only (`websocket.zig` lacks custom `Io.net.Stream`/UDS injection) or fails on Zig `0.17.1` (`ws`, `http.zig`). | **REJECT** — write a minimal (~200–250 LOC) pure-Zig RFC 6455 client directly over `std.Io.net.UnixAddress` for Codex app-server. |

## 3. `agent-harness` ↔ `z-kit` Contract Alignment

`z-kit` owns its own HTTP server, middleware and SvelteKit runtime in its own repository. Across the boundary, `agent-harness` and `z-kit` align strictly on shared **`Codec(T)` JSON wire contracts**:

- **Shared `Codec(T)` ([zig/src/root.zig](../src/root.zig)):** Union discriminator first, remaining fields in declaration order; plain structs + exhaustive enums (struct-only union payloads per `zig/src/meta.zig`); `Codec(T).encodeWithOptions` for trusted-UTF-8 fast paths; `codec.Diagnostic` path errors.
- **Nullable-field wire presence (`require_nullable_fields = false`):** All workflow log and shape types (`RunManifest`, `StepEvent`, `ShapeGraph`, `ShapeNode`, `ShapeEdge`, `StepInstance`, `HostTarget`) declare `pub const json_schema = .{ .require_nullable_fields = false };` so `Codec(T).encode` omits null optional keys (matching `z-kit`'s `key?: T` projection rules).
- **External UI ownership:** `agent-harness` writes immutable `runs/<run-id>/graph.json`, `run.jsonl` and `steps/*/prompt.md` + `response.json`; `z-kit` / Z-Boy reads those plain JSON artifacts externally with zero server or UI code inside `agent-harness`.

## 4. Core Runtime Simplifications (Zig-First Design)

Zig `0.17.1` adopts seven first-principles simplifications that preserve full product capability while cutting complexity and memory footprint:

1. **Single-process supervision & zero-dep Rex-citizen seam.** Drop Go/Rust `_turn` self-re-exec completely. Run `agent` as one pure-Zig process on `std.Io`: hold `owner.lock` (`flock`, opened with **`O_CLOEXEC`**), convert `SIGINT`/`SIGTERM`/`SIGHUP` into cooperative `std.Io` cancellation with `io.swapCancelProtection(.blocked)` cleanup (flush `session.json`, close/detach provider with bounded timeout, unlink `steer.sock`, release lock; second signal restores default fatal action), and spawn every child (`transport/proc.zig`) in its own process group (`pgid = 0`) with Linux `PR_SET_PDEATHSIG(SIGTERM)` torn down via `kill(-pgid, SIGTERM)` → grace → `SIGKILL` + wait/reap. Provide opt-in `--cancel-on-stdin-eof` (pipe stdin only). `agent` core keeps **zero Rex dependency**, adding only a ~30–50 LOC OSC 7501 `REX_BLOCK` seam: when `REX_BLOCK` is set and stderr is a TTY, emit throttled `program_status` updates (`working` → `done`/`error`) so Rex detached blocks (`shell: "none"`, `exit.on_completion: false`) provide disconnect-safe background hosting cleanly above `agent` (see [workflow-and-rex.md](workflow-and-rex.md)).
2. **One clean session directory.** Each session owns a single private directory `~/.agent/sessions/<id>/` (`0700`) containing `owner.lock` (`flock` + `O_CLOEXEC`), atomic `session.json` (`Codec(T)` with turn-level `idle | running | uncertain` header), linear `events.jsonl`, `steer.sock` (`0600`) and `queue/` (FIFO follow-up queue). Eliminate multi-tree `sessions/` + `runs/` sprawl and Go/Rust checkpoint migration.
3. **Unified `--session <id>` messaging, FIFO `queue/` & UDS `steer.sock`.** Replace `--resume`, `--steer-file` 25ms polling and a separate `steer` subcommand with one unified CLI model:
   - `agent --session <id> "msg"` runs immediately if the session is idle; if busy, it writes a follow-up entry into `<session_dir>/queue/` and performs a brief `owner.lock` double-check (if the lock was just released, claims it and drains) so no queued file is ever orphaned. The active owner drains `queue/` FIFO before releasing `owner.lock`.
   - `agent --session <id> --steer "msg"` interrupts a live steerable turn (`pi`, `claude`, `codex-app-server`, `agy`) over `<session_dir>/steer.sock` (`0600`, unlinked on exit under cancel protection; `$XDG_RUNTIME_DIR/agent/<hash>.sock` or `/tmp/agent-<uid>/...` + `steer.addr` fallback when `sun_path > 96B`) exchanging `Codec(SteerRequest)` / `Codec(SteerResponse)` receipts. If `--steer` arrives just after the turn finishes, it falls cleanly into `queue/` as a follow-up instead of dropping or erroring. Works locally and over Rex (`rex -S HOST forward new -L ./local.sock:'~/.agent/sessions/<id>/steer.sock'` or detached block) with zero Rex code inside `agent`.
   - **Structured output across queued follow-ups:** When a turn with an output schema drains steers or `queue/` follow-ups, keep the same schema active across follow-ups and return the **final** validated JSON object once `queue/` is empty (stopping immediately on `uncertain`, `cancelled` or `failed`; document provider quirks empirically per route).
4. **Headless CLI file-I/O flags.** Support `--prompt-file <path>`, `--output-schema <path>` (forwarded to providers) and `--result-file <path>` (atomic structured result write) so remote Rex blocks and headless callers never scrape PTY stdout/stderr.
5. **Simple pure-Zig Codex app-server UDS WebSocket client.** Write a minimal (~200–250 LOC) pure-Zig RFC 6455 client directly over `std.Io.net.UnixAddress` with one bounded inbound queue, a JSON-RPC `id` map and honest `DeliveryUncertain` on disconnect or lost acknowledgement — zero C deps, zero 8-bucket QoS router.
6. **Simple typed config, model selection & duration flags.** Decode `~/.agent/config.json` (`default`, `aliases`, `roles`, `routers`, plus Pi compaction settings) directly via `Codec(T)`. Parse `--timeout` with a small explicit format (`300s`, `20m` or integer seconds) alongside `zig-clap` `0.13.0` flags.
7. **Clean native Zig `0.17.1` embedded Pi** (detailed in §5 below).

## 5. Embedded Pi Strategy

We evaluated `joelreymont/pz` (`83aa0ae`, Zig `0.15.1`, macOS-only sandbox, OpenAI Responses API, strictly sequential single-tool loop, heavy TUI/audit baggage) and **rejected it**. Build embedded Pi natively in pure Zig `0.17.1` on `std.Io` + `std.http.Client` / `std.crypto.tls.Client` + `Codec(T)` + `rg`/`fd` (**~2,400–3,200 prod LOC**, Linux + macOS native from day one):

- **Workspace tools (~650–850 LOC):** streaming `read` (2k lines / 50 KiB window, `O_NONBLOCK` regular-file check, magic-byte PNG/JPEG/GIF/WebP/BMP base64 ≤256 KiB); `edit` (multi-edit array with uniqueness/non-overlap/no-op checks, per-path mutex, CRLF & UTF-8 BOM preservation, concise span hunks); `write` (`mkdir -p`, `O_NONBLOCK`, `fsync`, per-path mutex); `bash` (direct `std.process.spawn`, `/bin/bash --noprofile --norc -c`, merged stdout+stderr, `pgid = 0` + `PR_SET_PDEATHSIG`, 300s cap, tail truncation + 1 MiB redacted spill); `rg --json` (decoded via `Codec(T)`), `fd` and native `ls` (500 entries / 50 KiB).
- **LLM client & SSE (~600–800 LOC):** `transport/http_sse.zig` over `std.http.Client` + `std.crypto.tls.Client` (manual redirect refusal for credential isolation, streaming body reader, line-buffered SSE parser) + `Codec(T)` for fragmented tool args, Chat Completions, Diffusion `/models` discovery + fallback catalog and credential redaction.
- **Agent loop, parallel tools & steering (~450–600 LOC):** `std.Io.Group` 4-slot parallel tool pool (`RUN` = `read,bash,edit,write`, `ReadOnly` intersects `PLAN` = `read,grep,find,ls`, reject `Workspace`), call-order result emission, bounded steering FIFO with consumption receipts and `Codec(T)` tool schemas.
- **Linear copy-on-fork history, compaction & crash safety (~500–650 LOC):** copy-on-fork linear JSONL (trimming incomplete trailing tool batches on fork) + turn-level `idle | running | uncertain` header in `session.json` + in-turn `mutating_tool_started`/`mutating_effect_settled` flags (`tool_call` `fsync`s before execution so mid-mutation crash → `uncertain`; post-batch failure after `fsync`ed `tool_result`s → `Failed` with manual continuation from settled prefix) + single-call compaction at clean user turn starts (`16_384` reserve / `20_000` keep-recent, `<read-files>`/`<modified-files>` footer, one-shot overflow recovery).
- **Project instructions & skills (~200–300 LOC):** outermost-first 64-ancestor loader (`AGENTS.override.md` > `AGENTS.md` > `CLAUDE.md`, 128 KiB budget), `.pi/SYSTEM.md` & `.pi/APPEND_SYSTEM.md` (32 KiB, `O_NOFOLLOW`), and `.pi/skills/*/SKILL.md` frontmatter metadata catalog (128-entry / 16 KiB XML budget, on-demand body read).

## 6. High-Level Module Map & Zero-Throwaway Parallel Roadmap

Every module upholds the [three promises](../README.md#three-promises): allocate by lifetime, communicate by value and join all workers before returning on every exit path.

```text
zig/src/
  codec/               # Landed in zig/src/*.zig (Sprints 0014–0018); move under codec/ as harness grows
  config.zig           # ~/.agent/config.json (Codec(T)), access resolution, --explain
  store.zig            # ~/.agent/sessions/<id>/ (0700): owner.lock (O_CLOEXEC), session.json, events.jsonl, queue/
  steer_sock.zig       # Per-session UDS steer.sock (0600, steer.addr fallback) + Codec(SteerRequest/Response)
  transport/
    http_sse.zig       # Pure-Zig std.http.Client + std.crypto.tls.Client (no redirects) + SSE parser
    ws_unix.zig        # Minimal pure-Zig RFC 6455 WS client directly over std.Io.net.UnixAddress + JSON-RPC id map
    proc.zig           # std.Io child process + pgid=0 + PR_SET_PDEATHSIG + SIGTERM->SIGKILL teardown
  session.zig          # Public Session API (io: std.Io, start/continue/fork/close under swapCancelProtection, steer, queue drain)
  providers/
    codex_cli.zig      # Codex CLI JSONL route
    codex_app.zig      # Bounded Codex app-server UDS WS JSON-RPC route + honest DeliveryUncertain
    claude.zig         # Claude Code route (built-in tool filters, nested progress, live input)
    antigravity.zig    # Antigravity `agy` route
    pi/                # Clean native pure-Zig embedded Pi runtime
  workflow/            # Layered cleanly above Session + CLI (see workflow-and-rex.md)
    scope.zig          # Run + Scope tree, lexical set/setJson shadowing, scope-owned session/service auto-cleanup
    spill.zig          # Byte-budget artifact spillover (32 KiB / 96 KiB) + content-addressed artifacts/ + rex cp dedup
    roles.zig          # Open cognitive Role constants + run-level RoleBinding{ route, model, effort, host, access }
    group.zig          # Heterogeneous named concurrent branches on std.Io.Group (fail-fast cancel + join)
    fan_out.zig        # Homogeneous multi-host fan_out on std.Io.Group + std.Io.Queue (concurrency, until, late cleanup)
    cmd.zig            # Deterministic cmd (nonzero != error) + check (cmd + structured scope context evidence)
    driver.zig         # Comptime duck-typed 6-op Driver (sessionStart/Fork/Steer/Close, turn, cmd) + orch.Text + TurnOutcome(Out) + LiveDriver
    record.zig         # RecordDriver(Inner): unified runs/<run-id>/ writer + Codec(T).encodeWithOptions + OSC 7501
    tape.zig           # TapeDriver(Fallback): .strict / .overlay_script / KISS .branch_live (no git policing)
    script.zig         # Test/rehearsal-only ScriptDriver (order-independent matching + .holdUntilCancelled; zero release bloat)
    shape.zig          # Trace-to-ShapeGraph projector (graph.json, z-kit aligned) + Mermaid/ASCII emitters
    cov.zig            # -Dcoverage pure-Zig -ffuzz -fllvm SanitizerCoverage line counters & cov.bin OR-merge
    rex.zig            # Optional Rex rev 41 CLI adapter (detached blocks, rex cp file harvest, >60s reconcile, gc)
    promise_loop.zig   # Layered: adaptive planner loop (Plan + backlog.md + task_scope.localText())
    service.zig        # Layered: scope-owned foreground PGID, $ENV_FILE readiness, exit watcher, LIFO teardown
    supervise.zig      # Layered: pluggable turn-event observer + screener + session.steer() (no Jev hardcoding)
  cli/                 # Single-process zig-clap 0.13.0 CLI (--session, --steer, --prompt-file, --output-schema, --result-file, OSC 7501 REX_BLOCK seam)
```

### Zero-Throwaway Parallel Delivery Sequence

1. **Completed — Typed JSON & Schema Foundation (Sprints 0014–0018):** Comptime `Codec(T)` with recursive types (`$defs`/`$ref`), single exact-block allocation, discriminator-first declaration-order encoding, `EncodeOptions` (`encodeWithOptions`), text-only fast paths and diagnostic paths.
2. **Track A (Core Harness — in parallel with Track B):**
   - Pin `zig-clap` `0.13.0`; implement `config.zig`, single-dir `store.zig` (`owner.lock` `O_CLOEXEC`, atomic `session.json`, linear `events.jsonl`, `queue/`), `steer_sock.zig`, unified `--session`/`--steer` + `--prompt-file`/`--output-schema`/`--result-file` CLI with OSC 7501 `REX_BLOCK` seam, `transport/proc.zig`, `session.zig` (`runTurn(io)`, cancel-protected bounded `close`) and `codex_cli.zig`.
   - Complete remaining native routes (`transport/ws_unix.zig` + `codex_app.zig`, `claude.zig`, `antigravity.zig`) and embedded Pi (`transport/http_sse.zig` + `providers/pi/`).
3. **Track B (Workflow Engine — starts immediately in parallel, zero throwaway Rust-CLI bridge):**
   - Build and unit-test pure-Zig `workflow/{scope,spill,roles,group,fan_out,cmd,driver,record,script,tape,shape,cov}.zig` (plus layered `promise_loop`, `service`, `supervise`) directly on `Codec(T)` + `std.Io` right now, unblocking `$0` rehearsals, `-Dcoverage` completeness proofs and Z-Boy `graph.json` fixtures immediately.
   - As soon as Track A’s first native Zig route (`codex_cli.zig`) and CLI land, wire `LiveDriver`, `workflow/rex.zig` and the compiled sprint planner directly onto native Zig `session.zig` and the Zig `agent` CLI—zero throwaway subprocess bridge to delete later.
4. **Independent Qualification & CLI Handoff:** Qualify fixture + live suites across all five routes, workflow rehearsals/tapes and Rex distribution on Bob and macOS; measure retained RSS/handles/worker lifetimes; establish Zig release/install paths and transition the distributed `agent` CLI to Zig.
