# Zig `Workflow` API & Rex Phase 1 Design

Status: **active** · Companion to [CHAPTER-0002](../../docs/chapters/CHAPTER-0002-headless-zig-harness.md), [architecture-and-libraries.md](architecture-and-libraries.md), and [rex-api-rev41-notes.md](rex-api-rev41-notes.md)

---

## 1. Author Experience & Component Seam

A workflow in `agent-harness/zig` is **an ordinary Zig function**: write loops, branches, domain checks, and error handling directly in Zig, record facts into lexical scope context, open role-decoupled sessions owned by that scope, request plain prose or typed `Codec(T)` structured outputs with prompts at the call site, run bounded parallel branches with structured cancellation and cleanup, and stream every step live to `run.jsonl`. There is **no workflow DSL, no static AST extractor, no custom linter, no VTable framework, and no opaque tactic wrappers**.

`Workflow` (`zig/src/workflow/`) sits cleanly above `AgentHarness` (`zig/src/agent_harness.zig`) and `EventStream` (`zig/src/event_stream.zig`):

- **`AgentHarness` owns upstream AI execution:** Store-free closed tagged union (`codex_exec` today; `codex_app`, `claude`, `agy`, `pi` plus `fork`/`detach`/`steer` and `permission` event in PR 4 — **never** contains `tape`) dispatched via `switch`, exposing concrete `capabilities`, `continuation`, `cloneContinuation`, `runTurn`, single-pass `runTurnTyped(T)` (`Codec(T).decodeWithWorkspace`, returning structured `WireDiagnostic` on `.invalid_output`), idempotent `close`, and `deinit`, plus Owned-PULL `EventStream` (`EventEnvelope` + 11-variant `Event`) and `std.Io`-only cancellation. `AgentHarness` **never retries** and **never imports `config.zig`, `store.zig`, or `catalog.zig`**.
- **`Workflow(comptime Driver: type)` owns orchestration:** Parameterized at comptime over an open duck-typed `Driver` (`LiveDriver`, `TapeDriver`, `RecordDriver`, or custom test drivers — zero VTables, zero `*anyopaque`, never a union). `LiveDriver` wraps `AgentHarness` (and `transport/proc.zig` for `cmd`/`check`); `TapeDriver` replays deterministic offline scenarios through the exact same compiled workflow function with zero credentials or network access; `RecordDriver` composes recording around any driver.
- **Zero harness duplication (mechanical boundary):** `zig/src/workflow/` delegates upstream execution and `Codec(T)` decoding through `Driver` / `AgentHarness`. It must contain **zero** `*anyopaque`, **zero** re-declared `AgentHarness`/`TurnOutcome`/`Event` types, and **zero** imports of `config.zig`, `store.zig`, or `providers/`.

---

## 2. Gimbal Heritage: Port vs. Re-Engineer vs. Drop

The `Workflow` authoring model preserves the ~6% core of `tylergannon/gimbal` that makes workflows readable, watchable, and easy to improve (~1,500–2,100 non-test Zig LOC total), re-engineers the transport/concurrency/type machinery for pure Zig `0.17.1` + Rex, and drops UI, plugin, and Go-era bloat:

