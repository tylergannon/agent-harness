# Zig 0.17.1 Workflows, Rehearsals & Rex Distribution

Status: **active** · Pinned compiler: [Zig 0.17.1](../.zigversion) · Companion to [CHAPTER-0002](../../docs/chapters/CHAPTER-0002-headless-zig-harness.md) and [architecture-and-libraries.md](architecture-and-libraries.md)

---

## 1. What We Are Building

A workflow in `agent-harness/zig` is **just an ordinary Zig function**: `pub fn run(scope: anytype, alloc: Allocator, input: ...)`. All branching, loops, retries, `defer` cleanup, and data transforms are plain Zig code — there is no workflow DSL, no AST scraper, no custom linter, and no distributed control-plane daemon.

Because `scope` is parameterized at `comptime` over a tiny two-method **`Driver`** (`turn` and `cmd` — choosing a modest name, never `Backend` or `Engine`), that **exact same `run()` function** executes in three modes:

1. **Live (`LiveDriver`):** Runs real agent turns locally via Zig `Session` or on remote machines over **Rex** detached blocks — keeping your workflow alive across laptop sleep and network drops without a replay engine.
2. **Rehearsed (`ScriptDriver`):** Runs your real `run()` function in **~5ms for `$0`** against scripted step outputs, unit-testing glue logic, branching, loops and cancellation while saving the **literal rendered `prompt.md`** every downstream agent would receive.
3. **Replayed / Chained (`TapeDriver`):** Feeds *any* prior recorded run directory (`runs/<run-id>/`) back into `run()` — either as a `$0` regression test with one overridden step (`.overlay_script`) or as a fast prompt-iteration loop that replays upstream steps for `$0` and switches live at the first edited prompt (KISS `.branch_live`).

Every mode writes the **exact same `runs/<run-id>/` directory** (`run.json`, `run.jsonl`, `steps/*/prompt.md`, `response.json`, `graph.json`). One projector turns any single run or set of rehearsals into `graph.json`, so postmortem debugging and external `z-kit` / Mermaid / terminal visualizations work identically for rehearsals, chained runs, and production failures.

```mermaid
flowchart LR
    RunFn["Ordinary Zig pub fn run(scope, alloc, input)"] --> Rec["RecordDriver (Unified Run Writer)"]

    subgraph Chain["Comptime Duck-Typed 2-Method Driver (turn, cmd)"]
        Rec --> Tape["TapeDriver (reads prior run.jsonl + steps/)"]
        Tape -- "cache hit (source=tape)" --> Rec
        Tape -- "miss / prompt edit / --from-step" --> Next["LiveDriver (Zig Session + Rex) or ScriptDriver ($0 test)"]
    end

    Rec --> Dir["Unified runs/<run-id>/ (run.json, run.jsonl, steps/*/prompt.md + response.json)"]
    Dir -- "Feed back into future run" --> Tape
    Dir --> Proj["Shape Projector (shape.zig)"]
    Proj --> Graph["graph.json (Single Run, Chained Run, or Merged Rehearsals)"]
    Graph --> Viewers["External z-kit Canvas · Mermaid · ASCII · Evaluator Agents"]
```

---

## 2. What a Workflow Looks Like

Start with the workflow itself — completely ordinary Zig code:

```zig
pub fn run(scope: anytype, alloc: Allocator, input: SprintInput) !Summary {
    // 1. Typed turn: encodes DraftIn, renders prompt.md, decodes Draft via Codec(Draft)
    const draft = try scope.turn(Steps.draft, alloc, .{
        .intent = input.intent,
        .repo_notes = input.repo_notes,
    });

    // 2. Multi-host parallel fan_out with bounded concurrency and early .until quorum
    const peers = try buildPeerInputs(alloc, input.intent, draft);
    const reviews = try scope.fanOut(Review, alloc, "critics", peers, .{
        .concurrency = 3,
        .until = twoApproved,
    }, struct {
        fn critique(child: anytype, a: Allocator, peer: ReviewIn) !Review {
            return try child.turn(Steps.review, a, peer);
        }
    }.critique);

    // 3. Ordinary Zig `if` + `for` fix loop with a named command
    var last_test_err: []const u8 = "";
    if (collectBlockers(alloc, reviews)) |blockers| {
        for (1..5) |iter| {
            var fix_scope = try scope.childFmt("fix/iter-{d}", .{iter});
            defer fix_scope.deinit();

            _ = try fix_scope.turn(Steps.patch, alloc, .{
                .blockers = blockers,
                .previous_test_error = last_test_err,
            });
            const check = try fix_scope.cmd(Steps.unit_tests, alloc, .{});
            if (check.exit_code == 0) break;
            last_test_err = check.stderr;
        }
    }

    // 4. Final typed synthesis turn
    return try scope.turn(Steps.publish, alloc, .{
        .draft = draft,
        .reviews = reviews,
    });
}
```

### Named `Step` and `Cmd` Definitions (Small Convenience Table)

Alongside `run()`, a small `const Steps` struct holds the named step and command definitions — roles, hosts, `@embedFile` prompts and `.in`/`.out` `Codec(T)` types — so `run()`, unit tests (`ScriptDriver`), and preflight checks (`orch check`) share typed handles instead of repeating strings and types:

```zig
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
        .interpolate = true, // opt-in comptime-checked {{field}} substitution (~60 LOC)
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

    pub const unit_tests = orch.Cmd(.{
        .name = "unit_tests",
        .host = .{ .kind = .local },
        .argv = &.{ "zig", "build", "test" },
    });
};
```

- **Prompt rendering:** By default, `scope.turn` renders `.in` deterministically under `# Inputs` (sorted fields, raw strings for `[]const u8`, compact JSON via `Codec(F).encode` for structs/slices, matching [workflow.rs](../../crates/agent-harness/src/workflow.rs)) ahead of `# Task\n\n` + the `@embedFile` Markdown. Setting `.interpolate = true` enables a ~60 LOC comptime check that scans `{{field}}` placeholders against `@hasField(In, field)` and raises `@compileError` on any typo (no loops, conditionals or filters).
- **Context-budget artifact spillover (`spill.zig`):** Any single binding > **32 KiB** (or aggregate prompt > **96 KiB**) spills atomically to `<run_dir>/artifacts/<sha256[0..16]>-<key>.<ext>` (content-addressed dedup) and renders inline as a compact stub (`[Artifact spilled: <path> | 184 KiB | sha256:... | preview]`). For remote Rex hosts, `spill.zig` pushes only unpushed artifact hashes via `rex cp` and rewrites the stub to the remote path.

---

## 3. The Developer Loop

### 3.1 Unit-Test Logic & Inspect Literal `prompt.md` in 5ms for `$0` (`ScriptDriver`)

Run the real `run()` function in ordinary `zig test` blocks against `ScriptDriver` + `RecordDriver`. Tests verify branching, loop guards, `.until` cancellation, `DeliveryUncertain` handling, zero leaks under `testing.allocator`, and the **exact rendered `prompt.md` bytes** downstream agents receive:

