# Zig 0.17.1 Architecture & Library Alignment Plan

Status: **active** · Pinned compiler: [Zig 0.17.1](../.zigversion) · Target host: Bob (`x86_64-linux`) + macOS `arm64`

This document defines the high-level Zig architecture, verified third-party library stack, cross-project alignment with `z-kit` (the Zig rebirth of `tylergannon/skgo`), and embedded Pi build-vs-borrow strategy for [CHAPTER-0002](../../docs/chapters/CHAPTER-0002-headless-zig-harness.md).

## 1. Strategic Direction & Parity Policy

- **Zig 0.17.1 is the leading ("tip") implementation.** Go and Rust remain supported in this repository, while active forward development centers on Zig. Once Zig reaches best-in-class capability, qualification, and memory characteristics, it will become the distributed `agent` CLI.
- **Nuanced feature parity with the union of Go and Rust.** Zig matches product capabilities, `~/.agent/config.json`, provider wire protocols (Codex CLI JSONL, Codex app-server UDS WebSocket JSON-RPC, Claude Code, Antigravity `agy`, and embedded Pi Chat Completions + Diffusion `/models`), and clean JSON contracts — discriminator first, remaining fields in declaration order (provided by [`tylergannon/json.zig`](https://github.com/tylergannon/json.zig)).
- **Zero quirk-for-quirk Go or Rust parity.** Do not port `pflag` parsing quirks, Go `%q` formatting, legacy `--mode` flags, or internal Go/Rust transcript, diff, or session-store layouts. Design idiomatic Zig 0.17.1 APIs directly around `std.Io` and the [three ownership and concurrency promises](../README.md#three-promises).
- **Owned typed validation via `Codec(T)`.** Typed Zig structs are validated and decoded directly by our comptime shape-specialized [`Codec(T)`](https://github.com/tylergannon/json.zig) (extracted into `tylergannon/json.zig` and re-exported via `agent.codec` in [root.zig](../src/root.zig)) — never through a third-party JSON Schema validator. Runtime validation against arbitrary user-supplied CLI `--output-schema` strings is optional and deferred (see `h0rv/jsonschema.zig` below).

## 2. Verified Zig 0.17.1 Library Stack

All candidates below were empirically compiled and tested on Bob with `/usr/bin/zig 0.17.1`, including a unified 9-test zero-leak smoke suite (`std.testing.allocator` + `std.testing.io`, 0 leaks).

Our adopted external Zig dependency stack is just **three** packages: our extracted codec **`tylergannon/json.zig`**, **`lalinsky/dusty`** (`ac5e6c0`), and **`Hejsil/zig-clap`** (`0.13.0` / `1653611`). Matching upstream Pi, embedded Pi's `grep` and `find` tools shell out to `rg` (`rg --json`, decoded directly with `Codec(T)`) and `fd` on `PATH` — keeping Zig dependencies minimal with zero retained search RSS in-process.

### Adopted & Optional Dependencies

| Library | Pin (Tag / Commit) | License | Zig 0.17.1 Status | Transitive Deps | Key Empirical Caveats | Role |
| --- | --- | --- | --- | --- | --- | --- |
| [`tylergannon/json.zig`](https://github.com/tylergannon/json.zig) | Pinned in [build.zig.zon](../build.zig.zon) | MIT | **PASS** — comptime `Codec(T)` + `Map(V)` + JSON Schema writer (0 leaks) | None (pure Zig) | Extracted from Sprints 0014–0018; imported as `@import("codec")` and re-exported as `agent.codec`. | **ADOPT** — shared typed JSON codec and schema writer for `agent-harness` and `z-kit`. |
| [`lalinsky/dusty`](https://github.com/lalinsky/dusty) | `ac5e6c0` (`v0.6.0`+) | MIT | **PASS** — 547/547 (`-Dtls=ztls -Dcompression=true`), smoke PASS (0 leaks: SSE stream, `max_redirects=0`, UDS WebSocket) | Vendored C `llhttp` (~12.2k LOC, **`link_libc = true` always**); lazy `ztls v0.3.2` (MIT, pulls `aws/aws-lc v5.15.0` C/asm `libcrypto`, Apache-2.0/ISC/OpenSSL); lazy `zlib.zig v0.1.0` (MIT, vendored C zlib); optional vendored `nghttp2` (off). **`zio` NOT required** (`std.Io`-native). | Commits binaries to `link_libc = true`. `-Dtls=custom` remains available if avoiding AWS-LC later. No automatic `HTTP_PROXY`/`HTTPS_PROXY` interception (avoids surprise proxy leaks). | **ADOPT** — unified HTTP/1.1, HTTPS, SSE, WebSocket, and Unix-socket layer for both `agent-harness` and `z-kit` (behind thin domain adapters). |
| [`Hejsil/zig-clap`](https://github.com/Hejsil/zig-clap) | **`0.13.0`** (`1653611`) — **NOT `main`** | MIT | **PASS** on `0.13.0` (0 leaks); **`main` (`dd42665`) FAILS** on `0.17.1` (`0.18.0-dev` `b.package`) | None (pure Zig) | Keep pinned to `0.13.0` while on Zig `0.17.1`. | **ADOPT** — CLI flags and subcommand parsing. |
| [`h0rv/jsonschema.zig`](https://github.com/h0rv/jsonschema.zig) | `d7fa765` (`v0.3.0`+) | MIT | **PASS** — 1299/1299 assertions + smoke PASS (0 leaks) | None (pure Zig) | Draft 2020-12 runtime validator. Unnecessary for typed structs (`Codec(T)` owns that). | **OPTIONAL / DEFER** — only if CLI `--output-schema` later validates arbitrary runtime schema strings locally. |

### Evaluated & Not Needed / Rejected / Fallback Candidates

| Candidate | Pin / Version | Empirical Finding on Zig 0.17.1 | Verdict |
| --- | --- | --- | --- |
| [`muhammad-fiaz/regex.zig`](https://github.com/muhammad-fiaz/regex.zig) | `c2f10ec` (`0.0.2`+, MIT) | Passes upstream + zero-leak smoke (pure Zig, zero libc). Genuine Thompson NFA PikeVM (linear-time, ReDoS-immune; rejects `(a+)+$` on 30 `'a'`s in microseconds), UTF-8, Unicode `\p{...}`, `(?i)`, named captures. | **Not needed** — Pi `grep` shells out to `rg --json` (matching upstream Pi, keeping Zig deps minimal). |
| [`dmtrKovalenko/zlob`](https://github.com/dmtrKovalenko/zlob) | `v1.8.4` (`dc8b987`, MIT) | Passes upstream + zero-leak smoke; links libc on Linux/macOS (`-Dforce-no-libc=true` fails on Linux native). `zlob.match`/`matchAt` only reads `.gitignore` from CWD; `zlob.walk.collect` honors `root`, nested `.gitignore`/`.ignore`/`.git/info/exclude`, `max_depth`, braces + `**`, and `threads`. | **Not needed** — Pi `find` / `grep` shell out to `fd` / `rg`, keeping Zig deps minimal. |
| **Zig `0.17.1` stdlib** (`std.http`, `std.Io.net`, `std.crypto.tls`) | Zig `0.17.1` (MIT) | Pure Zig, zero libc. `std.crypto.tls.Client` supports TLS 1.3 + 1.2 + PQ `x25519_ml_kem768`, **no TLS server** (`std/crypto/tls/` is client-only), no ALPN/mTLS. **`std.http.Client.connectUnix` fails to compile in `0.17.1`** (`Client.zig:1492,1511` references removed `std.posix.SocketError` and nonexistent `Io.net.connectUnixSocket`), though `std.Io.net.UnixAddress` works directly. `initDefaultProxies` has no `NO_PROXY`. `std.http.Server` is a single-connection parser (no accept loop/timeouts/drain), rejects verbs outside 10-item `std.http.Method` (no `MOVE`/custom fallback verbs), and `readSmallMessage` rejects fragmented WS frames and oversize payloads. | **Fallback only** — pure-Zig client escape hatch for `agent-harness` if zero-libc ever becomes mandatory; insufficient for `z-kit` serving. |
| `karlseguin/websocket.zig` | `b37e0e5` (MIT) | Passes 39/39 tests (0 leaks), pure Zig — but **TCP-only** (`Client.init` hardcodes `connectTimeout(host, port)`, no Unix domain socket or custom `Io.net.Stream` injection; compression disabled). | **SKIP** — `dusty` already provides WS client + server over both TCP and UDS. |
| `nikneym/ws` | `b961338` (MIT) | Fails to compile on `0.17.1` (pre-0.12 `.source_file`); abandoned since July 2023. | **REJECT**. |
| `karlseguin/http.zig` | `zig-0.16.0` (MIT) | Server-only, pre-0.16 `std.net`, custom epoll/kqueue loop instead of `std.Io`, no HTTP/2. | **REJECT**. |
| `mnemnion/mvzr` | `v0.3.13` (`7fa5930`, MIT) | Passes (zero alloc), but backtracking engine (README explicitly warns against untrusted patterns / ReDoS); no `(?i)`, no captures, ASCII-oriented. | **REJECT** for Pi `grep`. |
| `xcaeser/glob.zig` | `v0.3.0` (`5a9428f`, MIT) | Single-file zero-alloc `fnmatch` (`*`, `?`, `[a-z]`). No `**`, no braces, no filesystem walking, no `.gitignore`. | **SKIP** (no-libc fallback only). |

## 3. Unified Strategy Across `agent-harness` and `z-kit` (`skgo`)

`z-kit` (the Zig rebirth of `tylergannon/skgo`) and `agent-harness` share one Zig 0.17.1 HTTP/networking foundation — **`lalinsky/dusty`** — wrapped behind thin domain adapters so neither codebase leaks `dusty` types into core logic.

### How `dusty` Fits Both Workloads

- **`agent-harness` client workloads** (wrapped in `transport/sse.zig` and `transport/ws_unix.zig`):
  - **HTTPS + SSE streaming (Pi router / OpenAI Chat Completions):** `Client` with `FetchOptions.stream = true` (unbounded streaming body reader), `max_redirects = 0` for credential isolation, connection pooling, and `-Dtls=ztls`.
  - **Unix-domain-socket WebSocket client (Codex app-server JSON-RPC):** native `WebSocketUpgradeOptions.unix_socket_path` with full RFC 6455 `WebSocketClient`.
- **`z-kit` server & dev-proxy workloads** (mounted via `router.any("/*path", ...)` under a transport-agnostic `zkit.Request`/`zkit.Response` + socketless in-process `event.fetch` loopback pipe):
  - **Owned SvelteKit routing above `dusty`:** `z-kit` keeps full control over manifest regex routing, `reroute`, `paths.base` pre-hook 404s, typed param matchers, `trailingSlash` 308 redirects (`X-Sveltekit-Normalize: 1` + relative `Location`), Kit `Accept` negotiation (`Vary: Accept`, `x-sveltekit-action: true`), `OPTIONS` `405` + Kit-order `Allow`, pre-routing Origin CSRF, order-preserving form/multipart + binary `application/x-sveltekit-formdata` parsing, `devalue`, read-your-own-writes cookie jars, and per-request CSP (`auto`/`hash`/`nonce`).
  - **Streaming & static capabilities from `dusty`:** TCP + `.unix` listeners, graceful in-flight drain on SIGTERM, `EventStream` exposing `StreamingBodyWriter` (for `query.live` 30s `: keep-alive\n\n` heartbeats and disconnect cancellation), chunked streaming for `/__data.json` NDJSON and SSR HTML, automatic `HEAD` body elision, precompressed `.br`/`.gz` + conditional/Range static serving, server WebSocket (dev HMR `/__skgo/dev/hmr`), `llhttp` smuggling hardening + 47 HTTP methods including `QUERY` and `MOVE` (note: arbitrary non-standard verbs outside `llhttp`'s 47-method table are a known `llhttp` boundary), optional `nghttp2` HTTP/2, and drop-in `zio` later if high-concurrency serving ever needs it.

### Shared Zig 0.17.1 Building Blocks

1. **`Codec(T)` ([`tylergannon/json.zig`](https://github.com/tylergannon/json.zig)):** Shared typed JSON encoder/decoder/schema writer (re-exported via `agent.codec`). In `z-kit`, directly serves manifest, environment, remote, dev-IPC, MCP server, and `+server` JSON APIs; `codec.Diagnostic` path errors map directly to SvelteKit's validation errors, and its comptime struct-walk pattern blueprints `z-kit`'s `devalue` and TypeScript binding generator.
2. **JSON-RPC 2.0 framing:** Codex app-server WebSocket JSON-RPC (`agent-harness`) and stdio MCP server (`z-kit`).
3. **SSE client/server helpers:** Line-buffered SSE event parser (`agent-harness` Pi) and `: keep-alive` heartbeat writer (`z-kit` `query.live`).
4. **Process-group lifecycle & Unix-socket IPC:** Managing Codex/Claude/Antigravity/bash child processes (`agent-harness`) and Vite/app/prerender workers (`z-kit dev`/build).
5. **CLI & graceful shutdown:** `zig-clap` (`0.13.0`) + `std.Io` signal handling, cancellation, and in-flight drain.
6. **Crypto/auth (`std.crypto`):** Constant-time Bearer token comparison (`std.crypto.timing_safe.eql`), CSPRNG nonces/tokens/session IDs, SHA-256 ETags and CSP hashes.
7. **Typed startup config/env validation:** `~/.agent/config.json` (`agent-harness`) and `Environment[T]`/`env.json` (`z-kit`).

## 4. Core Runtime Simplifications (Zig-First Design)

Rather than carrying Go/Rust internal scaffolding forward, Zig `0.17.1` adopts seven first-principles simplifications that preserve full product capability while cutting complexity and memory footprint:

1. **Single-process supervision & zero-dep Rex-citizen seam.** Drop Go/Rust `_turn` self-re-exec completely (which doubled processes/signal handlers and interfered with external supervisors). Run `agent` as one process on `std.Io`: hold `owner.lock` (`flock`), convert `SIGINT`/`SIGTERM`/`SIGHUP` into cooperative `std.Io` cancellation with `io.swapCancelProtection(.blocked)` cleanup (flush `session.json`, close/detach provider, unlink `steer.sock`, release lock; second signal restores default fatal action), and spawn every child (`transport/proc.zig`) in its own process group (`pgid = 0`) with Linux `PR_SET_PDEATHSIG(SIGTERM)` torn down via `kill(-pgid, SIGTERM)` → grace → `SIGKILL` + wait/reap. Provide opt-in `--cancel-on-stdin-eof` (pipe stdin only) for non-Rex callers wanting caller-death cancellation. `agent-harness` keeps **zero Rex dependency**, adding only a ~30–50 LOC Rex-citizen seam: when `REX_BLOCK` is set and stderr is a TTY, emit throttled OSC 7501 `program_status` updates (`working` → `done`/`error`) so Rex blocks (`shell:"none"`, `close.on_completion:false`) provide disconnect-safe background hosting cleanly above `agent-harness` (aligned with the distributed `orch` direction in session `64b266e4`).
2. **One clean session directory.** Each session owns a single private directory `~/.agent/sessions/<id>/` (`0700`) containing `owner.lock` (`flock`), atomic `session.json` (`Codec(T)` with turn-level `idle | running | uncertain` header), linear `events.jsonl`, and `steer.sock` (`0600`). Eliminate multi-tree `sessions/` + `runs/` sprawl and Go/Rust checkpoint migration.
3. **Re-engineered CLI live steering over UDS (`steer.sock`).** Drop `--steer-file` 25ms polling completely. Every live steerable turn (`pi`, `claude`, `codex-app-server`, `agy`) automatically binds `<session_dir>/steer.sock` (`0600`, unlinked on turn exit under cancel protection; `codex-exec` does not bind / rejects immediately). `agent steer <session-id> <message>` exchanges one NDJSON `Codec(SteerRequest)` (≤64 KiB nonblank UTF-8 + optional `wait_ms`) for a `Codec(SteerResponse)` receipt (`accepted`, `not_ready`/`busy` via condition wait with zero polling, `unsupported`/`closed`/`rejected`), supporting unlimited steers per turn. To stay within `sun_path` limits (104B macOS / 108B Linux) for deep custom `--state-dir` paths (>96B), bind in `$XDG_RUNTIME_DIR/agent/<hash>.sock` (or `/tmp/agent-<uid>/...`) and record the path in `<session_dir>/steer.addr`. Works identically locally and remotely over Rex (`rex -S HOST run --wait -- agent steer <id> "msg"` or `rex forward -L local.sock:~/.agent/sessions/<id>/steer.sock`) with zero Rex code inside `agent`.
4. **Simple bounded Codex app-server client.** Use `dusty.WebSocketClient` over the daemon's Unix domain socket (`unix_socket_path`) with one bounded inbound queue, a JSON-RPC `id` map, and honest `DeliveryUncertain` on disconnect or lost acknowledgement — no 1,400-line 8-bucket QoS router.
5. **Simple typed config, model selection & duration flags.** Decode `~/.agent/config.json` (`default`, `aliases`, `roles`, `routers`, plus Pi compaction settings) directly via `Codec(T)`. Parse `--timeout` with a small explicit format (`300s`, `20m`, or integer seconds) alongside standard `zig-clap` `0.13.0` flags — no Go fractional-duration parser and no 1,600-line env-sniffer/family-parser.
6. **Copy-on-fork linear Pi history, single-call compaction & turn-level crash safety** (detailed in §5 below).
7. **Lean Pi workspace tools preserving 100% real capability** (detailed in §5 below).

## 5. Embedded Pi Strategy (`joelreymont/pz` Reality Check)

We inspected [`joelreymont/pz`](https://github.com/joelreymont/pz) (`83aa0ae`, v0.1.8, MIT, `minimum_zig_version = "0.15.1"`, 0 runtime deps). Its actual size is **89,503 total / 43,731 prod LOC** across 131 files (`src/app/` 22.3k, `src/core/` 44.5k, `src/modes/tui/` 15.3k, tests/perf 5.9k).

**Decision: Do NOT port `pz` as a base.** `pz` predates Zig `0.17.1` `std.Io`, hard-`@compileError`s on Linux (`sandbox.zig:43`), speaks OpenAI Responses API (`/v1/responses`) instead of Chat Completions, uses a strictly sequential single-tool loop with zero core steering/branching/mutation receipts, implements `grep` and `find` as literal substring matchers, and carries ~75%+ TUI/policy/signing/audit baggage. Instead, harvest **~250–350 LOC** of clean pure-Zig helpers and build our embedded Pi natively on Zig `0.17.1` `std.Io` + `dusty` + `Codec(T)` + `rg`/`fd` subprocesses (**~2,400–3,200 prod LOC** total, Linux + macOS native from day one).

| Pi Subsystem | Borrow from `pz` (`83aa0ae`) | Skip from `pz` (and Go/Rust quirks dropped) | Clean Zig 0.17.1 Plan (Est. Prod LOC) |
| --- | --- | --- | --- |
| **Workspace tools** (`read`, `write`, `edit`, `bash`, `grep`, `find`, `ls`) + process/TOCTOU safety | `fs_secure.zig:53-175` (`openConfined`/`createConfined` `O_NOFOLLOW`+`nlink==1`, `0700`/`0600`, `atomicWriteAt`) for private session storage; `path_guard.zig:343-367` (`ensureStableFile` dev/ino check); `bash.zig:280,443-495` (`pgid=0`, `kill(-pid, TERM->KILL)`); `utf8.zig:1-64` lossy UTF-8 sanitizer (~120 LOC). | Skip all 7 `pz` handlers, macOS-only `sandbox.zig`, `shell.zig`, `event_loop.zig`, `path_guard` cwd-confinement. Drop Go/Rust quirks: `similar` Myers-diff crate & legacy top-level `oldText`/`newText` coercion; custom EXIF/BMP/CMYK-JPEG/animated-PNG sniffers; Rust's nested bash wrapper + fd-16/17 leader-hold hack; JS negative-slice & `FormatSize` ceremony. | **~650–850 LOC**: `read` (2k lines / 50 KiB window, `O_NONBLOCK` regular-file check, ~15-line PNG/JPEG/GIF/WebP/BMP magic-byte base64 ≤256 KiB); `edit` (multi-edit array with uniqueness/non-overlap/no-op checks, per-path mutex, CRLF & UTF-8 BOM preservation, concise span-based hunk summary); `write` (`mkdir -p`, `O_NONBLOCK`, `fsync`, per-path mutex); `bash` (direct `std.process.spawn`, `/bin/bash --noprofile --norc -c`, merged stdout+stderr, `pgid=0` + `PR_SET_PDEATHSIG`, 300s cap, tail truncation + 1 MiB redacted spill); `rg --json` (decoded via `Codec(T)`), `fd`, and native `ls` (500 entries / 50 KiB). |
| **LLM client, SSE, Chat Completions & Diffusion `/models`** | Optional small reference: `providers/retry.zig:16-102` capped backoff and `http_client.zig:366-382` `extractJsonErrMsg`. | `openai.zig` (Responses API), `anthropic.zig`, `http_client.zig`, `oauth_*.zig`, `stream_parse.zig`, static `models.zig`. | **~600–800 LOC** on `dusty` (`stream=true`, `max_redirects=0`) + `Codec(T)` for fragmented tool args, multi-line SSE, Diffusion `/models` discovery + fallback catalog, and credential redaction. |
| **Agent loop, parallel tools, steering w/ receipts, cancellation** | None. | `core/loop.zig` (sequential, no steering, manual `CancelSrc`, hand-rolled schemas, policy/approver wiring). | **~450–600 LOC** directly on `std.Io` (`Io.Group`, cancellation, deadlines), 4-slot parallel tool pool (`RUN` = `read,bash,edit,write`, `ReadOnly` intersects `PLAN` = `read,grep,find,ls`, reject `Workspace`), call-order result emission, bounded steering FIFO with consumption receipts, and `Codec(T)` tool schemas. |
| **Linear history, copy-on-fork, compaction & crash safety** | `fs_secure.zig`, `session_file.zig:56-64` orphan `.tmp` sweep, `compact.zig:215-259,263-405` (`escapeXml`, read/modified file tracking) (~175 LOC). | Skip `pz` flat v1 schema & `compact.run()`. Drop Go/Rust quirks: v3 in-file `id`/`parentId` DAG (only existed for TUI `/tree` and Go cross-resume), unchained per-tool `mutation_started`/`mutation_finished` extension rows, `TURN_PREFIX` split-turn second LLM call, `.pi/settings.json` recursive deep-merge, and `context_edit` null tombstones. | **~500–650 LOC**: **copy-on-fork linear JSONL** (trimming incomplete trailing tool batches on fork) + turn-level `idle \| running \| uncertain` header in `session.json` + in-turn `mutating_tool_started`/`mutating_effect_settled` flags (enforcing all 3 real invariants: no auto-retry after side effects; mid-mutation crash/lost write → `uncertain` since `tool_call` `fsync`s before execution; post-batch stream failure after `fsync`ed `tool_result`s returns `Failed` with manual resume from settled prefix) + single-call compaction at clean user turn starts (`16_384` reserve / `20_000` keep-recent, `<read-files>`/`<modified-files>` footer, one-shot overflow recovery). |
| **Project instructions (`AGENTS.md`/`CLAUDE.md`) & `.pi/skills`** | Adapt `core/skill.zig:35-158` (`parseFrontmatter`: 8 KiB limit, strip `'` and `"`, metadata-only catalog w/ 128-entry / 16 KiB XML budget, `O_NOFOLLOW` + single-link, on-demand body read; ~100 LOC). | `core/context.zig` (only scans `AGENTS.md`, innermost-first, `<untrusted-input>` wrapping, `.pz/` policy lock). Drop Go/Rust case-variant `AGENTS.MD`/`CLAUDE.MD` filenames and `.pi/settings.json` deep-merge. | **~200–300 LOC**: outermost-first 64-ancestor loader (`AGENTS.override.md` > `AGENTS.md` > `CLAUDE.md`, 128 KiB budget), `.pi/SYSTEM.md` & `.pi/APPEND_SYSTEM.md` (32 KiB, `O_NOFOLLOW`), and `.pi/skills/*/SKILL.md` frontmatter catalog. |

### Worked-Example References to Add to Mission Control's Token Cache

Per [Before each feature](../README.md#before-each-feature), index these references in Mission Control's token cache alongside the pinned Zig `0.17.1` stdlib:

- **`vercel-labs/fx`** (Apache-2.0, pinned `minimum_zig_version = "0.17.1"`, 0 external deps) — best live Zig `0.17.1` worked example on GitHub for `std.Io` HTTP/SSE, tools, and process idioms matching our compiler.
- **`joelreymont/pz`** (`83aa0ae`, MIT) — targeted reference only for the ~250–350 LOC helpers listed above.
- **Adopted dependencies:** `lalinsky/dusty` (`ac5e6c0`), `Hejsil/zig-clap` (`0.13.0`).

## 6. High-Level Module Map & Sequenced Roadmap

Every module upholds the [three promises](../README.md#three-promises): allocate by lifetime, communicate by value (copy retained bytes before producer buffers reuse), and join all workers before returning on every exit path.

```text
zig/src/
  # Codec(T) lives in external dependency tylergannon/json.zig (imported as "codec", re-exported as agent.codec)
  config.zig      # ~/.agent/config.json (Codec(T): default, aliases, roles, routers), access, --explain
  store.zig       # ~/.agent/sessions/<id>/ (0700): owner.lock (flock), atomic session.json, linear events.jsonl
  steer_sock.zig  # Per-session UDS steer.sock (0600, sun_path >96B steer.addr fallback) + Codec(SteerRequest/Response)
  transport/
    sse.zig       # Thin adapter over dusty.Client (stream=true, max_redirects=0) + SSE event parser
    ws_unix.zig   # Thin adapter over dusty WebSocketClient (unix_socket_path) + bounded inbound queue + JSON-RPC id map
    proc.zig      # std.Io child process + pgid=0 + PR_SET_PDEATHSIG + SIGTERM->SIGKILL teardown
  session.zig     # Public Session API (start, resume, fork, close, stream events, steer w/ receipts, cancel)
  providers/
    codex_cli.zig # Codex CLI JSONL route
    codex_app.zig # Bounded Codex app-server UDS WS JSON-RPC route + honest DeliveryUncertain reconciliation
    claude.zig    # Claude Code route (built-in tool filters, nested progress, live input)
    antigravity.zig # Antigravity `agy` route
    pi/           # Embedded Pi (loop, lean tools + rg/fd, chat completions/models, linear copy-on-fork history, compaction, instructions/skills)
  workflow.zig    # Scope bindings, typed turns via Codec(T), bounded parallel fan_out w/ early completion
  cli/            # Single-process zig-clap 0.13.0 CLI (no _turn re-exec, agent steer, --timeout, optional --cancel-on-stdin-eof, OSC 7501 REX_BLOCK seam)
```

### Delivery Sequence

1. **Completed — Typed JSON & Schema Foundation (Sprints 0014–0018):** Comptime `Codec(T)` with recursive types (`$defs`/`$ref`), single exact-block allocation, discriminator-first declaration-order encoding, and diagnostic paths.
2. **Core Library, Config, Store & First Native Route:** Add pinned deps (`zig-clap` `0.13.0`, `dusty` `ac5e6c0`), implement `Codec(T)` `~/.agent/config.json` + `--explain` + simple `--timeout`, `~/.agent/sessions/<id>/` store (`owner.lock`, atomic `session.json`, linear `events.jsonl`), `steer.sock` + `agent steer`, `transport/proc.zig` (`pgid=0`, `PR_SET_PDEATHSIG`), single-process CLI with OSC 7501 `REX_BLOCK` seam, public `Session` API, and Codex CLI route.
3. **Workflow API & Compiled Sprint Planner:** Implement `Scope`, typed turns (`Codec(T)`), `fan_out` with early completion and late-worker join guarantees, and the standalone compiled planner example.
4. **Remaining Native Routes & Shared Transport Adapters:** Implement `transport/ws_unix.zig` (bounded Codex app-server UDS WS + honest `DeliveryUncertain`), Claude Code, and Antigravity routes.
5. **Embedded Pi Runtime:** Implement `transport/sse.zig`, Chat Completions + Diffusion `/models`, parallel tool loop with steering receipts, lean workspace tools (`read` + magic-byte images, multi-edit with CRLF/BOM + span hunks, direct `bash`, `rg --json`, `fd`, native `ls`), linear copy-on-fork history + turn-level crash safety + single-call compaction, and instructions/skills loaders.
6. **Independent Qualification & CLI Handoff:** Qualify fixture + live suites across all five routes, measure retained RSS/handles/worker lifetimes on Bob and macOS, establish Zig release/install recipes, and transition the distributed `agent` CLI to Zig once verified best-in-class.
