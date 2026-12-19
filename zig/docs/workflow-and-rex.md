# Zig Layer-2 Workflow API & Rex Phase 1 Design

Status: **active** · Companion to [CHAPTER-0002](../../docs/chapters/CHAPTER-0002-headless-zig-harness.md), [architecture-and-libraries.md](architecture-and-libraries.md), and [rex-api-rev41-notes.md](rex-api-rev41-notes.md)

---

## 1. Author Experience & Strict Three-Layer Seam

A workflow in `agent-harness/zig` is **an ordinary Zig function**: write loops, branches, domain checks, and error handling directly in Zig, record facts into lexical scope context, open role-decoupled sessions owned by that scope, request plain prose or typed `Codec(T)` structured outputs with prompts at the call site, run bounded parallel branches with structured cancellation and cleanup, and stream every step live to `run.jsonl`. There is **no workflow DSL, no static AST extractor, no custom linter, no VTable framework, and no opaque tactic wrappers**.

Layer 2 (`zig/src/workflow/`) sits strictly on top of Layer 1 (`zig/src/harness/`):

- **Layer 1 owns execution (`zig/src/harness/`):** Closed tagged union `Driver = union(enum) { codex_exec, codex_app_server, claude, agy, pi, tape }` + `switch`, store-free `Session` (`runTurn`, single-pass `runTurnTyped(T)` via `Codec(T).decodeWithWorkspace`, `steer`, `fork`, `detach`, `close`, `deinit`), value-based `Continuation`, `std.Io`-only cancellation, and a single supervised process-run entry point in `transport/proc.zig`. Layer 1 **never retries** and **never imports `config.zig` or `store.zig`**.
- **Layer 2 owns orchestration (`zig/src/workflow/`):** Because Layer 1's `Driver` is a concrete closed union (including `tape`), **`Run`, `*Scope`, and `*Session` are concrete, non-generic Zig structs** — zero VTables (`*anyopaque`), zero `Run(comptime Driver)` generic infection across workflow signatures, and full support for mixing live and `tape` role bindings in the same run.
- **Zero Layer-1 duplication (mechanical boundary):** `zig/src/workflow/` calls `harness.Session` directly. It must contain **zero** `*anyopaque`, **zero** re-declared `Driver`/`Outcome`/`Event` types, **zero** direct `Codec(T).decode` plumbing, and **zero** imports of `config.zig`, `store.zig`, or `providers/`.

---

## 2. Gimbal Heritage: Port vs. Re-Engineer vs. Drop

The Layer-2 authoring model preserves the ~6% core of `tylergannon/gimbal` that makes workflows readable, watchable, and easy to improve (~1,500–2,100 non-test Zig LOC total), re-engineers the transport/concurrency/type machinery for pure Zig `0.17.1` + Rex, and drops UI, plugin, and Go-era bloat:

| Disposition | Subsystems & Semantics |
| --- | --- |
| **Port Directly** *(preserve mental model)* | Ordinary host-language control flow; lexical `Scope` tree with per-name ordinal paths (`lap.3/bakeoff.1`) and nearest-wins child shadowing; single-write `set`/`setJson` with **all visible context delivered by default** (opt-in narrowing filter); verbs on `*Session` (`generate`, `prompt`) with lazy native creation and 1-turn-at-a-time atomic guard; role-to-binding decoupling; bounded 3-attempt repair strictly on wire `.invalid_output`; cancel-protected scope teardown with root-aggregated `CloseError`; `cmd` (nonzero exit is normal evidence, not an error) & `check`; live append-only `run.jsonl` (non-overriding latched log errors) + 5-field usage rollup. |
| **Re-Engineer for Zig `0.17.1` + Rex** | Replace Go `backend.Connection` interfaces, SSH tunnels, `taskdaemon`, and file-tailing spools with **Rex** detached blocks + `rex cp` (layered above Layer 2); replace `polytype`/reflection/JSON Schema validators with [`tylergannon/json.zig`](https://github.com/tylergannon/json.zig) `Codec(T)` + per-attempt scratch arenas; replace Go goroutines/`Group` with `std.Io.Group.concurrent` + built-in **`std.Io.Select(U)`** (for `CHAPTER-0002` `.until` early-completion) + parent-adopted slot arenas; replace segmented `runstore` replay VM with Layer-1 `Driver.tape` + write-ahead `intent`/`settled` records in `run.jsonl`; replace `tiktoken` + binary search with checked byte budgets (+ Slice 2 file spillover); send a **concise diagnostic follow-up** on multi-turn wire repair instead of re-sending the entire base prompt. |
| **Drop Completely** *(do not port or inherit leaks)* | Web UI (`web/`, SvelteKit, `skgo`, observation reducer, hosted chat) and native macOS Swift app; `.so` plugin registry, River/Postgres/S3/age/OAuth; static Go AST graph extractor, `gimballint`, `polytype` codegen; `Interactive()`, `WithSupervisor`, live control sockets; and Gimbal's own Layer-1 seam leaks (Claude `__gimbal_completion_value` wrapper, Claude error-string sniffing in workflow code, unchecked adapter type assertions, synthetic OpenCode event fabrication, no-op `Close` shims). Defer `Service` and `PromiseLoop` out of V1 core until concrete workflows justify them. |

---

## 3. Core Layer-2 Workflow Contracts

### 3.1 Runs, Pointer-Stable Scopes & Bounded Teardown

- **Run separation & role bindings:** A `Run` separates its evidence directory (`run.jsonl`, step artifacts) from the target workspace directory (`workdir`), binds logical workflow roles to concrete Layer-1 driver configs (`provider`, `model`, `effort`, required `access`, optional `host`) at startup, and keeps workflow code provider- and host-agnostic. Unbound roles fail pre-dispatch with an error (never panicking).
- **Tombstoned `Run`-owned headers + immediate state release:** Tiny `ScopeHeader` and `SessionHeader` nodes live in `Run`'s thread-safe arena with atomic tombstone states, while heavy `ScopeState` arenas are freed immediately on `scope.end()`. Returning or passing `*Scope` / `*Session` never creates stack-pinned dangling parent pointers, and post-exit misuse deterministically returns `error.ScopeEnded` / `error.SessionClosed`.
- **Deterministic scope identity:** Child scopes derive deterministic ordinal paths from their parent (`root/critics.1/review.2`) independent of concurrent completion order.
- **Cancel-protected, single-deadline LIFO teardown:** On `scope.end()`, enter `io.swapCancelProtection(.blocked)`, compute **one shared monotonic `.awake` deadline** for the entire scope exit, close active child scopes first and owned started sessions in reverse creation order (skipping native close for lazy unstarted sessions), and aggregate cleanup errors on the `Run` without masking the scope body's primary outcome. Cleanup error recording is OOM-safe (never retaining borrowed strings; counting dropped records explicitly).

### 3.2 Lexical Context & Checked Prompt Budgets

- **Single-write & shadowing:** `scope.set(key, text)` and `scope.setJson(key, value)` (via `Codec(T)`) reject duplicate writes in the same scope (`error.DuplicateContextKey`). Revising a value happens by shadowing in a child scope; sibling-local context never leaks across parallel branches.
- **All-visible default, opt-in narrowing:** Turns automatically render **all** visible lexical keys (outermost-first, nearest-wins on shadow) as deterministic `## <key>` sections appended to the call-site prompt. Callers may narrow context explicitly via an optional filter (`.only` / `.none`).
- **Zero-copy sequential reads & ancestor freeze:** Sequential child scopes walk `parent` pointers without $O(D \times K)$ ancestor deep-copying. While any child scope or parallel branch is active, mutating any ancestor up to `root` is rejected (`error.ScopeBusy`), or an immutable snapshot is frozen once on `fanOut` entry so concurrent readers never race with ancestor writes.
- **Checked-arithmetic pre-allocation sizing:** Measure total rendered prompt bytes with checked arithmetic (`std.math.add`) and enforce `max_prompt_bytes` *before* allocating. Oversized inputs fail pre-dispatch (`error.PromptTooLarge`) in Slice 1; explicit bounded file spillover (`artifacts/`) lands in Slice 2.

### 3.3 Sessions, Verbs, Single Error Channel & Failure Taxonomy

- **Verbs on `*Session` with explicit active `scope`:** Workflow calls address the conversational participant directly — `session.generate(T, scope, prompt, opts)` for typed answers and `session.prompt(scope, prompt, opts)` for schema-free plain prose — passing the active `scope: *Scope` explicitly so cross-scope reuse of an outer warm session always renders the active child's shadowed context and attributes events to the active child scope (while keeping cleanup ownership in the creating scope). Sessions start lazily on first turn, enforce subtree reachability, and reject competing concurrent turns pre-dispatch (`error.SessionBusy`).
- **Single error channel + optional `.detail_out`:** `session.generate` returns a single Zig error union (`GenerateError!T`), allocating accepted `T` into the active `scope` by default (with an optional `.result_alloc` override for `fanOut` slot arenas). Callers needing attribution or failure metadata pass an optional caller-owned `.detail_out: ?*TurnDetail = null` (populated with copied fields before per-attempt scratch frees; race-free across concurrent branches). No double `Error!TurnResult(T)` wrapping and no generic `accept` callback in options — ordinary Zig `if`/`for` code after `generate` owns domain checks.
- **Per-attempt scratch arena & structural raw-byte disposal:** Layer 1's `runTurnTyped(T)` places raw provider JSON and `codec.ExpandableWorkspace` in a throwaway per-attempt scratch arena and decodes `T` directly into `result_alloc` via `Codec(T).decodeWithWorkspace`. On `.ok`, raw provider bytes are discarded by construction when the scratch arena unwinds; on rejection, raw bytes and copied `WireDiagnostic` paths are retained before unwinding.
- **Four-way failure separation:**
  1. **Pre-dispatch rejections** (`InvalidRole`, `PromptTooLarge`, `UnknownContextKey`, `DuplicateContextKey`, `ScopeBusy`, `ScopeEnded`, `SessionBusy`, `SessionClosed`, `SessionOutOfScope`) → zero provider work.
  2. **Local `codec.ResourceError`** (`OutOfMemory`, `PlanFull`, `DepthLimit`, `ProbeLimit`, `SizeOverflow`, `Inconsistent`) → abort immediately; **never read `codec.Diagnostic` (undefined/UB)**, never send a corrective prompt, and record distinctly as a local fault (never misclassified as `.invalid_output`).
  3. **Wire-validation failure (`.invalid_output`)** → workflow layer owns bounded repair (default max 3 attempts) **only** on a completed, continuable session, sending a **concise diagnostic follow-up** naming `(reason, offset, path)` rather than re-sending the full base prompt, and tracking `(generation, attempt)` separately so repairs never shift logical turn numbering.
  4. **Workflow semantic rejection & honest `.uncertain`:** Domain rejections (e.g., incomplete peer-review coverage) are handled explicitly by ordinary Zig code (not conflated with wire repair). Delivery uncertainty (`.uncertain`) is never auto-retried, poisons the uncertain session against blind replay, and blocks dependent stages.

### 3.4 Structured Concurrency (`fanOut`) & Command Evidence (`cmd`/`check`)

- **Promise-3 `fanOut` with `std.Io.Group.concurrent` + `std.Io.Select(U)`:**
  - Always use `std.Io.Group.concurrent` (never `Group.async`, which may run inline and deadlock hold gates) inside an inner lexical block with `defer group.cancel(io)` strictly inside shared memory and slot-arena lifetimes.
  - **Never add an inline fallback for `error.ConcurrencyUnavailable`** (causes deadlocks and dropped cancellations); propagate `error.ConcurrencyUnavailable` cleanly while `defer group.cancel(io)` drains already-started workers.
  - Enforce `max_concurrent` and `CHAPTER-0002` **`.until` early-completion** using Zig `0.17.1`'s built-in `std.Io.Select(U)`: evaluate the comptime predicate after each accepted result *before* dispatching more work; on match, keep only results the predicate saw, cancel remaining workers, discard late results, and join all workers before returning.
  - **Zero-copy arena adoption:** Pre-create one heap-allocated `*ArenaAllocator` per slot before spawning (never moving an `ArenaAllocator` by value while an `Allocator` points to it), pass each slot's allocator as `.result_alloc` to `generate`, and adopt winning slot arenas into the parent scope after `group` joins — eliminating manual field-by-field deep-copy boilerplate.
- **Deterministic command evidence (`cmd` / `check`):** Reuse `transport/proc.zig`'s supervised process-run entry point (`pgid = 0`, `PR_SET_PDEATHSIG`, `-pgid` teardown) to capture exit status, stdout, and stderr. A nonzero exit code is normal evidence (`CommandResult`), not an error; only spawn, I/O, or cancellation failure returns an error. `check` runs a command and records its structured result into lexical scope via `setJson`.

### 3.5 Live Watchability (`run.jsonl`) & Deterministic Rehearsal (`Driver.tape`)

- **Closed `Sink` union (`Sink = union(enum) { none, jsonl, memory }`):** Emit structured append-only lifecycle events (`run.started/ended`, `scope.began/ended`, `value.set`, `session.created/closed`, write-ahead `turn.started` with rendered prompt metadata, `turn.attempt_rejected` with raw bytes + diagnostic, `turn.ended` with usage/outcome, `cmd.started/ended`) to `run.jsonl` **as each step starts and finishes** so live runs are immediately watchable (`tail -f`).
- **Cancel-safe atomic line writes:** Because `std.Io.File.Writer` returns `Io.Cancelable`, wrap `JsonlSink.emit()` in `io.swapCancelProtection(.blocked)` around `mu.lockUncancelable(io)` + single-buffer write so cancellation can neither tear a JSONL line nor silently consume the caller's cancellation flag. Recording failures after a completed provider effect latch as diagnostic health without overriding the primary workflow result.
- **One compiled workflow for live and `tape`:** Running the identical compiled workflow function against Layer 1's `Driver.tape` validates full prompt rendering, `Codec(T)` decoding, failure handling, and cancellation (using sleep-free `HoldGate` barriers) with zero credentials or network access.

---

## 4. Distributed Execution via Rex (Phase 1)

`agent` core keeps **zero Rex dependency** (an optional, non-gating OSC 7501 terminal status seam may report progress when `REX_BLOCK` is set). Optional Rex distribution layers strictly above Layer 2 with zero custom remote daemon or RPC protocol. Empirical `rex 1.0.2-preview.3` (API rev 41) wire observations live in [rex-api-rev41-notes.md](rex-api-rev41-notes.md).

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

Build Layer 2 strictly in order — **never** write workflow runtime code ahead of Layer 1:

1. **Slice 0 — Layer-1 Seam Prerequisite (hard gate):** Land store-free `zig/src/harness/` on `origin/dev` (closed `Driver` union with `codex_exec` + `tape`, `runTurnTyped(T)`, `std.Io` cancel bridging `proc.zig`, and Sprint 0019 seam fixes).
2. **Slice 1 — Lean Layer-2 Core (≤ 600–900 prod LOC):** `Run`, `Scope`, `Session`, `Context`, concise wire repair, and streaming `run.jsonl`. **Proving gate:**
   - One real **2-turn live `codex_exec` warm conversation** (`prompt` → `generate(T)` with nested slices and `set`/`setJson`).
   - The **exact same compiled workflow function** executed offline against `Driver.tape` with zero leaks in `Debug` and `ReleaseSafe` (verified via `DebugAllocator` in example `main()`).
   - **Mid-turn watchable `run.jsonl`** verified on disk before turn 1 completes.
   - **Adversarial `tape` matrix** covering wire repair (1→2 success and 3× cap), `codec.ResourceError` (`DepthLimit` without reading `Diagnostic`), `.uncertain` no-retry & session poison, tombstoned post-exit scope/session misuse, `PromptTooLarge`, and dual primary + close error aggregation.
   - **Mechanical seam check:** zero `*anyopaque`, zero re-declared `Driver`/`Outcome`/`Event` types, and zero `config`/`store`/`providers` imports in `zig/src/workflow/`.
3. **Slice 2 — Concurrency, Commands & Planner:** `fanOut` (`std.Io.Group.concurrent` + `std.Io.Select(U)` with `max_concurrent`, `.until`, zero-copy arena adoption, and `HoldGate` cancel proofs), `cmd`/`check` (via `transport/proc.zig`), bounded context spillover, and the compiled sprint planner.
4. **Slice 3 — Remote Rex Phase 1:** Wire Rex rev 41 detached blocks + `rex cp` cleanly above local V1 once Slices 0–2 are proven.

### Deferred Scope Guardrails

Deliberately excluded from V1 core so the workflow layer stays small, proven, and free of speculative machinery: compiler-instrumentation coverage gates (`cov.zig`/sancov); generalized `ShapeGraph` projection and Mermaid/ASCII viewers; custom web/desktop UIs (`z-kit` owns UI externally); automatic crash-recovery replay VMs (`.branch_live`/`.overlay_script`); `PromiseLoop`, `Service`, and `supervise` frameworks; AST extractors or purity linters; and Rex operational control planes (pointer-file `attach`/`status`/`wait`/`cancel`, automated `gc`, socket forwarding).
