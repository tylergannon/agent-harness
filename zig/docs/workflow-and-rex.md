# Zig 0.17.1 Workflows, Composable Drivers, Rehearsals & Rex Distribution

Status: **active** · Pinned compiler: [Zig 0.17.1](../.zigversion) · Companion to [CHAPTER-0002](../../docs/chapters/CHAPTER-0002-headless-zig-harness.md) and [architecture-and-libraries.md](architecture-and-libraries.md)

This document specifies the `zig/src/workflow/` layer: a flat `Steps` catalog, a comptime duck-typed two-method `Driver` (`turn`, `cmd`), `$0` deterministic scenario rehearsals (`ScriptDriver`), KISS tape replay & chaining (`TapeDriver`), unified `ShapeGraph` readouts (`graph.json`), and Rex-backed multi-host execution (`workflow/rex.zig`).

---

## 1. Design Principles

1. **Ordinary Zig control flow — zero control-flow duplication.** Do not duplicate `if`/`while`/`for` in a nested static skeleton, and do not scrape Zig source with `std.zig.Ast` (which lacks a public `Sema` type checker and invites brittle linter rules). Declare a flat comptime `Steps` / `Cmd` catalog and write 100% of workflow logic in plain Zig `run()`.
2. **Solve the blindness gap directly.** Before running live, humans and coding agents need to test branching, loops and cancellation in milliseconds for `$0` and inspect the **literal rendered `prompt.md`** each step will receive. After a production failure, they need one unified run directory showing the exact `prompt.md`, `response.json` (or `raw_output.txt`) and outcome at the failing step.
3. **One unified run format feeds back into `TapeDriver`.** Live runs, `$0` rehearsals and chained `Tape -> Script` / `Tape -> Live` runs all emit the identical `runs/<run-id>/` layout. One ~220–300 LOC projector turns any single run or merged set of rehearsals into `graph.json` (consumed by external `z-kit` viewers, Mermaid or terminal tools).
4. **Zero Rex dependency inside `agent` core.** `agent` core keeps zero Rex dependency (only a ~30–50 LOC OSC 7501 `REX_BLOCK` citizen seam). Multi-host transport and keepalive live cleanly inside `workflow/rex.zig`, shelling out to the `rex` CLI with no custom remote worker daemon or RPC protocol.

---

## 2. Flat `Steps` & `Cmd` Catalog

A workflow declares its agent turns and named commands in one flat comptime struct. Zig's compiler resolves all `@import`s, `@embedFile` prompt files and `Codec(T)` schemas eagerly at compile time.

```zig
pub const HostTarget = struct {
    kind: enum { local, rex, dynamic } = .local,
    name: ?[]const u8 = null,
    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const Access = enum { full, workspace, read_only };

pub const Steps = struct {
    pub const draft = orch.Step(.{
        .name = "draft",
        .role = "codex",
        .host = .{ .kind = .local },
        .access = .workspace,
        .prompt = @embedFile("prompts/draft.md"),
        .in = DraftIn,
        .out = Draft,
    });

    pub const review = orch.Step(.{
        .name = "review",
        .role = "claude",
        .host = .{ .kind = .rex, .name = "bob" },
        .access = .read_only,
        .prompt = @embedFile("prompts/review.md"),
        .in = ReviewIn,
        .out = Review,
        .interpolate = true, // opt-in comptime-checked {{field}} substitution
    });

    pub const patch = orch.Step(.{
        .name = "patch",
        .role = "claude",
        .host = .{ .kind = .local },
        .access = .workspace,
        .prompt = @embedFile("prompts/patch.md"),
        .in = PatchIn,
        .out = Patch,
    });

    pub const publish = orch.Step(.{
        .name = "publish",
        .role = "claude",
        .host = .{ .kind = .local },
        .access = .workspace,
        .prompt = @embedFile("prompts/publish.md"),
        .in = PublishIn,
        .out = Summary,
    });

    // Named commands live in the same catalog so ScriptDriver / TapeDriver match them cleanly
    pub const unit_tests = orch.Cmd(.{
        .name = "unit_tests",
        .host = .{ .kind = .local },
        .argv = &.{ "zig", "build", "test" },
    });
};
```