| Disposition | Subsystems & Semantics |
| --- | --- |
| **Port Directly** *(preserve mental model)* | Ordinary host-language control flow; lexical `Scope` tree with per-name ordinal paths (`lap.3/bakeoff.1`) and nearest-wins child shadowing; single-write `set`/`setJson` with **all visible context delivered by default** (opt-in narrowing filter); verbs on `*Session` (`generate`, `prompt`) with lazy native creation and 1-turn-at-a-time atomic guard; role-to-binding decoupling; bounded 3-attempt repair strictly on wire `.invalid_output`; cancel-protected scope teardown with root-aggregated `CloseError`; `cmd` (nonzero exit is normal evidence, not an error) & `check`; live append-only `run.jsonl` (non-overriding latched log errors) + 5-field usage rollup. |
| **Re-Engineer for Zig `0.17.1` + Rex** | Replace Go `backend.Connection` interfaces, SSH tunnels, `taskdaemon`, and file-tailing spools with **Rex** detached blocks + `rex cp` inside `LiveDriver`; replace `polytype`/reflection/JSON Schema validators with [`tylergannon/json.zig`](https://github.com/tylergannon/json.zig) `Codec(T)` + per-attempt scratch arenas; replace Go goroutines/`Group` with `std.Io.Group.concurrent` + built-in **`std.Io.Select(U)`** (for `CHAPTER-0002` `.until` early-completion) + parent-adopted slot arenas; replace segmented `runstore` replay VM with comptime duck-typed `TapeDriver` + write-ahead `intent`/`settled` records in `run.jsonl`; replace `tiktoken` + binary search with checked byte budgets (+ PR 3 file spillover); send a **concise diagnostic follow-up** on multi-turn wire repair instead of re-sending the entire base prompt. |
| **Drop Completely** *(do not port or inherit leaks)* | Web UI (`web/`, SvelteKit, `skgo`, observation reducer, hosted chat) and native macOS Swift app; `.so` plugin registry, River/Postgres/S3/age/OAuth; static Go AST graph extractor, `gimballint`, `polytype` codegen; `Interactive()`, `WithSupervisor`, live control sockets; and Gimbal's own harness seam leaks (Claude `__gimbal_completion_value` wrapper, Claude error-string sniffing in workflow code, unchecked adapter type assertions, synthetic OpenCode event fabrication, no-op `Close` shims). Defer `Service` and `PromiseLoop` out of V1 core until concrete workflows justify them. |

---

## 3. Core `Workflow` Contracts

### 3.1 Runs, Pointer-Stable Scopes & Bounded Teardown

- **Run separation & role bindings:** `Run` separates its evidence directory (`run.jsonl`, step artifacts) from the target workspace directory (`workdir`), binds logical workflow roles to concrete driver configurations (`provider`, `model`, `effort`, required `access`, optional `host`) at startup, and keeps workflow code provider- and host-agnostic. Unbound roles fail pre-dispatch with an error (never panicking).
- **Tombstoned `Run`-owned headers + immediate state release:** Tiny `ScopeHeader` and `SessionHeader` nodes live in `Run`'s thread-safe arena with atomic tombstone states, while heavy `ScopeState` arenas are freed immediately on `scope.end()`. Returning or passing `*Scope` / `*Session` never creates stack-pinned dangling parent pointers, and post-exit misuse deterministically returns `error.ScopeEnded` / `error.SessionClosed`.
- **Deterministic scope identity:** Child scopes derive deterministic ordinal paths from their parent (`root/critics.1/review.2`) independent of concurrent completion order.
- **Cancel-protected, single-deadline LIFO teardown:** On `scope.end()`, enter `io.swapCancelProtection(.blocked)`, compute **one shared monotonic `.awake` deadline** for the entire scope exit, close active child scopes first and owned started sessions in reverse creation order (skipping native close for lazy unstarted sessions), and aggregate cleanup errors on `Run` without masking the scope body's primary outcome. Cleanup error recording is OOM-safe (never retaining borrowed strings; counting dropped records explicitly).

### 3.2 Lexical Context & Checked Prompt Budgets

- **Single-write & shadowing:** `scope.set(key, text)` and `scope.setJson(key, value)` (via `Codec(T)`) reject duplicate writes in the same scope (`error.DuplicateContextKey`). Revising a value happens by shadowing in a child scope; sibling-local context never leaks across parallel branches.
- **All-visible default, opt-in narrowing:** Turns automatically render **all** visible lexical keys (outermost-first, nearest-wins on shadow) as deterministic `## <key>` sections appended to the call-site prompt. Callers may narrow context explicitly via an optional filter (`.only` / `.none`).
- **Zero-copy sequential reads & ancestor freeze:** Sequential child scopes walk `parent` pointers without $O(D \times K)$ ancestor deep-copying. While any child scope or parallel branch is active, mutating any ancestor up to `root` is rejected (`error.ScopeBusy`), or an immutable snapshot is frozen once on `fanOut` entry so concurrent readers never race with ancestor writes.
- **Checked-arithmetic pre-allocation sizing:** Measure total rendered prompt bytes with checked arithmetic (`std.math.add`) and enforce `max_prompt_bytes` *before* allocating. Oversized inputs fail pre-dispatch (`error.PromptTooLarge`) in PR 2; explicit bounded file spillover (`artifacts/`) lands in PR 3.

### 3.3 Sessions, Verbs, Single Error Channel & Failure Taxonomy

- **Verbs on `*Session` with explicit active `scope`:** Workflow calls address the conversational participant directly — `session.generate(T, scope, prompt, opts)` for typed answers and `session.prompt(scope, prompt, opts)` for schema-free plain prose — passing the active `scope: *Scope` explicitly so cross-scope reuse of an outer warm session always renders the active child's shadowed context and attributes events to the active child scope (while keeping cleanup ownership in the creating scope). Sessions start lazily on first turn, enforce subtree reachability, and reject competing concurrent turns pre-dispatch (`error.SessionBusy`).
- **Single error channel + optional `.detail_out`:** `session.generate` returns a single Zig error union (`GenerateError!T`), allocating accepted `T` into the active `scope` by default (with an optional `.result_alloc` override for `fanOut` slot arenas). Callers needing attribution or failure metadata pass an optional caller-owned `.detail_out: ?*TurnDetail = null` (populated with copied fields before per-attempt scratch frees; race-free across concurrent branches). No double `Error!TurnResult(T)` wrapping and no generic `accept` callback in options — ordinary Zig `if`/`for` code after `generate` owns domain checks.
- **Per-attempt scratch arena & structural raw-byte disposal:** `AgentHarness.runTurnTyped(T)` places raw provider JSON and `codec.ExpandableWorkspace` in a throwaway per-attempt scratch arena and decodes `T` directly into `result_alloc` via `Codec(T).decodeWithWorkspace`. On `.completed`, raw provider bytes are discarded by construction when the scratch arena unwinds. On wire rejection, `TypedTurnOutcome(T).invalid_output` already ships structured `diagnostic: WireDiagnostic` (`reason`, `offset`, `path`) owned in `TypedTurnReport(T).arena` alongside the raw output bytes, ready for PR 2 concise wire repair without parsing strings.
- **Four-way failure separation:**
  1. **Pre-dispatch rejections** (`InvalidRole`, `PromptTooLarge`, `UnknownContextKey`, `DuplicateContextKey`, `ScopeBusy`, `ScopeEnded`, `SessionBusy`, `SessionClosed`, `SessionOutOfScope`) → zero provider work.
  2. **Local `codec.ResourceError`** (`OutOfMemory`, `PlanFull`, `DepthLimit`, `ProbeLimit`, `SizeOverflow`, `Inconsistent`) → abort immediately; **never read `codec.Diagnostic` (undefined/UB)**, never send a corrective prompt, and record distinctly as a local fault (never misclassified as `.invalid_output`).
  3. **Wire-validation failure (`.invalid_output`)** → `Workflow` owns bounded repair (default max 3 attempts) **only** on a completed, continuable session, reading `TypedTurnOutcome(T).invalid_output.diagnostic` (`WireDiagnostic`: `reason`, `offset`, `path`) to send a **concise diagnostic follow-up** rather than re-sending the full base prompt, and tracking `(generation, attempt)` separately so repairs never shift logical turn numbering.
  4. **Workflow semantic rejection & honest `.uncertain`:** Domain rejections (e.g., incomplete peer-review coverage) are handled explicitly by ordinary Zig code (not conflated with wire repair). Delivery uncertainty (`.uncertain`) is never auto-retried, poisons the uncertain session against blind replay, and blocks dependent stages.

### 3.4 Structured Concurrency (`fanOut`) & Command Evidence (`cmd`/`check`)

- **Promise-3 `fanOut` with `std.Io.Group.concurrent` + `std.Io.Select(U)`:**
  - Always use `std.Io.Group.concurrent` (never `Group.async`, which may run inline and deadlock hold gates) inside an inner lexical block with `defer group.cancel(io)` strictly inside shared memory and slot-arena lifetimes.
  - **Never add an inline fallback for `error.ConcurrencyUnavailable`** (causes deadlocks and dropped cancellations); propagate `error.ConcurrencyUnavailable` cleanly while `defer group.cancel(io)` drains already-started workers.
  - Enforce `max_concurrent` and `CHAPTER-0002` **`.until` early-completion** using Zig `0.17.1`'s built-in `std.Io.Select(U)`: evaluate the comptime predicate after each accepted result *before* dispatching more work; on match, keep only results the predicate saw, cancel remaining workers, discard late results, and join all workers before returning.
  - **Zero-copy arena adoption:** Pre-create one heap-allocated `*ArenaAllocator` per slot before spawning (never moving an `ArenaAllocator` by value while an `Allocator` points to it), pass each slot's allocator as `.result_alloc` to `generate`, and adopt winning slot arenas into the parent scope after `group` joins — eliminating manual field-by-field deep-copy boilerplate.
- **Deterministic command evidence (`cmd` / `check`):** Routed through `Driver` (backed by `transport/proc.zig`'s supervised process-run entry point in `LiveDriver` and replayable in `TapeDriver`) to capture exit status, stdout, and stderr. A nonzero exit code is normal evidence (`CommandResult`), not an error; only spawn, I/O, or cancellation failure returns an error. `check` runs a command and records its structured result into lexical scope via `setJson`.

### 3.5 Live Watchability (`run.jsonl`) & Deterministic Rehearsal (`TapeDriver`)

- **Concrete append-only `run.jsonl`:** `Workflow` writes structured append-only lifecycle events (`run.started/ended`, `scope.began/ended`, `value.set`, `session.created/closed`, write-ahead `turn.started` with rendered prompt metadata, `turn.attempt_rejected` with raw bytes + diagnostic, `turn.ended` with usage/outcome, `cmd.started/ended`) directly to `run.jsonl` **as each step starts and finishes** so live runs are immediately watchable (`tail -f`), while comptime `Driver` (`RecordDriver` / `TapeDriver`) handles recording composition and test substitution.
- **Cancel-safe atomic line writes:** Because `std.Io.File.Writer` returns `Io.Cancelable`, wrap `run.jsonl` writes in `io.swapCancelProtection(.blocked)` around `mu.lockUncancelable(io)` + single-buffer write so cancellation can neither tear a JSONL line nor silently consume the caller's cancellation flag. Recording failures after a completed provider effect latch as diagnostic health without overriding the primary workflow result.
- **One compiled workflow for live and `TapeDriver`:** Running the identical compiled workflow function against `LiveDriver` or `TapeDriver` validates full prompt rendering, `Codec(T)` decoding, failure handling, and cancellation (using sleep-free `HoldGate` barriers) with zero credentials or network access.

---

## 4. Distributed Execution via Rex (Phase 1)

`agent` core keeps **zero Rex dependency** (an optional, non-gating OSC 7501 terminal status seam reports progress when `REX_BLOCK` is set). Optional Rex distribution layers strictly above `Workflow` inside `LiveDriver` with zero custom remote daemon or RPC protocol. Empirical `rex 1.0.2-preview.3` (API rev 41) wire observations live in [rex-api-rev41-notes.md](rex-api-rev41-notes.md).

**Phase 1 behavioral contract** (single explicitly targeted remote agent turn first, then remote continuation and bounded multi-host fan-out):

1. **Explicit targeting & capability check:** Require an explicit remote host target (`-S HOST`; never silently falling back to local execution) and verify remote `agent` capability/version compatibility before dispatch.
2. **Resolved bindings, not opaque remote roles:** Pass the workflow's resolved route, model, effort, and access explicitly to the remote invocation and confirm effective selection — never delegate model or permission choice to a remote host's local role table.
3. **Workspace precondition:** If the target remote workspace directory does not exist, fail cleanly before dispatch. Never auto-create an empty directory for a coding agent; provisioning or syncing remote checkouts is outside Phase 1.
4. **Private file I/O & secret hygiene:** Never place prompts, steering payloads, or secrets in command arguments or remote environment overrides. Exchange prompts, schemas, steering inputs, and structured results via private files (`--prompt-file`, `--output-schema`, `--result-file` + `rex cp`), and never parse PTY scrollback for structured answers.
5. **Atomic result publish:** Remote turns publish a result file atomically (complete on disk or absent, never partial) carrying run/step and session identity, final outcome, and validated/prose output (or rejected output + diagnostics), harvested cleanly before closing the remote block.
6. **Disconnect reconciliation & honest cancellation:** Reconcile transport drops by deterministic step label (`<run-id>:<step-path>`) before ever considering re-dispatch. A missing remote block after a disconnect does **not** prove the step never ran — report `uncertain` and never silently replay mutating work. On cancellation, request bounded remote termination and report an unconfirmed stop honestly if the remote host is unreachable while allowing local joins to complete.
7. **Trust boundary:** Rely solely on host-local provider logins or private host-local key files inside a single-user, OS-authenticated trust domain.

---

## 5. Staged Delivery Sequence & Proving Gates

Build `Workflow` strictly atop the landed `AgentHarness` seam:

1. **PR 1 — `AgentHarness` + `EventStream` + `SessionStore` + `os.zig` & `--idle-timeout` (Landed):** Store-free `AgentHarness` closed tagged union (`codex_exec`) with structured `WireDiagnostic` on `TypedTurnOutcome(T).invalid_output`, Owned-PULL `EventStream` (`pushStatus`/`tryPush`/`pushUntil`/`tryNext`), zero `*anyopaque` in `zig/src/`, comptime-bound `zig/src/os.zig` (`os/linux.zig` + `os/macos.zig`, zero `UnsupportedPlatform` stubs, zero public raw OS descriptors), portable `std.Io` `transport/proc.zig` over `os.ProcessGroup` (instant cancellation, zero 50 ms poll tick), `--idle-timeout` (default `10m` on CLI, `null` in library APIs; no default blanket wall-clock turn timeout), `SessionStore` schema v2 (`error.UnsupportedVersion` on legacy v1), and clean `aarch64-macos` cross-compilation.
2. **PR 2 — Core `Workflow` + Comptime Duck-Typed `Driver` (≤ 600–900 prod LOC):** `Workflow(comptime Driver: type)` (`LiveDriver`, `TapeDriver`, `RecordDriver`), `Run`, `Scope`, `Session`, `Context`, concise wire repair, and streaming `run.jsonl`. **Proving gate:**
   - One real **2-turn live `codex_exec` warm conversation** (`prompt` → `generate(T)` with nested slices and `set`/`setJson`).
   - The **exact same compiled workflow function** executed offline against `TapeDriver` with zero leaks in `Debug` and `ReleaseSafe` (verified via `DebugAllocator` in example `main()`).
   - **Mid-turn watchable `run.jsonl`** verified on disk before turn 1 completes.
   - **14-case adversarial `TapeDriver` matrix** covering wire repair (1→2 success and 3× cap), `codec.ResourceError` (`DepthLimit` without reading `Diagnostic`), `.uncertain` no-retry & session poison, tombstoned post-exit scope/session misuse, `PromptTooLarge`, and dual primary + close error aggregation.
   - **Mechanical seam check:** zero `*anyopaque`, zero re-declared `AgentHarness`/`TurnOutcome`/`Event` types, and zero `config`/`store`/`providers` imports in `zig/src/workflow/`.
3. **PR 3 — `fanOut` (`std.Io.Select`), `cmd`/`check` & First Real Workflow Binary:** Bounded `fanOut` (`std.Io.Group.concurrent` + `std.Io.Select(U)` with `max_concurrent`, `.until`, zero-copy arena adoption, and `HoldGate` cancel proofs), `Driver`-routed `cmd`/`check` (via `transport/proc.zig`), bounded context spillover, and a compiled workflow binary (sprint planner/critic).
4. **PR 4 — Remaining `AgentHarness` Variants, Unified `--session` CLI & Rex Phase 1:** Add `.codex_app`, `.claude`, `.agy`, and native embedded `.pi` to `AgentHarness`; add `fork`, `detach`, and `steer` on routes that support them plus the `permission` `Event` variant on `EventStream`; add `steer.sock` + `queue/` unified `--session`/`--steer` + `--prompt-file`/`--result-file` to `SessionStore` + `agent` CLI; and wire Rex rev 41 detached blocks + `rex cp` into `LiveDriver` once local V1 is proven.

### Verified `codex-cli 0.177.3` Probe Findings

Empirical live probes on Bob against `codex-cli 0.177.3` verified the exact wire and CLI behavior `codex_cli.zig` relies on:

- **Identical `SIGINT` / `SIGTERM` interruption & resume:** Both signals exit cleanly in ~2.0 s (`returncode=1`, no trailing stdout JSONL), flush the rollout with `turn_aborted` (`"reason":"interrupted"`), and resume cleanly via `codex exec --sandbox <mode> resume <thread_id> --json` with cached tokens preserved.
- **Full 5-field `usage`:** `turn.completed` emits all five fields (`input_tokens`, `cached_input_tokens`, `cache_write_input_tokens`, `output_tokens` inclusive of `reasoning_output_tokens`, and `reasoning_output_tokens`).
- **Removed `--full-auto` & `resume` flag placement:** `--full-auto` is removed (`rc=2`), `--sandbox <mode>` must precede `resume`, and `-c 'approval_policy="never"'` silences non-interactive approval warnings on stderr.
- **Verified read-only isolation & schema flags:** `--sandbox read-only`, `--skip-git-repo-check`, `--ephemeral`, `--ignore-user-config`, `--ignore-rules`, `--disable hooks`, `--output-schema <FILE>`, `-o <FILE>`, `-C <DIR>`, `-c 'approval_policy="never"'`, `-c 'web_search="disabled"'`, and `-c 'mcp_servers={}'` all work together cleanly (`rc=0`); passing `-` with the prompt on stdin avoids non-TTY `Reading additional input from stdin...` stderr noise.

### Deferred Scope Guardrails

Deliberately excluded from V1 core so `Workflow` stays small, proven, and free of speculative machinery: compiler-instrumentation coverage gates (`cov.zig`/sancov); generalized `ShapeGraph` projection and Mermaid/ASCII viewers; custom web/desktop UIs (`z-kit` owns UI externally); automatic crash-recovery replay VMs (`.branch_live`/`.overlay_script`); `PromiseLoop`, `Service`, and `supervise` frameworks; AST extractors or purity linters; and Rex operational control planes (pointer-file `attach`/`status`/`wait`/`cancel`, automated `gc`, socket forwarding).
