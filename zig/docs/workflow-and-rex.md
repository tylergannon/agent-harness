# Zig 0.17.1 Workflows, Rehearsals & Rex Distribution

Status: **active** · Pinned compiler: [Zig 0.17.1](../.zigversion) · Companion to [CHAPTER-0002](../../docs/chapters/CHAPTER-0002-headless-zig-harness.md) and [architecture-and-libraries.md](architecture-and-libraries.md)

---

## 1. What We Are Building

A workflow in `agent-harness/zig` is **an ordinary Zig function that reads like pseudocode**: state facts once into lexical `Scope` context, open role-decoupled `Session` handles owned by that scope, request prose (`Text`) or typed `Codec(T)` outputs with prompts right at the call site, and coordinate parallel work with `Group` and `fanOut`. There are no throwaway per-step `In` structs, no workflow DSL, no AST scraper, no custom linter, and no distributed control-plane daemon.

Because `Scope` is parameterized at `comptime` over a six-operation duck-typed **`Driver`** (`sessionStart`, `sessionFork`, `sessionSteer`, `sessionClose`, `turn`, `cmd` — zero `VTable`, zero `*anyopaque`), the **exact same workflow function** runs in three modes:

1. **Live (`LiveDriver`):** Runs real agent sessions locally via Zig `Session` or on remote machines over **Rex** detached blocks — surviving laptop sleep and network drops without a workflow replay VM.
2. **Rehearsed (`ScriptDriver`):** Runs the real workflow function in **~5ms for `$0`** against deterministic scripted outcomes, testing scope shadowing, multi-turn sessions, forks, `Group`/`fanOut` cancellation, and invalid-output self-repair while saving the **literal rendered `prompt.md`** bytes downstream agents would receive.
3. **Replayed / Chained (`TapeDriver`):** Feeds any recorded `runs/<run-id>/` directory back into the workflow — as a `$0` strict regression proof (`.strict`), a targeted single-step override (`.overlay_script`), or a fast prompt-iteration loop replaying upstream steps for `$0` and switching live at the first edited prompt (KISS `.branch_live`).

Every mode writes the **exact same `runs/<run-id>/` layout** (`run.json`, `run.jsonl`, `steps/*/prompt.md`, `response.{md,json}`, `graph.json`), projected by one `shape.zig` pass for postmortem debugging and external `z-kit` / Mermaid / ASCII / evaluator-agent views.

```mermaid
flowchart LR
    RunFn["Ordinary Zig Workflow Function + RoleBindings"] --> Rec["RecordDriver (Unified Run Writer)"]

    subgraph Chain["Comptime Duck-Typed 6-Op Driver (sessionStart/Fork/Steer/Close, turn, cmd)"]
        Rec --> Tape["TapeDriver (reads prior run.jsonl + steps/)"]
        Tape -- "cache hit (source=tape)" --> Rec
        Tape -- "miss / prompt edit / --from-step" --> Next["LiveDriver (Zig Session + Rex) or ScriptDriver ($0 test)"]
    end

    Rec --> Dir["Unified runs/{run-id}/ (run.json, run.jsonl, steps/*/prompt.md + response, graph.json)"]
    Dir -- "Feed back into future run" --> Tape
    Dir --> Proj["Shape Projector (shape.zig)"]
    Proj --> Graph["graph.json (Single Run, Chained Run, or Merged Rehearsals)"]
    Graph --> Viewers["External z-kit Canvas · Mermaid · ASCII · Evaluator Agents"]
```

---

## 2. Behavioral Contracts (Core & Layered Primitives)

**No-Wrappers Rule:** Ship crisp, composable primitives — never opaque tactic wrappers like `BakeOff()` or `CritiqueLoop()`.

### 2.1 Core Primitives (Day 1)