```zig
test "blocker triggers fix loop and passes test failure into iter-2 patch prompt" {
    var script = ScriptDriver.init(testing.allocator);
    defer script.deinit();

    try script.on(Steps.draft, .ok(Draft{ .plan = "v1", .peers = &.{"codex", "claude"} }));
    // Order-independent fan_out matching (safe under concurrency = 3)
    try script.when(Steps.review, .{ .fan_out_index = 0 }, .ok(Review{ .approved = true, .blockers = &.{} }));
    try script.when(Steps.review, .{ .fan_out_index = 1 }, .ok(Review{ .approved = false, .blockers = &.{"missing error check"} }));
    try script.onPath("root/fix/iter-1/patch#1", .ok(Patch{ .summary = "first try" }));
    try script.onPath("root/fix/iter-1/unit_tests#1", .cmd(.{ .exit_code = 1, .stderr = "FAIL test_parse" }));
    try script.onPath("root/fix/iter-2/patch#1", .ok(Patch{ .summary = "fixed parse" }));
    try script.onPath("root/fix/iter-2/unit_tests#1", .cmd(.{ .exit_code = 0, .stdout = "All passed" }));
    try script.on(Steps.publish, .ok(Summary{ .published = true }));

    var rec = try RecordDriver(ScriptDriver).init(io, testing.allocator, &script, .{
        .out_dir = "runs/rehearsal-blocker-fix",
        .scenario = "blocker_fix_loop",
    });
    defer rec.deinit();

    // Promise 1: run-scoped arena backed by testing.allocator reclaims all Codec(T) slices on exit
    var run_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer run_arena.deinit();

    var root = try Scope(@TypeOf(rec)).init(io, testing.allocator, &rec, .{ .workdir = "." });
    defer root.deinit();

    const summary = try sprint_workflow.run(&root, run_arena.allocator(), test_input);
    try testing.expect(summary.published);

    // Assert on the LITERAL rendered prompt.md iter-2's patch agent received
    const iter2_prompt = try rec.readStepPrompt(testing.allocator, "root/fix/iter-2/patch#1");
    defer testing.allocator.free(iter2_prompt);
    try testing.expect(std.mem.indexOf(u8, iter2_prompt, "FAIL test_parse") != null);
    try testing.expect(std.mem.indexOf(u8, iter2_prompt, "missing error check") != null);
}

test "fan_out .until quorum cancels held worker cleanly (Promise 3)" {
    var entered_gate = std.Io.Event.unset;
    var script = ScriptDriver.init(testing.allocator);
    defer script.deinit();

    // concurrency >= 3 ensures worker 0 starts alongside workers 1 & 2:
    // worker 0 sets entered_gate on entry then parks until cancelled; workers 1 & 2 win quorum
    try script.on(Steps.draft, .ok(Draft{ .plan = "v1", .peers = &.{"a", "b", "c"} }));
    try script.when(Steps.review, .{ .fan_out_index = 0 }, .holdUntilCancelled(&entered_gate));
    try script.when(Steps.review, .{ .fan_out_index = 1 }, .okAfter(&entered_gate, Review{ .approved = true, .blockers = &.{} }));
    try script.when(Steps.review, .{ .fan_out_index = 2 }, .okAfter(&entered_gate, Review{ .approved = true, .blockers = &.{} }));
    try script.on(Steps.publish, .ok(Summary{ .published = true }));
}

test "DeliveryUncertain halts cleanly without retrying" {
    var script = ScriptDriver.init(testing.allocator);
    defer script.deinit();
    try script.on(Steps.draft, .uncertain("req_9f2a", true, "worker rebooted"));
    // Verifies run() returns DeliveryUncertain and Steps.review is never called
}
```

Running a workflow's scenario suite also checks comptime step coverage against `@typeInfo(Steps)` — printing which steps were exercised, where every rendered `prompt.md` lives, and any untested steps (`untested: [patch]`).

### 3.2 Run Distributed Across Machines with Keepalive (`LiveDriver` + Rex)

To run multi-step workflows unattended across laptop sleep and Wi-Fi drops **without** building a workflow replay VM:
1. Launch the compiled workflow binary inside a detached Rex block on an always-on host (e.g., `bob` with `loginctl enable-linger`). A tiny local pointer file lets your laptop attach, check status (OSC 7501 `program_status` + `run.jsonl`), wait, or cancel statelessly via `rex -S bob`.
2. When a step targets a remote host (e.g., `.host = .{ .kind = .rex, .name = "mac" }`), `LiveDriver` pushes deduped spilled artifacts via `rex cp`, spawns a detached Rex block on `mac` invoking `agent --prompt-file ... --output-schema ... --result-file ...`, reconciles across >60s network drops by matching the block's deterministic label, harvests the result file via `rex cp`, and closes the block.

### 3.3 Debug a Failed Production Run or Iterate on a Prompt (`TapeDriver` + `ShapeGraph`)