### Prompt Rendering, Artifact Spillover & Catalog Preflight
- **Default rendering (`.interpolate = false`):** Renders `In` deterministically under `# Inputs` (sorted fields, raw strings for `[]const u8`, compact JSON via `Codec(F).encode` for structs/slices, matching [workflow.rs](../../crates/agent-harness/src/workflow.rs)'s section layout) ahead of `# Task\n\n` + the literal `@embedFile` Markdown.
- **Opt-in comptime-checked `{{field}}` interpolation (`.interpolate = true`, ~60 LOC):** Scans the `@embedFile` prompt at `comptime` for `{{ident}}` tokens and checks `@hasField(In, ident)`, raising `@compileError` on typos or stale fields. No loops, conditionals or filters — strictly flat field substitution.
- **Byte-budget artifact spillover (`spill.zig`):** Any single binding > **32 KiB** (or aggregate prompt > **96 KiB**) spills atomically into `<run_dir>/artifacts/<sha256[0..16]>-<key>.<ext>` (content-addressed dedup) and renders inline as a concise stub (`[Artifact spilled: <path> | 184 KiB | sha256:... | preview]`). For remote Rex hosts, `spill.zig` pushes only unpushed artifact hashes via `rex cp` and rewrites the stub to the remote path.
- **Catalog preflight & step coverage (`preflight.zig`):** `orch.Catalog(Steps)` iterates `@typeInfo(Steps).@"struct".decls` at `comptime` to validate roles/access, check remote hosts via `rex hosts check --json`, emit `Codec(Out)` schemas via runtime `*std.Io.Writer` (`schema.zig`), and flag untested steps after rehearsals.

---

## 3. Comptime Duck-Typed `Driver` & Typed `TurnOutcome(Out)`

`Driver` uses **comptime duck typing** (`Scope(comptime Driver: type)`) with **zero `VTable` and zero `*anyopaque`**. Every concrete driver implements strictly two methods:

```zig
// Any Driver type provides two methods (comptime duck-typed, zero type erasure):
//   pub fn turn(self: *Self, comptime Step: type, io: std.Io, result_alloc: Allocator, req: TurnRequest(Step)) TurnOutcome(Step.Out)
//   pub fn cmd(self: *Self, io: std.Io, result_alloc: Allocator, req: CmdRequest) CmdOutcome

pub fn TurnOk(comptime Out: type) type {
    return struct {
        value: Out,                       // typed Step.Out decoded into caller's result_alloc
        source: StepSource,               // .live | .script | .tape
        session_id: ?[]const u8 = null,
        usage: UsageSummary = .{},
        duration_ms: u32 = 0,
    };
}

pub const InvalidOutputError = struct {
    raw_output: []const u8,               // raw provider text retained ONLY here (discarded on .ok)
    diagnostic: codec.Diagnostic,         // exact Codec(T) byte offset, path, reason
    session_id: ?[]const u8 = null,
    usage: UsageSummary = .{},
    duration_ms: u32 = 0,
};

pub fn TurnOutcome(comptime Out: type) type {
    return union(enum) {
        ok: TurnOk(Out),
        invalid_schema: struct { message: []const u8 },
        invalid_output: InvalidOutputError,
        failed: struct { message: []const u8, session_id: ?[]const u8 = null, usage: UsageSummary = .{} },
        uncertain: struct { message: []const u8, accepted: bool, session_id: ?[]const u8 = null },
        cancelled: struct { session_id: ?[]const u8 = null },
    };
}
```

### Lifetimes, `Codec(T)` Decoding & the Three Promises ([zig/README.md](../README.md#three-promises))
1. **Allocate by lifetime:** `Scope(Driver).turn` encodes `In`, renders `prompt.md`, hashes `input_sha256` / `$RUN_DIR`-normalized `prompt_sha256` / `out_schema_sha256`, and calls `self.driver.turn(Step, io, result_alloc, req)`. Inside `LiveDriver` and `TapeDriver`, JSON bytes decode into caller-owned `result_alloc` via **`Codec(Step.Out).decodeWithWorkspace(result_alloc, &ws, raw_json, &diag)`** using a scratch-backed `ExpandableWorkspace` whenever `!C.Workspace.is_fixed` (required for any struct containing unbounded non-text slices `[]const E`, per [root.zig](../src/root.zig) / [meta.zig](../src/meta.zig)). **On `.ok`, raw provider bytes are discarded immediately** with the per-turn scratch arena; only `.invalid_output` retains `raw_output` + `codec.Diagnostic`.
2. **Communicate by value:** `TurnOutcome(Out)` and `CmdOutcome` return by value; `fan_out` moves owned per-result arenas through a bounded `std.Io.Queue`.
3. **Join before returning:** Both `turn` and `cmd` accept `io: std.Io`, honor `std.Io.Cancelable`, and wrap teardown (`Session.close` with bounded timeout, local `kill(-pgid, SIGTERM->SIGKILL)`, or Rex bounded-grace cancel) in `io.swapCancelProtection(.blocked)`. `fan_out` runs workers inside `std.Io.Group` (`defer group.cancel(io)`), draining and freeing late arenas before returning.

### The Four Composable Drivers

1. **`LiveDriver` (`driver.zig`):**
   - Local `turn`: calls Track A's native Zig `Session` (`Session.runTurn(io)` + cancel-protected bounded `Session.close`).
   - Remote `turn` / `cmd`: dispatches over Rex rev 41 detached blocks (`workflow/rex.zig`, §5 below).
   - Local `cmd`: `std.process.spawn` with `pgid = 0`, Linux `PR_SET_PDEATHSIG(SIGTERM)`, bounded timeout, `spill.zig` output spillover.
2. **`RecordDriver(comptime Inner: type)` (`record.zig`):**
   - Composes at `comptime` over any inner driver (`RecordDriver(LiveDriver)`, `RecordDriver(ScriptDriver)`, `RecordDriver(TapeDriver(LiveDriver))`).
   - Writes write-ahead `step.intent` to `run.jsonl` (under `std.Io.Mutex`, flushed before dispatch), writes `input.json` and literal `prompt.md` to `steps/<seq4>-<sanitized_step_path>/`, delegates to `self.inner`, then writes canonical `response.json` on `.ok` via **`Codec(Step.Out).encodeWithOptions(writer, ok.value, .{ .validate_utf8 = false })`** when `ok.source == .live` (already validated by `Codec(Step.Out).decodeWithWorkspace`; default `validate_utf8 = true` for `ScriptDriver`/untrusted sources), or `raw_output.txt` on `.invalid_output`, or `stdout.log`/`stderr.log` for `cmd`, appends `step.settled`, and emits throttled OSC 7501 `program_status`.
3. **`ScriptDriver` (`script.zig` — test/rehearsal-only, zero release bloat):**
   - Order-independent 3-tier matcher (protected by `std.Io.Mutex`, **always releasing `self.mutex` before waiting on any gate or cancel wait**):
     1. Exact `step_path` (e.g., `"root/critics/0/review#1"`, `"root/fix/iter-2/patch#1"`).
     2. Predicate / key match on `step_name` (`.fan_out_index`, `.iter`, `.contains` — evaluated strictly against immutable request data).
     3. Unconditional `step_name` default (fails loudly with `error.AmbiguousConcurrentScript` if multiple distinct sequential entries are hit concurrently inside a `fan_out`).
   - Supports `.ok(val)`, `.invalidOutput(raw, diag)`, `.uncertain(id, accepted, reason)`, `.failed(msg)`, `Script.cmd(...)`, and **`.holdUntilCancelled(&entered_gate)`** (sets `entered_gate` on entry after releasing `self.mutex`, then blocks on a cancelable wait until `group.cancel(io)` — proving `.until(...)` quorum cancellation and Promise 3 with `concurrency >= 3` in ~5ms).
4. **`TapeDriver(comptime Fallback: type)` (`tape.zig`):**
   - Loads any prior `runs/<source-run-id>/` directory into a map indexed by **`step_path`** (order-independent across concurrent `fan_out`) under three explicit modes:
     - **`.strict` (`TapeDriver(StrictNoFallback)`):** Must match `(step_path, step_name, input_sha256, prompt_sha256, out_schema_sha256)` else `error.TapeDiverged`.
     - **`.overlay_script` (`TapeDriver(ScriptDriver)`):** Applies script overrides first; replays non-overridden steps from tape so a real production run becomes a 5ms `$0` regression test with 1 fudged step.
     - **`.branch_live` (`TapeDriver(LiveDriver)` — KISS handoff):** Replays from tape while hashes match and `step_path != from_step`. Guards `branched` with `std.Io.Mutex`; inside a concurrent `fan_out`, siblings evaluate hashes independently (so unchanged siblings deterministically replay from tape regardless of thread scheduling) and latch global `branched = true` once the `fan_out` joins if any sibling diverged. On switching to live, prints one stderr note (`tape: replayed N steps, continuing live at <step_path>`) and continues — **zero `git` shell-outs or working-tree policing**.
   - **Key tape invariants:**
     - `prompt_sha256` normalizes `<run_dir>` → `$RUN_DIR` so spilled artifact paths match across `runs/OLD/` → `runs/NEW/`.
     - `kind == .cmd` hashes `argv + rel_workdir` into `input_sha256`.
     - Always decodes `steps/<dir>/response.json` through the current `Codec(Step.Out).decodeWithWorkspace` (`error.TapeSchemaMismatch` on breaking schema changes).
     - Preserves `outcome == .uncertain` (`DeliveryUncertain`) — never silently converts an unresolved delivery into a live retry unless explicitly overridden with `--from-step`.

### Driver Chaining & Unified Log Flow

```mermaid
flowchart LR
    RunFn["Plain Zig run(scope, alloc) + Flat Steps Catalog"] --> Rec["RecordDriver (Unified Run Writer)"]

    subgraph Chain["Comptime Duck-Typed 2-Method Driver Stack (turn, cmd)"]
        Rec --> Tape["TapeDriver (reads prior run.jsonl + steps/)"]
        Tape -- "cache hit (source=tape)" --> Rec
        Tape -- "miss / prompt edit / --from-step" --> Next["Fallback: LiveDriver (Zig Session + Rex) or ScriptDriver ($0 test)"]
    end

    Rec --> Dir["Unified runs/<run-id>/ (run.json, run.jsonl, steps/*/prompt.md + response.json)"]
    Dir -- "Feed back into future run" --> Tape
    Dir --> Proj["Shape Projector (shape.zig)"]
    Proj --> Graph["graph.json (Single Run, Chained Run, or Merged Rehearsals)"]
    Graph --> Viewers["External z-kit Canvas · Mermaid · ASCII · Evaluator Agents"]
```

---

## 4. Unified Run Directory & `Codec(T)` / `z-kit` Schemas

Every live run, rehearsal and chained run produces the exact same private (`0700`/`0600`) layout:

```text
runs/<run-id>/
  run.json                                # RunManifest
  run.jsonl                               # Write-ahead intent, settled and warning NDJSON events
  graph.json                              # Projected ShapeGraph (single run or merged scenarios)
  artifacts/                              # Content-addressed spilled inputs & large logs (<sha16>-<key>.<ext>)
  steps/
    0001-root__draft__1/
      input.json                          # Canonical Codec(In) JSON
      prompt.md                           # Literal rendered prompt bytes sent to the agent
      response.json                       # Canonical Codec(Out) JSON (if outcome == ok)
      raw_output.txt                      # Unchanged raw output (if outcome == invalid_output)
      meta.json                           # Full StepEvent snapshot
    0005-root__fix__iter-1__unit_tests__1/
      stdout.log
      stderr.log
      meta.json
```

All schemas below use plain structs + exhaustive enums (honoring [meta.zig](../src/meta.zig) struct-only union payload rules) and `pub const json_schema = .{ .require_nullable_fields = false };` so [encode.zig](../src/encode.zig) omits null optional keys, matching `z-kit`'s `key?: T` wire contract. Timestamps use RFC 3339 `[]const u8`; integer counts/durations use `u32`/`i32` (always within JS safe integer bounds).

```zig
pub const StepSource = enum { live, script, tape };
pub const StepKind = enum { turn, cmd };
pub const StepOutcome = enum { ok, invalid_output, failed, uncertain, cancelled };

pub const UsageSummary = struct {
    input_tokens: u32 = 0,
    output_tokens: u32 = 0,
    reasoning_tokens: u32 = 0,
    cache_read_tokens: u32 = 0,
    cost_usd: f64 = 0,
    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const RunManifest = struct {
    format_version: u16 = 1,
    run_id: []const u8,
    parent_run_id: ?[]const u8 = null,
    workflow: []const u8,
    scenario: ?[]const u8 = null,
    driver_chain: []const u8,
    started_at: []const u8,
    finished_at: ?[]const u8 = null,
    status: enum { running, ok, failed, uncertain, cancelled } = .running,
    total_steps: u32 = 0,
    total_cost_usd: f64 = 0,
    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const StepEvent = struct {
    event: enum { intent, settled, warning },
    ts: []const u8,
    run_id: []const u8,
    parent_run_id: ?[]const u8 = null,
    step_path: ?[]const u8 = null,        // populated on intent/settled; omitted on run-level warnings
    scope_path: ?[]const u8 = null,
    step_name: ?[]const u8 = null,
    kind: ?StepKind = null,
    source: ?StepSource = null,
    host: ?HostTarget = null,
    role: ?[]const u8 = null,
    access: ?Access = null,
    input_sha256: ?[]const u8 = null,     // turn: Codec(In) JSON; cmd: argv + rel_workdir
    prompt_sha256: ?[]const u8 = null,    // prompt.md with <run_dir> normalized to $RUN_DIR
    out_schema_sha256: ?[]const u8 = null,
    rex_label: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    outcome: ?StepOutcome = null,
    exit_code: ?i32 = null,
    warning_code: ?[]const u8 = null,     // e.g. "orphan_block"
    error_message: ?[]const u8 = null,
    artifact_dir: ?[]const u8 = null,     // TapeDriver always resolves files via this field
    duration_ms: ?u32 = null,
    usage: ?UsageSummary = null,
    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const StepInstance = struct {
    run_id: []const u8,
    scenario: ?[]const u8 = null,
    step_path: []const u8,
    source: StepSource,
    outcome: StepOutcome,
    prompt_path: ?[]const u8 = null,
    response_path: ?[]const u8 = null,
    duration_ms: ?u32 = null,
    cost_usd: ?f64 = null,
    error_message: ?[]const u8 = null,
    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const ShapeNode = struct {
    id: []const u8,                 // normalized: "root/critics/*/review"
    scope_template: []const u8,     // "root/critics/*"
    step_name: []const u8,
    kind: StepKind,
    host: HostTarget,
    role: ?[]const u8 = null,
    access: ?Access = null,
    observed_count: u32,
    sources: []const StepSource,
    instances: []const StepInstance,
    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const ShapeEdge = struct {
    from: []const u8,
    to: []const u8,
    kind: enum { seq, fan_out, loop_back, branch },
    count: u32,
    scenarios: []const []const u8,
    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const ShapeGraph = struct {
    format_version: u16 = 1,
    workflow: []const u8,
    source_runs: []const []const u8,
    untested_steps: []const []const u8,
    nodes: []const ShapeNode,
    edges: []const ShapeEdge,
    pub const json_schema = .{ .require_nullable_fields = false };
};
```

### Example Chained Run Shape Readout (`Tape -> Live` After Editing `prompts/publish.md`)

```mermaid
flowchart TD
    Draft["root/draft · turn (codex · local) · source=TAPE · ok · $0.00 · prompt.md + response.json"]

    subgraph Critics["scope: root/critics/* (fan_out concurrency=3)"]
        Rev0["critics/0/review (rex:bob) · TAPE · ok (approved)"]
        Rev1["critics/1/review (rex:bob) · TAPE · ok (1 blocker)"]
    end

    subgraph Fix["scope: root/fix/iter-* (2 iterations observed)"]
        Patch["patch (claude · local) · TAPE · iter 1,2 · ok"]
        Tests["unit_tests (cmd) · TAPE · iter 1 FAIL -> iter 2 PASS"]
        Patch --> Tests
        Tests -- "loop_back (iter 1 exit=1)" --> Patch
    end

    Handoff["prompt_sha256 changed on publish -> branched=true (Tape -> Live)"]
    Publish["root/publish · turn (claude · local) · source=LIVE · ok · $0.04 · 14.2s · new prompt.md + response.json"]

    Draft --> Rev0
    Draft --> Rev1
    Rev0 --> Patch
    Rev1 --> Patch
    Tests -- "exit=0" --> Handoff
    Handoff --> Publish
```

---

## 5. Rex Transport & Keepalive Contract (`workflow/rex.zig`, Rex API Rev 41)

Verified against `rex 1.0.2-preview.3` (API rev 41, strict `additionalProperties: false`).

1. **Always pass `-S HOST` explicitly** (never rely on `REX_SERVER`, which silently falls back to local if unreachable; check exit code `4` and `host_id`). Use `ssh://` or Tailscale (`--tailscale`, `tailnet-serve://`, `tailnet://:7297`). Bootstrap Linux+systemd hosts with `rex server install --yes ssh://HOST` (enabling `loginctl enable-linger` so logout does not kill the server).
2. **One shared headless `orch` session per host:** Ensure a zero-window session (`session.create` with no `initial_windows`) exists on `HOST` *before* calling `rex cp` (which requires an existing session and fails under `--no-fs`), staying well under `--max-sessions 64`.
3. **Exact `session.new_block` call (Preview rev 41):** `rex block new` has no flags in Preview rev 41, so `workflow/rex.zig` calls `rex -S HOST api call session.new_block` with:
   - `{ session_id, flavor: "com.superlogical.terminal.shell", idempotency_key, label: "<run-id>:<step-path>", options: { shell: "none", command: [...], cwd: "<verified-dir>", exit: { on_completion: false } } }`.
   - There is **no `placement` field** (`session.new_block` is unconditionally detached), the keep-open field is **`exit.on_completion: false`** (never `close.on_completion`), and the argv array is **`command`** (never `argv`).
   - Always pre-validate/create remote `workdir` and `<remote_run_dir>` because Rex's `cwd` silently falls back to `$HOME` if a directory is missing.
4. **File-harvest contract (never parse PTY output):** Rex terminal blocks wrap children in a PTY (merged stdout/stderr, CRLF translation, 64 MiB scrollback cap). Remote turns invoke the Zig `agent` CLI with `--prompt-file`, `--output-schema` and `--result-file` (and unified `--session <id>` / `--steer` when continuing or steering), wait for exit, pull the result file via `rex cp`, decode locally with `Codec(Step.Out).decodeWithWorkspace`, and call `block.close` (reclaiming `--max-blocks 1024`). Remote `cmd` steps redirect `>stdout.log 2>stderr.log` and harvest via `rex cp`.
5. **Keepalive without a replay engine (Option C + >60s reconciliation):**
   - Run the workflow binary itself inside a detached Rex block on an always-on host (`bob` with `loginctl enable-linger`). Laptop sleep or SSH drops leave the workflow advancing uninterrupted; a tiny local pointer file lets laptop `status`/`wait`/`cancel` attach statelessly via `rex -S bob`.
   - `rex events` disconnects slow consumers at **8 MiB** and client connections expire after **60s** (`connection_state: "lost"`), while detached worker blocks survive. On any disconnect/EOF, `workflow/rex.zig` backs off, reconnects, checks **`session.list_blocks`** by deterministic `label` (`<run-id>:<step-path>`) before ever retrying `session.new_block` (preventing double-spawn despite undocumented `idempotency_key` TTL), reads `last_exit` via **`com.superlogical.terminal.process`**, harvests files via `rex cp`, and calls `block.close`.
   - **Cancellation & GC:** Under `io.swapCancelProtection(.blocked)`, send `ctrl+c`, wait a **5s grace window** for `terminal.child_exited` so remote `agent` completes `Session.close`, then call `block.close` with a **10s unreachable timeout** (logging `warning_code = "orphan_block"` if unreachable so Promise 3 never hangs). Provide `gc` to sweep blocks whose `<run-id>:` prefix belongs to finished or dead runs.
   - **Honest boundary:** Orchestrator host reboot stops an in-flight workflow (automatic crash-recovery replay VMs are out of scope); worker host reboot surfaces `DeliveryUncertain` and never auto-retries mutating steps.
6. **Secrets & trust boundary:** Never pass secrets via Rex `--env`, `options.env` or CLI argv (persisted plaintext in `~/.local/state/rex/servers/<id>/snapshot`, `0600`). Rely strictly on host-local CLI logins, `~/.agent/config.json` or `0600` key files (noting `shell: "none"` skips `~/.zshrc`/`~/.bashrc` for embedded Pi). Rex has transport-only OS-user trust today — never use `--allow-anonymous`; treat this strictly as a single-user / trusted dev-fleet orchestrator.

---

## 6. Estimated Size Budget & Parallel Track A / Track B Integration

| Subsystem | Files | Est. Non-Test Zig LOC |
| --- | --- | ---: |
| Core workflow primitives | `scope.zig`, `spill.zig`, `fan_out.zig`, `cmd` | ~700–890 |
| Flat `Steps` & preflight | `steps.zig`, `preflight.zig` | ~280–390 |
| Comptime `Driver` stack | `driver.zig`, `record.zig`, `tape.zig`, test-only `script.zig` | ~480–620 |
| Shape projector & emitters | `shape.zig` (`graph.json`, Mermaid, ASCII) | ~220–300 |
| Optional Rex adapter & CLI | `rex.zig`, workflow CLI glue | ~610–810 |
| **Total `workflow/` layer** | **Pure Zig `0.17.1`, zero `link_libc`, zero AST/UI/daemon bloat** | **~2,290–3,010** |

**Zero-throwaway Track A + Track B parallel plan:** Track B implements and unit-tests `workflow/{steps,scope,spill,fan_out,driver,record,script,tape,shape,preflight}.zig` immediately against `Codec(T)` + `std.Io` (unblocking `$0` rehearsals and Z-Boy `graph.json` fixtures on day one), then wires `LiveDriver` and `workflow/rex.zig` directly onto Track A's native Zig `session.zig` and Zig `agent` CLI (`--prompt-file`, `--output-schema`, `--result-file`, `--session`, `--steer`) once Track A's first route (`codex-cli`) lands — zero throwaway Rust-CLI bridge to maintain or delete.