| Primitive (`zig/src/workflow/`) | Behavioral Contract & Invariants |
| --- | --- |
| **`Run` + `Scope` tree** (`scope.zig`) | `Run` separates `project` (where `<project>/runs/<run-id>/` lives) from `workdir` (target repo), binds the `RoleBinding` map, and aggregates cleanup/recording errors without masking the workflow verdict. Child scopes carry deterministic hierarchical keys with auto-incrementing ordinals (`root/fix.1`, `root/fix.2`, `root/critics.1/0`). **`scope.deinit()` cleanup order:** children first → adopted sessions (bounded **10s** timeout under `io.swapCancelProtection(.blocked)`; lazy sessions that never ran Turn 1 skip native close; close errors aggregate without masking body errors) → adopted services in LIFO order. **Reachability:** a session is valid in its owning scope and any descendant scope, and rejected outside that subtree or after owner exit. |
| **Lexical context & spillover** (`scope.zig`, `spill.zig`) | `set`, `setJson`, and `check` enforce **single-write-per-scope** (second write to the same key in one scope fails; revision happens by shadowing in a child scope). On `generate`, walk parent pointers (nearest wins per key, rendered outermost-first as `## <key>\n\n<string or compact Codec JSON>`) and assemble `prompt + "\n\n" + context` (nothing appended if empty). Support per-turn `.context_keys` filtering and optional `.context_template`. **Two-tier byte-budget spillover (zero BPE tokenizer):** single entry **>32 KiB** or aggregate **>96 KiB** spills atomically to content-addressed `<run_dir>/artifacts/values/<scope>/<key>.{txt,json}` with bounded head/tail excerpt + `Complete value: <path>`. Remote Rex turns dedup-push unpushed artifact hashes via `rex cp` and rewrite `<path>` to the remote path; explicit `task_files` attaches non-spilled binary/input files. |
| **Cognitive `Role`s & `RoleBinding`** (`roles.zig`) | Roles are open `[]const u8` strings with recommended constants (`sprint_planning`, `architectural_critique`, `qa_orchestration`, `code_review`, `code_research`, `coding`, `devops`). Bound at run startup to `{ route, model, effort, host, access }` so workflow code never hardcodes providers, models, or hosts. |
| **Lazy scope-owned `Session`, `fork`, `generate` & `steer`** (`scope.zig`, `driver.zig`) | `scope.session(role, opts)` returns a lazy handle adopted by `scope` (native session opens on Turn 1; free if unused). `session.fork(child_scope, name)` clones parent history on the parent's binding and is adopted by `child_scope` (free lazy handle if parent never ran Turn 1). `generate` supports **first-class prose (`Text`, no schema — >60% of real turns)** and **typed `Codec(T)` structs** decoded into caller-owned `result_alloc` via `Codec(T).decodeWithWorkspace` + scratch `ExpandableWorkspace` whenever `!C.Workspace.is_fixed` ([root.zig](../src/root.zig), [meta.zig](../src/meta.zig)), with prompts passed at the call site (inline literal, file-local `const`, or `@embedFile`). **Automatic invalid-output self-repair:** on `Codec(T)` validation failure, re-ask the *same* session up to `max_validation_attempts = 3` (configurable to `1` in tests) with `codec.Diagnostic` (path, byte offset, reason). **`DeliveryUncertain` halts immediately without silent retry.** Discard raw provider bytes immediately on `.ok`; retain `raw_output` + `codec.Diagnostic` strictly on `.invalid_output`. `session.steer(msg)` returns whether the mid-turn steer landed. |
| **Deterministic commands (`cmd` & `check`)** (`cmd.zig`) | `cmd` runs an argv in `workdir` (`pgid = 0` + Linux `PR_SET_PDEATHSIG` locally; `>stdout.log 2>stderr.log` over Rex) and returns `{ exit_code, stdout, stderr }`. **Nonzero exit is NOT an error** — only spawn, cancel, or IO failure returns an error. `check` (~20 LOC on `cmd` + `setJson`) runs `cmd` and injects `{ command, args, workdir, exit_code, stdout, stderr }` into scope context as deterministic evidence. |
| **Structured concurrency (`Group`, `fanOut`, scoped `for`)** (`group.zig`, `fan_out.zig`) | **`Group`:** heterogeneous named child scopes (`research.1/backend.1`, `research.1/frontend.1`) on `std.Io.Group`; first error cancels siblings; `wait()` joins all workers before returning. **`fanOut`:** homogeneous collection on `std.Io.Group` + bounded `std.Io.Queue` with slot-refilling `.concurrency` and synchronous `.until` early-completion predicate; on match, stops dispatch, cancels local and remote work, drains and frees late worker arenas, and joins all workers ([Promise 3](../README.md#three-promises)). **Scoped `for`:** ordinary Zig `for` creating and defer-closing a child scope per iteration. |

### 2.2 Clean Layered Primitives (Zero Coupling into Core)

| Layered Module | Est. LOC | Contract |
| --- | ---: | --- |
| **`PromiseLoop`** (`promise_loop.zig`) | ~150–200 | Composes `Scope` + `planner.generate(Plan)` (`tasks`, `next: ?u32`) + `backlog.md` + **`task_scope.localText()`**. Each lap asks the planner to revise the backlog and choose `next` (or `null` to stop dispatch), opens a fresh `task_scope` seeded with `"task"`, and feeds *only* `task_scope.localText()` back as `"Previous task record"` without polluting the outer scope. Keeps dispatch end separate from workflow-owned goal validation. |
| **`Service`** (`service.zig`) | ~120–180 | Scope-owned foreground process group (`pgid = 0`), optional atomic `$ENV_FILE` readiness publication (e.g., ephemeral `DATABASE_URL`/`WEB_URL`), unexpected-exit watcher (even exit `0`) cancelling the owning scope, and LIFO `SIGTERM → SIGKILL` teardown in `scope.deinit()` under `io.swapCancelProtection(.blocked)`. |
| **Pluggable Supervision** (`supervise.zig`) | ~100–150 | Turn-event observer (`TurnEvent` stream) + caller-supplied `Screener` callback + `session.steer(msg)` — **zero Jev / `TYPESAFE_API_KEY` hardcoding**. Advisory only; always cancelled and joined when the worker turn exits. |

---

## 3. Drivers, Unified Run Format & `-Dcoverage` Graph Proofs

### 3.1 Comptime 6-Op `Driver` Stack

The comptime duck-typed `Driver` contract exposes six operations (`sessionStart`, `sessionFork`, `sessionSteer`, `sessionClose`, `turn`, `cmd`) and six `TurnOutcome` states (`ok`, `invalid_schema`, `invalid_output`, `failed`, `uncertain`, `cancelled`).

| Driver (`zig/src/workflow/`) | Contract & Guarantees |
| --- | --- |
| **`LiveDriver`** (`driver.zig`) | Dispatches local turns to native Zig `Session` and remote turns/commands to `workflow/rex.zig`. Decodes typed outputs via `Codec(Out).decodeWithWorkspace` into caller-owned `result_alloc`, freeing scratch buffers and discarding raw provider bytes on `.ok`. |
| **`RecordDriver(Inner)`** (`record.zig`) | Wraps any driver; writes `runs/<run-id>/`, flushes write-ahead `intent` under `std.Io.Mutex` before dispatch, appends `session_*`/`settled`/`warning` NDJSON to `run.jsonl`, writes `prompt.md`, `context.json`, canonical `response.json` via **`Codec(Out).encodeWithOptions(..., .{ .validate_utf8 = false })`** for already-validated live typed outputs (default `validate_utf8 = true` for `ScriptDriver`; `response.md` for `Text`), `raw_output.txt` strictly on `.invalid_output`, `stdout.log`/`stderr.log` for `cmd`/`check`, and throttled OSC 7501 `program_status`. |
| **`ScriptDriver`** (`script.zig`) | **Test/rehearsal-only** (evaporates from release builds). Protected by `std.Io.Mutex`, **always releasing the mutex before waiting on any gate or cancellation**. Matches deterministically (order-independent under `Group`/`fanOut`) by exact `step_path`/`scope_path`, `(session_name, turn_index)`, or predicates (`.fan_out_index`, `.role`, `.prompt_contains`, `.context_contains`); fails with `error.AmbiguousConcurrentScript` on ambiguous concurrent sequential rules; provides `.holdUntilCancelled(&entered_gate)` / `.okAfter(&entered_gate, ...)` for deterministic Promise 3 cancellation tests. |
| **`TapeDriver(Fallback)`** (`tape.zig`) | Indexes prior `run.jsonl` by `step_path` (order-independent under `Group`/`fanOut`) and resolves files via `artifact_dir`. Normalizes `<run_dir>` → `$RUN_DIR` in `prompt_sha256`, hashes `argv + rel_workdir` into `input_sha256` for `cmd`/`check`, decodes through current `Codec(Out).decodeWithWorkspace` (`error.TapeSchemaMismatch`), and preserves `DeliveryUncertain`. Supports **`.strict`** (fail on miss), **`.overlay_script`** (override selected steps with `ScriptDriver`), and **KISS `.branch_live`** (mutex-guarded `branched` allowing independent sibling checks inside concurrent `Group`/`fanOut` before latching at the join; one-line stderr handoff note; mid-session branch continues recorded `--session <id>` or returns `error.TapeSessionUnavailable`; **zero `git` shell-outs or working-tree policing**). |

### 3.2 Unified Run Directory & `Codec(T)` / `z-kit` Wire Contracts

```text
runs/<run-id>/
  run.json                                # RunManifest
  run.jsonl                               # Write-ahead session_*, intent, settled & warning NDJSON
  graph.json                              # Projected ShapeGraph (single run or merged rehearsals)
  artifacts/values/<scope>/<key>.{txt,json} # Content-addressed spilled scope values & large logs
  steps/
    0001-root__fix.1__turn_1/
      prompt.md                           # Literal rendered prompt bytes sent to the agent
      context.json                        # Manifest of visible scope keys & spilled paths
      response.md | response.json         # Prose (Text) or canonical Codec(Out) JSON (on ok)
      raw_output.txt                      # Unchanged raw output (strictly on invalid_output)
      meta.json                           # Full StepEvent snapshot
    0002-root__fix.1__check_1/
      stdout.log · stderr.log · meta.json
```

All wire types use plain structs + exhaustive enums (honoring [meta.zig](../src/meta.zig) struct-only union payloads), RFC 3339 string timestamps, `u32`/`i32` JS-safe counts/durations, and **`require_nullable_fields = false`** so [encode.zig](../src/encode.zig) omits null optional keys (matching `z-kit`'s `key?: T` contract):

| Schema Type | Required & Optional Wire Fields |
| --- | --- |
| **`RunManifest`** (`run.json`) | `format_version (1)`, `run_id`, `parent_run_id?`, `workflow`, `scenario?`, `driver_chain`, `started_at`, `finished_at?`, `status (running\|ok\|failed\|uncertain\|cancelled)`, `total_steps`, `total_cost_usd`. |
| **`StepEvent`** (`run.jsonl`, `meta.json`) | `event (session_start\|session_fork\|session_steer\|session_close\|intent\|settled\|warning)`, `ts`, `run_id`, `parent_run_id?`; optional step fields (omitted on run-level warnings): `step_path`, `scope_path`, `label`, `kind (turn\|cmd\|check\|service)`, `source (live\|script\|tape)`, `host (HostTarget{ kind: local\|rex\|dynamic, name? })`, `role`, `access (full\|workspace\|read_only)`, `session_name`, `session_id`, `fork_from`, `is_prose`, `attempt`, `input_sha256`, `prompt_sha256`, `out_schema_sha256`, `rex_label`, `outcome (ok\|invalid_output\|failed\|uncertain\|cancelled)`, `exit_code`, `warning_code` (e.g. `"orphan_block"`), `error_message`, `artifact_dir`, `duration_ms`, `usage (UsageSummary{ input/output/reasoning/cache_read_tokens, cost_usd })`. |
| **`ShapeGraph`** (`graph.json`) | `format_version (1)`, `workflow`, `source_runs[]`, `nodes[]` (`id` with normalized ordinals e.g. `root/critics.*/turn`, `scope_template`, `label`, `kind`, `host`, `role?`, `access?`, `session_name?`, `fork_from?`, `observed_count`, `sources[]`, `instances[]` linking `run_id`/`scenario`/`step_path`/`prompt_path`/`response_path`/`outcome`/`duration_ms`/`cost_usd`), `edges[]` (`from`, `to`, `kind: seq\|group\|fan_out\|loop_back\|branch`, `count`, `scenarios[]`). |

```mermaid
flowchart TD
    subgraph Research["scope: root/research.1 (Group: heterogeneous parallel)"]
        BE["backend · session=code-research · TAPE · ok (Text)"]
        FE["frontend · session=code-research · TAPE · ok (Text)"]
    end

    subgraph Fix["scope: root/fix.* (retained session=coder on rex:bob)"]
        Patch["coder · TAPE · iter 1,2 · ok (Text)"]
        Check["unit tests (check -> scope context) · TAPE · iter 1 exit=1 -> iter 2 exit=0"]
        QA["qa · TAPE · iter 1 fail -> iter 2 pass (Assessment)"]
        Fork["self-check (fork_from=coder) · TAPE · ok (Text)"]
        Patch --> Check --> QA
        QA -- "loop_back (iter 1)" --> Patch
        QA -- "passed=true" --> Fork
    end

    Handoff["prompt_sha256 changed on critics -> branched=true (Tape -> Live)"]
    subgraph Critics["scope: root/critics.1/* (fan_out concurrency=3, until=twoApproved)"]
        Rev0["critics/0 · session=critic (rex:bob) · LIVE · ok ($0.02)"]
        Rev1["critics/1 · session=critic (rex:bob) · LIVE · ok ($0.02)"]
    end

    BE --> Patch
    FE --> Patch
    Fork --> Handoff
    Handoff --> Rev0
    Handoff --> Rev1
```

### 3.3 Compiled-Example Proofs & Pure-Zig `-Dcoverage` Graph Completeness (`cov.zig`)

Beyond `zig test`, workflows are proven by running **real compiled example binaries** (`zig build-exe`) against fixture tapes in `TapeDriver(.strict)` mode (exercising CLI wiring, role bindings, `Run` recording, `ShapeGraph` output, and alternate branches via cloned/edited tape fixtures):

- **Pure-Zig machine-code coverage (`cov.zig`, ~60–80 LOC, gated behind `-Dcoverage`, zero `kcov`/`llvm-cov`/`link_libc`):** Compile examples with **`-ffuzz -fllvm`** (explicit `-fllvm` so Linux Debug uses LLVM rather than the self-hosted backend). Export Zig `0.17.1`'s four SanitizerCoverage stubs (`export threadlocal var __sancov_lowest_stack: usize = 0` and no-op `__sanitizer_cov_trace_pc_indir`, `__sanitizer_cov_8bit_counters_init`, `__sanitizer_cov_pcs_init`, matching Zig `0.17.1` `fuzzer.zig`). At process exit, read the 1:1 linker sections (ELF: `__start___sancov_cntrs..__stop___sancov_cntrs` / `__sancov_pcs1`; Mach-O: `\x01section$start$__DATA$__sancov_cntrs..` / `__sancov_pcs1`), unslide PCs via `std.debug.getSelfDebugInfo().getModuleSlide(io, addr)` (ignoring `addr == 1` placeholders), resolve `(file, line)` via `std.debug.Coverage`, and bitwise-OR counter arrays across `N` `--tape` runs into `cov.bin`.
- **Workflow-file line-coverage gate (~120 LOC combined with `shape.zig`):** Aggregate to workflow-file line coverage (ignoring `try` `OutOfMemory` error-return noise while catching every unhit `if`/`else`/`while`/`for`/`switch`/`break` body) and report:
  ```text
  workflow.zig: 100% lines covered across N scenarios -> graph.json (V nodes, E edges)
  ```
  The scenario count `N` serves as an honest cyclomatic-complexity proxy. *(Honest caveat: line/basic-block coverage proves every node and every `if`/`else` arm ran, though two independent sequential `if`s with no workflow step between them do not force all four cross-product paths — every emitted edge remains grounded in a real run with zero combinatorial solver.)*

---

## 4. Distributed Execution via Rex (`workflow/rex.zig`, API rev 41)

`agent` core keeps **zero Rex dependency** (only a ~30–50 LOC OSC 7501 `REX_BLOCK` seam). Optional `workflow/rex.zig` shells out to the `rex` CLI (`1.0.2-preview.3`, API rev 41, strict `additionalProperties: false`):

- **Explicit targeting, keepalive & preflight:** Always pass `-S HOST` explicitly (never rely on `REX_SERVER` local fallback; check exit code `4` and `host_id`). Bootstrap Linux+systemd hosts with `rex server install --yes ssh://HOST` (`loginctl enable-linger`). Running the compiled workflow binary inside a detached Rex block on an always-on host survives laptop sleep and network drops without a replay VM (a tiny local pointer file enables stateless attach/status/wait/cancel). Ensure one shared zero-window headless `orch` session (`session.create` without `initial_windows`) exists on `HOST` *before* any `rex cp` (fails under `--no-fs`), staying under `--max-sessions 64`.
- **Exact `session.new_block` contract:** Spawn detached blocks via `rex -S HOST api call session.new_block` with `{ session_id, flavor: "com.superlogical.terminal.shell", idempotency_key, label: "<run-id>:<step-path>", options: { shell: "none", command: [...], cwd: "<verified-dir>", exit: { on_completion: false } } }` — **no `placement` field**, argv is **`command`** (never `argv`), keep-open is **`exit.on_completion: false`** (never `close.on_completion`). Explicitly validate/create remote `workdir` and `<remote_run_dir>` because Rex's `cwd` silently falls back to `$HOME`.
- **Remote session lifecycle & file harvest (never parse PTY output or 64 MiB scrollback):** `sessionStart` is local/lazy; **Turn 1** runs `agent --role ... --access ... --prompt-file <p> [--output-schema <s>] --result-file <r>` recording remote `session_id`; **Turn 2+** passes `--session <id>`; **`sessionSteer`** runs `agent --session <id> --steer "<msg>"` (or forwards `<session_dir>/steer.sock` via `rex -S HOST forward new -L ./local.sock:'~/.agent/sessions/<id>/steer.sock'`); **`sessionFork`** passes `--fork <id>`; **`sessionClose`** runs `agent --close <id>` under `io.swapCancelProtection(.blocked)` with a 10s timeout (no-op if Turn 1 never ran). Harvest `<r>` (or redirected `>stdout.log 2>stderr.log` for `cmd`/`check`) via `rex cp`, decode locally with `Codec(Out).decodeWithWorkspace`, then call `block.close` (reclaiming `--max-blocks 1024`).
- **>60s reconnect, bounded-grace cancel & `gc`:** `rex events` disconnects slow consumers at **8 MiB** and expires client state after **60s** (`connection_state: "lost"`), while detached blocks survive. Reconnect with backoff, reconcile via **`session.list_blocks`** by deterministic `label` before ever retrying `session.new_block` (preventing double-spawn despite undocumented `idempotency_key` TTL), inspect `last_exit` via **`com.superlogical.terminal.process`**, harvest via `rex cp`, and `block.close`. On cancel: send `ctrl+c` under `io.swapCancelProtection(.blocked)`, wait a **5s grace window** for `terminal.child_exited`, then call `block.close` with a **10s unreachable timeout** (logging `warning_code = "orphan_block"` so Promise 3 never hangs). Provide `gc` to sweep dead-run blocks. *(Honest boundary: orchestrator host reboot stops an in-flight workflow; worker host reboot surfaces `DeliveryUncertain` and never auto-retries mutating steps.)*
- **Secrets & trust boundary:** Never pass secrets via Rex `--env`, `options.env`, or CLI argv (persisted plaintext in `0600` snapshots). Require host-local CLI logins, `~/.agent/config.json`, or `0600` key files (`shell: "none"` skips `~/.zshrc`/`~/.bashrc` for Pi). Transport-only OS-user trust — never `--allow-anonymous`; strictly single-user / trusted dev-fleet.

---

## 5. Acceptance Criteria ("How We Know It's Done"), LOC Budget & Track Split

### 5.1 Acceptance Matrix

| Capability | Observable Proof ("Done When") |
| --- | --- |
| **`Run`, `Scope`, lexical context & spillover** | `zig test` proves single-write rejection, nearest-wins shadowing, `.context_keys` filtering, automatic 32 KiB / 96 KiB content-addressed spillover with `Complete value: <path>`, descendant-only session reachability, `scope.deinit()` order (`children → sessions (10s cancel-protected, lazy skip-close) → services LIFO`), and zero leaked bytes under `testing.allocator`. |
| **Sessions, `Text`/`Codec(T)`, self-repair & `check`** | `ScriptDriver` tests prove prose (`Text`) and typed `Codec(T)` (`decodeWithWorkspace` on unbounded slices), warm multi-turn session reuse & `fork` adoption, automatic 3-attempt `codec.Diagnostic` self-repair, immediate `DeliveryUncertain` halt, raw-byte discard on `.ok` vs `raw_output.txt` on `.invalid_output`, and `cmd` nonzero-exit survival + `check` context injection. |
| **`Group`, `fanOut` & Promise 3** | `ScriptDriver` tests with `.holdUntilCancelled(&entered_gate)` prove `Group` fail-fast cancel + join and `fanOut` `.concurrency` + `.until` quorum cancelling held workers, freeing late worker arenas, and joining every worker with 0 leaks under `testing.allocator`. |
| **Layered primitives (`PromiseLoop`, `Service`, `supervise`)** | Standalone tests (importing only core public APIs) prove `PromiseLoop` feeds only `task_scope.localText()` back to planner without polluting outer scope; `Service` publishes `$ENV_FILE`, cancels scope on unexpected exit `0`, and tears down PGIDs LIFO; `supervise` steers an active turn via caller callback and joins on turn exit. |
| **`TapeDriver`, `ShapeGraph` & `-Dcoverage` proof** | Real compiled example binary (`-Dcoverage` `-ffuzz -fllvm`) runs `N` `TapeDriver(.strict)` fixture scenarios on Linux & macOS, verifies `cov.bin` OR-merge + workflow-file 100% line coverage + merged `graph.json` (`z-kit` `require_nullable_fields = false`), and passes `.overlay_script` + KISS `.branch_live` (`$RUN_DIR`-normalized spill hashes, concurrent sibling checks, mid-session `TapeSessionUnavailable`, zero `git` calls). |
| **Rex rev 41 remote execution** | Live multi-host `fanOut` over `rex -S HOST` executes remote turns (`--prompt-file`/`--output-schema`/`--result-file`, `rex cp` harvest, `exit.on_completion: false`, `block.close`), survives a >60s disconnect via `session.list_blocks` label reconciliation without double-spawn, cancels a losing branch within 5s grace + 10s unreachable bound, logs `orphan_block` on unreachable close, and sweeps dead runs via `gc`. |

### 5.2 Module & LOC Budget

| Tier & Subsystem | Files (`zig/src/workflow/`) | Est. Non-Test Zig LOC |
| --- | --- | ---: |
| **Core — Scope, context, spillover & roles** | `scope.zig`, `spill.zig`, `roles.zig` | ~620–780 |
| **Core — Concurrency & commands** | `group.zig`, `fan_out.zig`, `cmd.zig` (`cmd` + `check`) | ~520–670 |
| **Core — Comptime 6-op `Driver` stack** | `driver.zig`, `record.zig`, `tape.zig`, test-only `script.zig` | ~560–720 |
| **Core — Shape projector & `-Dcoverage` gate** | `shape.zig` (`graph.json`, Mermaid, ASCII), `cov.zig` | ~280–380 |
| **Core — Optional Rex adapter & CLI glue** | `rex.zig`, workflow CLI glue | ~610–810 |
| **Core Subtotal** | **Pure Zig `0.17.1`, zero `link_libc`, zero AST/UI/daemon bloat** | **~2,590–3,360** |
| **Layered — `PromiseLoop`, `Service`, `supervise`** | `promise_loop.zig`, `service.zig`, `supervise.zig` | ~370–530 |
| **Total (Core + Layered)** | **~3.7–4.9% of Gimbal's 79,600 hand-prod LOC** | **~2,960–3,890** |

**Zero-throwaway Parallel Track A + Track B split:**
- **Track A (Core Harness):** Pure-Zig `config.zig`, `store.zig` (`owner.lock` `O_CLOEXEC`, `session.json`, `events.jsonl`, `steer.sock`, `queue/`), unified `--session`/`--steer` + `--fork`/`--close` + `--prompt-file`/`--output-schema`/`--result-file` CLI, pure-Zig `transport/` (`proc.zig`, `http_sse.zig`, `ws_unix.zig`), `session.zig`, five routes, and embedded Pi.
- **Track B (Parallel right now — zero throwaway Rust-CLI bridge):** Build and unit-test `workflow/{scope,spill,roles,group,fan_out,cmd,driver,record,script,tape,shape,cov}.zig` + layered `promise_loop`/`service`/`supervise` directly on `Codec(T)` + `std.Io` immediately (unblocking `$0` rehearsals, `-Dcoverage` completeness proofs, and `z-kit` `graph.json` fixtures right away), then wire `LiveDriver`, `workflow/rex.zig`, and the compiled sprint planner straight onto Track A's native Zig `session.zig` and CLI once Track A's first route (`codex-cli`) lands.