Every production run writes `runs/<run-id>/` with the exact `prompt.md`, `response.json` (or `raw_output.txt` on `.invalid_output`), `run.jsonl` and `graph.json`. From that single directory you can:
- **Pinpoint a failure:** Open `graph.json` in `z-kit` / Mermaid / CLI and read the exact `prompt.md` + `raw_output.txt` of the failing step.
- **Turn a production run into a 5ms regression test (`.overlay_script`):** Feed `runs/<prod-id>/` into `TapeDriver(ScriptDriver)`, override only the broken step, and verify how your downstream Zig code reacts.
- **Iterate live on a downstream prompt (KISS `.branch_live`):** Edit `prompts/publish.md` and run `TapeDriver(LiveDriver)` against `runs/<prod-id>/`. Upstream steps (`draft`, `critics`, `fix`) match hashes and replay in milliseconds for `$0` (`source = .tape`); `publish`'s `prompt_sha256` changes, so `TapeDriver` prints one stderr note and runs `publish` live (`source = .live`) — **zero `git` shell-outs or working-tree policing**:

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

## 4. Implementation Blueprint (4 Small Subsystems)

### 4.1 `Scope` & Comptime Duck-Typed `Driver` (`driver.zig`, `record.zig`, `script.zig`, `tape.zig`)

`Scope(comptime Driver: type)` uses **comptime duck typing** with **zero `VTable` and zero `*anyopaque`**. Any `Driver` implements strictly two methods:

```zig
// Comptime duck-typed Driver contract (zero VTable, zero *anyopaque):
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

Key mechanics honoring the [Three Promises](../README.md#three-promises) on Zig `0.17.1` `std.Io`:
- **Lifetimes & `Codec(T)` decoding:** `LiveDriver` and `TapeDriver` decode JSON into caller-owned `result_alloc` via **`Codec(Step.Out).decodeWithWorkspace(result_alloc, &ws, raw_json, &diag)`** using a scratch-backed `ExpandableWorkspace` whenever `!C.Workspace.is_fixed` (required for any struct containing unbounded non-text slices `[]const E`, per [root.zig](../src/root.zig) and [meta.zig](../src/meta.zig)). **On `.ok`, raw provider bytes are discarded immediately** when reclaiming the per-turn scratch arena; only `.invalid_output` retains `raw_output` + `codec.Diagnostic`.
- **`RecordDriver(comptime Inner: type)`:** Writes write-ahead `step.intent` to `run.jsonl` (under `std.Io.Mutex`, flushed before dispatch), writes `input.json` and literal `prompt.md` to `steps/<seq4>-<sanitized_step_path>/`, delegates to `self.inner`, then writes canonical `response.json` on `.ok` via **`Codec(Step.Out).encodeWithOptions(writer, ok.value, .{ .validate_utf8 = false })`** when `ok.source == .live` (already UTF-8 validated by `decodeWithWorkspace`; default `validate_utf8 = true` for `ScriptDriver`/untrusted sources), or `raw_output.txt` on `.invalid_output`, or `stdout.log`/`stderr.log` for `cmd`, appends `step.settled`, and emits throttled OSC 7501 `program_status`.
- **Concurrency & cancellation (`fan_out.zig`):** Workers run inside `std.Io.Group` (`defer group.cancel(io)`), returning owned per-result arenas through a bounded `std.Io.Queue`. Mandatory cleanup (`Session.close` with bounded timeout, local `kill(-pgid, SIGTERM->SIGKILL)`, Rex bounded-grace cancel) runs inside `io.swapCancelProtection(.blocked)`. Late results after an `until` match are drained and freed before returning.
- **`ScriptDriver` determinism (`script.zig` — test/rehearsal-only, evaporates from release builds):** Protected by `std.Io.Mutex`, **always releasing `self.mutex` before waiting on any gate or cancel wait**. Resolves requests via a deterministic 3-tier matcher: (1) exact `step_path`, (2) typed key/predicate match on `step_name` (`.fan_out_index`, `.iter`, `.contains`), (3) unconditional `step_name` default (failing with `error.AmbiguousConcurrentScript` if multiple distinct sequential entries are hit concurrently inside a `fan_out`).
- **`TapeDriver(comptime Fallback: type)` (`tape.zig`):** Indexes prior `run.jsonl` by `step_path` (order-independent under `fan_out`).
  - `prompt_sha256` normalizes `<run_dir>` → `$RUN_DIR` so spilled artifact paths match across `runs/OLD/` → `runs/NEW/`.
  - `kind == .cmd` hashes `argv + rel_workdir` into `input_sha256`.
  - Modes: **`.strict`** (`error.TapeDiverged` on any hash miss), **`.overlay_script`** (check script overrides first, replay rest from tape), and **KISS `.branch_live`** (guards `branched` with `std.Io.Mutex`; inside a concurrent `fan_out`, siblings evaluate hashes independently so unchanged siblings deterministically replay from tape regardless of thread scheduling, latching global `branched = true` at the join; prints one stderr handoff note and continues live — zero `git` checks).
  - Always decodes `steps/<dir>/response.json` via current `Codec(Step.Out).decodeWithWorkspace` (`error.TapeSchemaMismatch` on breaking struct edits) and preserves `outcome == .uncertain` (`DeliveryUncertain`) unless explicitly overridden via `--from-step`.

### 4.2 Unified Run Directory (`runs/<run-id>/`) & `ShapeGraph` (`graph.json`)

```text
runs/<run-id>/
  run.json                                # RunManifest
  run.jsonl                               # Write-ahead intent, settled and warning NDJSON events
  graph.json                              # Projected ShapeGraph (single run or merged rehearsals)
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

