# Zig `Workflow` API & Rex Phase 1 Design Notes

Status: **working design notes** *(not immutable rules)* · Companion to [CHAPTER-0002](../../docs/chapters/CHAPTER-0002-headless-zig-harness.md), [architecture-and-libraries.md](architecture-and-libraries.md), and [rex-api-rev41-notes.md](rex-api-rev41-notes.md)

---

## 1. Author Experience & Component Seam

Workflows are ordinary Zig functions: bind roles, set context in lexical scopes, and call `prompt` or `generate` on a session. The same compiled workflow runs live on Codex CLI and offline on tape.

`Workflow` (`zig/src/workflow/`) sits cleanly above `AgentHarness` (`zig/src/agent_harness.zig`) and inline `EventSink` (`zig/src/events.zig`):

- **`AgentHarness` owns upstream AI execution:** Store-free closed tagged union (`codex_exec` today; `codex_app`, `claude`, `agy`, `pi` next) dispatched via `switch`, exposing **one** raw `runTurn(req + optional schema, sink)` seam, `capabilities`, `continuation`, idempotent `close`, and `deinit`, with inline `EventSink` delivery and `std.Io` cancellation. `AgentHarness` **never retries** and **never imports `config.zig`, `store.zig`, or `catalog.zig`**.
- **`Workflow` owns orchestration and `Codec(T)` decoding:** Works identically over live execution (`LiveDriver`), deterministic offline rehearsal (`TapeDriver`), and raw-byte capture (`RecordDriver`). `Workflow.generate` calls raw `runTurn` with the schema from `Codec(T)`, records billed token usage first, then decodes `T` once and runs bounded wire repair on eligible wire rejections.
- **Clean boundary:** `zig/src/workflow/` delegates upstream execution through `Driver` / `AgentHarness` and does not import `config.zig`, `store.zig`, or `providers/`.

---

## 2. Gimbal Heritage: Port vs. Re-Engineer vs. Drop

The `Workflow` authoring model preserves the ~6% core of `tylergannon/gimbal` that makes workflows readable, watchable, and easy to improve (~1,500–2,100 non-test Zig LOC total), re-engineers the transport/concurrency/type machinery for pure Zig `0.17.1` + Rex, and drops UI, plugin, and Go-era bloat:

| Disposition | Subsystems & Semantics |
| --- | --- |
| **Port Directly** *(preserve mental model)* | Ordinary host-language control flow; lexical `Scope` tree with per-name ordinal paths (`lap.3/bakeoff.1`) and nearest-wins child shadowing; single-write `set`/`setJson` with **all visible context delivered by default** (opt-in `.only`/`.except`/`.none` narrowing); verbs on `*Session` (`generate`, `prompt`) with lazy native creation and per-session `workdir` override; role-to-binding decoupling; bounded 3-attempt repair strictly on wire `.invalid_output`; cancel-protected owner-only scope teardown with root-aggregated `CloseError`; `cmd` (nonzero exit is normal evidence, not an error) & `check`; readable live `run.jsonl` (mandatory write-ahead `turn_started`, explicit run/scope verdicts) + 5-field usage rollup. |
| **Re-Engineer for Zig `0.17.1` + Rex** | Replace Go `backend.Connection` interfaces, SSH tunnels, `taskdaemon`, and file-tailing spools with **Rex** detached blocks + `rex cp` inside `LiveDriver`; replace `polytype`/reflection/JSON Schema validators with [`tylergannon/json.zig`](https://github.com/tylergannon/json.zig) `Codec(T)`; replace Go goroutines/`Group` with Zig `0.17.1`'s built-in **`std.Io.Select`** (`defer sel.cancelDiscard()`) for `fanOut` + `.until` early completion; replace Go's SSA linter (`gimballint`) with Zig `comptime` prompts/keys/names and always-on `@panic` on contract violations; replace `tiktoken` + binary search with checked byte budgets + sandbox-safe spillover; send a **concise diagnostic follow-up** on multi-turn wire repair instead of re-sending the entire base prompt. |
| **Drop Completely** *(do not port or inherit leaks)* | Web UI (`web/`, SvelteKit, `skgo`, observation reducer, hosted chat) and native macOS Swift app; `.so` plugin registry, River/Postgres/S3/age/OAuth; static Go AST graph extractor, `gimballint`, `polytype` codegen; `Interactive()`, `WithSupervisor`, live control sockets; and Gimbal's own harness seam leaks (Claude `__gimbal_completion_value` wrapper, Claude error-string sniffing in workflow code, unchecked adapter type assertions, synthetic OpenCode event fabrication, no-op `Close` shims). Defer `Service` and `PromiseLoop` out of V1 core until concrete workflows justify them. |

---

## 3. Core `Workflow` Design

### 3.1 Runs, Pointer-Stable Scopes & Owner-Only Teardown

- **Two kinds of concurrency: blessed (`fanOut`) and unsupported.** Do not build condition variables, drain loops, or defensive state machines to accommodate unsupported cross-task concurrency on sequential scopes.
- **Programmer misuse vs. operational errors.** Real runtime failures (`TurnFailed`, `TurnUncertain`, `InvalidOutput`, `PromptTooLarge`, `SessionUncertain`, `Canceled`, `OutOfMemory`, journal write I/O) are Zig errors. Caller contract violations (`enter`/`set`/`prompt` bad constants, closed scope/session misuse, duplicate context key, out-of-scope session, concurrent use of one session) are compile-time constraints or always-on `@panic` (never recoverable error variants).
- **Run separation & role bindings:** `Run` separates its evidence directory (`run.jsonl`, step artifacts) from the default workspace directory (`workdir`), binds logical workflow roles to concrete driver configurations (`provider`, `model`, `effort`, required `access`, optional `host`) at startup (with provider-specific binary/home settings inside `LiveDriver`), and validates role uniqueness/non-empty once at `Run.init`. Individual sessions may override `workdir` (`scope.session(role, .{ .workdir = ... })`).
- **Deterministic scope & session identity:** Child scopes derive deterministic ordinal paths (`root/critics.1/review.2`) and sessions derive deterministic hierarchical paths (`<scope>/<role>.<n>`), passed across the `Driver` seam via `TurnRef` (`run_id`, scope path, session path, turn/attempt).
- **Owner-only teardown (`enter` / `close`):** Pair every child scope with `defer scope.close()` in its owning block. `close()` blocks cancellation, closes owned children and started sessions in reverse order under one shared monotonic deadline, and aggregates `CloseError`s without masking the primary outcome. Calling `close()` concurrently with an active turn is a caller bug caught by an always-on contract check, not a wait-loop contract.
- **Safe result lifetimes & verdicts:** Turn results allocate into the `Run` arena by default (with an opt-in `.result_alloc` override for bounded scratch loops) so returning values out of child scope blocks never dangles. `run.finish(outcome)` / `scope.fail(err)` persist explicit verdicts into `run.jsonl`.

### 3.2 Lexical Context & Checked Prompt Budgets

- **Static prompts, dynamic context:** `session.prompt` and `session.generate` take `comptime prompt: []const u8` (thin comptime wrapper over a private runtime helper). All variable inputs — briefs, diffs, file contents, branch inputs — go through `scope.set` / `scope.setJson` (`comptime key: []const u8`, inferred `@TypeOf(val)`).
- **Single-write & shadowing:** `set` each key at most once per scope (duplicate write panics); revise by shadowing in a child scope. No `ScopeBusy` ancestor freeze for ordinary sequential nesting.
- **All-visible default, opt-in narrowing:** Turns render all visible lexical keys in one $O(K)$ bottom-up pass (outermost-first, nearest-wins on shadow) as `## <key>` sections appended to the call-site prompt, with optional `.only` / `.except` / `.none` filters and `scope.get(key)`.
- **Checked-arithmetic pre-allocation sizing:** Measure rendered prompt bytes with checked arithmetic and enforce `max_prompt_bytes` before allocating (`error.PromptTooLarge`). Sandbox-safe spillover lands alongside `fanOut` + `cmd`/`check` (never pass `--add-dir <evidence_dir>/artifacts` to Codex `workspace-write`, as `--add-dir` is a write grant).

### 3.3 Sessions, Single Raw Driver Seam & Wire Repair

- **Verbs on `*Session` with explicit active `scope`:** `session.generate(T, scope, prompt, opts)` and `session.prompt(scope, prompt, opts)` pass the active `*Scope` explicitly so warm outer sessions render the active child's context and attribute events to the active child scope.
- **Single raw `runTurn` seam:** `AgentHarness` and every `Driver` expose a single raw `runTurn(req + optional schema, sink)` plus required `isSessionUncertain` / `canContinue` queries. `Workflow.generate` records raw token usage **before** calling `Codec(T).decodeWithWorkspace` so local `codec.ResourceError`s never drop billed usage.
- **Clean failure separation:**
  1. **Local `codec.ResourceError`:** Propagate directly without reading `codec.Diagnostic` (undefined on resource error) and without triggering wire repair.
  2. **Wire rejection (`.invalid_output`):** Only on an accepted, uninterrupted, continuable turn; send a concise diagnostic follow-up (up to 3 attempts total), logging attempt usage and sanitized rejection output.
  3. **Domain decisions & uncertainty:** Ordinary Zig `if`/`for` code owns domain checks (never triggering wire repair). Uncertain sessions latch permanently and never auto-retry.

### 3.4 `fanOut` & Command Evidence (`cmd`/`check`)

- **Bounded `fanOut` on `std.Io.Select`:** Use Zig `0.17.1`'s `std.Io.Select` directly (it already owns its `Group` + `Queue`) with required `max_concurrent`, `defer sel.cancelDiscard()` (preventing full-queue cancellation deadlocks), optional pure `.until` early completion, and branch-arena adoption after join.
- **Deterministic command evidence (`cmd` / `check`):** Routed through `Driver` (backed by `transport/proc.zig` in `LiveDriver`, replayable in `TapeDriver`). Nonzero exit code is normal evidence (`CommandResult`), not an error; only spawn, I/O, or cancellation failure returns an error.

### 3.5 Readable `run.jsonl` & Deterministic Rehearsal (`TapeDriver` / `RecordDriver`)

- **Fail-loud write-ahead journal:** `Run.init` exclusively creates `<evidence_dir>/run.jsonl` (existing file fails with `PathAlreadyExists`). Failed pre-effect writes (`turn_started`) return the I/O error and **block provider dispatch**; only `defer` teardown paths record best-effort errors. If a partial-write rollback fails, latch the journal faulted rather than risking corrupted JSONL.
- **Watchable evidence:** Every row carries millisecond UTC timestamp `ts`, `seq`, and readable payloads: `value_set` (value/summary), `session_created` (provider/model/effort/access/workdir), `turn_started` (prompt + rendered context key provenance + output type), `turn_attempt_rejected` (diagnostic + usage + bounded output), `turn_ended` (outcome, reason, interruption, duration_ms, native_id, usage, accepted result), `session_closed` (warning if any), `scope_ended` / `run_ended` (explicit verdicts + aggregate usage).
- **Faithful rehearsal:** `TapeDriver` matches deterministically by `TurnRef`/role without fake thread IDs or production fault knobs. `RecordDriver` records only actually dispatched turns and captures raw provider bytes + full metadata so wire-repair runs replay faithfully.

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

## 5. Sequenced Workstreams

1. **Seam cleanup (`os`, `EventSink`, single raw `runTurn`):** Unify Linux/macOS POSIX code and fix the macOS concurrent-spawn `pipe`/`fork` race; replace mandatory `EventStream` queuing with inline `EventSink` and collapse `AgentHarness` to a single raw `runTurn`.
2. **Clean `Workflow` core + real consumer:** Implement the clean `Workflow` API (`enter`/`close`, `Run`-arena results, readable `run.jsonl` + verdicts, mandatory write-ahead `turn_started`, `comptime` prompts/keys/names, panic-on-misuse, replayable `RecordDriver`/`TapeDriver`) directly against a real workflow consumer.
3. **`fanOut`, `cmd`/`check` & spillover:** Add bounded `fanOut` (`std.Io.Select` + `defer sel.cancelDiscard()` + `.until`), `Driver`-routed `cmd`/`check`, and sandbox-safe context spillover.
4. **Multi-provider harnesses, unified `--session` CLI & Rex Phase 1:** Add `.codex_app`, `.claude`, `.agy`, and native embedded `.pi` to `AgentHarness`; simplify `SessionStore` to be provider-agnostic with unified `--session`/`--steer` + `--prompt-file`/`--result-file`; wire Rex Phase 1 remote execution into `LiveDriver`.

### Verified `codex-cli 0.177.3` Probe Findings

Empirical live probes on Bob against `codex-cli 0.177.3` verified the exact wire and CLI behavior `codex_cli.zig` relies on:

- **Identical `SIGINT` / `SIGTERM` interruption & resume:** Both signals exit cleanly in ~2.0 s (`returncode=1`, no trailing stdout JSONL), flush the rollout with `turn_aborted` (`"reason":"interrupted"`), and resume cleanly via `codex exec --sandbox <mode> resume <thread_id> --json` with cached tokens preserved.
- **Full 5-field `usage`:** `turn.completed` emits all five fields (`input_tokens`, `cached_input_tokens`, `cache_write_input_tokens`, `output_tokens` inclusive of `reasoning_output_tokens`, and `reasoning_output_tokens`).
- **Removed `--full-auto` & `resume` flag placement:** `--full-auto` is removed (`rc=2`), `--sandbox <mode>` must precede `resume`, and `-c 'approval_policy="never"'` silences non-interactive approval warnings on stderr.
- **Verified read-only isolation & schema flags:** `--sandbox read-only`, `--skip-git-repo-check`, `--ephemeral`, `--ignore-user-config`, `--ignore-rules`, `--disable hooks`, `--output-schema <FILE>`, `-o <FILE>`, `-C <DIR>`, `-c 'approval_policy="never"'`, `-c 'web_search="disabled"'`, and `-c 'mcp_servers={}'` all work together cleanly (`rc=0`); passing `-` with the prompt on stdin avoids non-TTY `Reading additional input from stdin...` stderr noise.

### Deferred Scope Guardrails

Deliberately excluded from V1 core so `Workflow` stays small, proven, and free of speculative machinery: compiler-instrumentation coverage gates (`cov.zig`/sancov); generalized `ShapeGraph` projection and Mermaid/ASCII viewers; custom web/desktop UIs (`z-kit` owns UI externally); automatic crash-recovery replay VMs (`.branch_live`/`.overlay_script`); `PromiseLoop`, `Service`, and `supervise` frameworks; AST extractors or purity linters; and Rex operational control planes (pointer-file `attach`/`status`/`wait`/`cancel`, automated `gc`, socket forwarding).