All schemas below use plain structs + exhaustive enums (honoring [meta.zig](../src/meta.zig) struct-only union payload rules) and `pub const json_schema = .{ .require_nullable_fields = false };` so [encode.zig](../src/encode.zig) omits null optional keys, matching `z-kit`'s `key?: T` wire contract. Timestamps are RFC 3339 `[]const u8`; integer counts/durations use `u32`/`i32` (JS safe integer bounds).

```zig
pub const HostTarget = struct {
    kind: enum { local, rex, dynamic } = .local,
    name: ?[]const u8 = null,
    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const Access = enum { full, workspace, read_only };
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

### 4.3 Distributed Execution over Rex (`workflow/rex.zig`, Rex API Rev 41)

`agent` core keeps **zero Rex dependency** (only a ~30–50 LOC OSC 7501 `REX_BLOCK` seam). Optional `workflow/rex.zig` shells out to the `rex` CLI (`1.0.2-preview.3`, API rev 41, strict `additionalProperties: false`):

1. **Explicit host targeting & session preflight:** Always pass `-S HOST` explicitly (never rely on `REX_SERVER`, which silently falls back to local; check exit code `4` and `host_id`). Bootstrap Linux+systemd hosts with `rex server install --yes ssh://HOST` (`loginctl enable-linger`). Ensure one shared zero-window headless `orch` session (`session.create` without `initial_windows`) exists on `HOST` *before* calling `rex cp` (which requires an existing session and fails under `--no-fs`), staying well under `--max-sessions 64`.
2. **Exact `session.new_block` schema:** `rex block new` has no flags in Preview rev 41, so spawn detached blocks via `rex -S HOST api call session.new_block` with `{ session_id, flavor: "com.superlogical.terminal.shell", idempotency_key, label: "<run-id>:<step-path>", options: { shell: "none", command: [...], cwd: "<verified-dir>", exit: { on_completion: false } } }`. There is **no `placement` field**, keep-open is **`exit.on_completion: false`** (never `close.on_completion`), and argv is **`command`** (never `argv`). Always validate/create remote `workdir` and `<remote_run_dir>` explicitly because Rex's `cwd` silently falls back to `$HOME`.
3. **File-harvest contract (never parse PTY output):** Rex terminal blocks wrap children in a PTY (merged stdout/stderr, CRLF translation, 64 MiB scrollback cap). Remote turns invoke the Zig `agent` CLI with `--prompt-file`, `--output-schema` and `--result-file` (plus unified `--session <id>` / `--steer` when continuing or steering), wait for exit, pull the result file via `rex cp`, decode locally with `Codec(Step.Out).decodeWithWorkspace`, and call `block.close` (reclaiming `--max-blocks 1024`). Remote `cmd` steps redirect `>stdout.log 2>stderr.log` and harvest via `rex cp`.
4. **>60s reconnect, bounded-grace cancel & `gc`:** `rex events` disconnects slow consumers at **8 MiB** and client state expires after **60s** (`connection_state: "lost"`), while detached worker blocks survive. On disconnect/EOF, reconnect with backoff, match blocks in **`session.list_blocks`** by deterministic `label` (`<run-id>:<step-path>`) before ever retrying `session.new_block` (preventing double-spawn despite undocumented `idempotency_key` TTL), inspect `last_exit` via **`com.superlogical.terminal.process`**, harvest via `rex cp`, and call `block.close`. On cancel, send `ctrl+c` under `io.swapCancelProtection(.blocked)`, wait a **5s grace window** for `terminal.child_exited` so remote `agent` runs `Session.close`, then call `block.close` with a **10s unreachable timeout** (logging `warning_code = "orphan_block"` so Promise 3 never hangs). Provide `gc` to sweep dead-run blocks. *(Honest boundary: orchestrator host reboot stops an in-flight workflow; worker host reboot surfaces `DeliveryUncertain` and never auto-retries mutating steps.)*
5. **Secrets & trust boundary:** Never pass secrets via Rex `--env`, `options.env` or CLI argv (persisted plaintext in `0600` snapshots). Require host-local CLI logins, `~/.agent/config.json` or `0600` key files (noting `shell: "none"` skips `~/.zshrc`/`~/.bashrc` for embedded Pi). Rex uses transport-only OS-user trust — never `--allow-anonymous`; strictly single-user / trusted dev-fleet.

### 4.4 Module Map, Honest LOC Budget & Track A / Track B Split

| Subsystem | Files (`zig/src/workflow/`) | Est. Non-Test Zig LOC |
| --- | --- | ---: |
| Core workflow primitives | `scope.zig`, `spill.zig`, `fan_out.zig`, `cmd` | ~700–890 |
| Named step definitions & preflight | `steps.zig`, `preflight.zig` | ~280–390 |
| Comptime `Driver` stack | `driver.zig`, `record.zig`, `tape.zig`, test-only `script.zig` | ~480–620 |
| Shape projector & emitters | `shape.zig` (`graph.json`, Mermaid, ASCII) | ~220–300 |
| Optional Rex adapter & CLI | `rex.zig`, workflow CLI glue | ~610–810 |
| **Total `workflow/` layer** | **Pure Zig `0.17.1`, zero `link_libc`, zero AST/UI/daemon bloat** | **~2,290–3,010** |

**Zero-throwaway Parallel Track A + Track B split:**
- **Track A (Core Harness):** Pure-Zig `config.zig`, `store.zig` (`owner.lock` `O_CLOEXEC`, `session.json`, `events.jsonl`, `steer.sock`, `queue/`), unified `--session`/`--steer` + `--prompt-file`/`--output-schema`/`--result-file` CLI, pure-Zig `transport/` (`proc.zig`, `http_sse.zig`, `ws_unix.zig`), `session.zig`, 5 routes and embedded Pi.
- **Track B (Parallel right now — zero throwaway Rust-CLI bridge):** Build and unit-test `workflow/{steps,scope,spill,fan_out,driver,record,script,tape,shape,preflight}.zig` immediately against `Codec(T)` + `std.Io` (unblocking `$0` rehearsals and Z-Boy `graph.json` fixtures right away), then wire `LiveDriver`, `workflow/rex.zig` and the compiled sprint planner straight onto Track A's native Zig `session.zig` and Zig `agent` CLI once Track A's first route (`codex-cli`) lands.
