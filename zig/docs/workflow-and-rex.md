# Zig 0.17.1 Workflows, Rehearsals & Rex Distribution

Status: **active** · Pinned compiler: [Zig 0.17.1](../.zigversion) · Companion to [CHAPTER-0002](../../docs/chapters/CHAPTER-0002-headless-zig-harness.md) and [architecture-and-libraries.md](architecture-and-libraries.md)

---

## 1. What We Are Building

A workflow in `agent-harness/zig` is **an ordinary Zig function that reads like pseudocode**. You state facts once into lexical `Scope` context (`scope.set`, `scope.setJson`, `scope.check`), open role-decoupled `Session` handles owned by that scope (`scope.session`), ask for prose (`orch.Text`) or typed `Codec(T)` structs with prompts right at the call site, and coordinate parallel work with `Group` and `fanOut`. There are no throwaway `In` wrapper structs, no workflow DSL, no AST scraper, no custom linter, and no distributed control-plane daemon.

Because `Scope` is parameterized at `comptime` over a six-operation **`Driver`** (`sessionStart`, `sessionFork`, `sessionSteer`, `sessionClose`, `turn`, `cmd` — modest name, never `Backend` or `Engine`), that **exact same workflow function** runs in three modes:

1. **Live (`LiveDriver`):** Runs real agent sessions locally via Zig `Session` or on remote machines over **Rex** detached blocks — keeping multi-step workflows alive across laptop sleep and network drops without a replay VM.
2. **Rehearsed (`ScriptDriver`):** Runs your real workflow function in **~5ms for `$0`** against scripted outcomes, unit-testing scope shadowing, multi-turn sessions, forks, `Group`/`fanOut` cancellation, and invalid-output self-repair while saving the **literal rendered `prompt.md`** every downstream agent would receive.
3. **Replayed / Chained (`TapeDriver`):** Feeds *any* recorded run directory (`runs/<run-id>/`) back into your workflow — either as a `$0` regression test overriding one step (`.overlay_script`) or as a fast prompt-iteration loop replaying upstream steps for `$0` and switching live at the first edited prompt (KISS `.branch_live`).

Every mode writes the **exact same `runs/<run-id>/` directory** (`run.json`, `run.jsonl`, `steps/*/prompt.md`, `response.{md,json}`, `graph.json`). One projector turns any single run or merged set of rehearsals into `graph.json`, so postmortem debugging and external `z-kit` / Mermaid / CLI visualizations work identically for rehearsals and production runs.

### Start Small: A Complete 9-Line Workflow

```zig
pub fn review(scope: anytype, alloc: Allocator, goal: []const u8) !Result {
    try scope.set("goal", goal);
    const reviewer = try scope.session(roles.code_review, .{});
    const result = try reviewer.generate(Result, scope, alloc, review_prompt, .{});
    try scope.setJson("result", result);
    return result;
}
```

Look at what is **absent**: no `ReviewIn` struct, no step registration table, no hardcoded `"claude"`/`"codex"` model name, and no `defer reviewer.close()` (`scope.deinit()` closes every session and service adopted by `scope` automatically!).

### Real Multi-Stage Workflow: Roles, Lexical Context, Prose + Typed Turns, `Group`, `fanOut`, `check`, and `fork`

```zig
pub fn implementFeature(scope: anytype, alloc: Allocator, goal: []const u8) !void {
    try scope.set("goal", goal);

    // 1. Heterogeneous concurrency: distinct named child scopes (fail-fast cancel + join)
    var research = scope.group("research");
    research.go("backend", alloc, struct {
        fn run(s: anytype, a: Allocator) !void {
            const r = try s.session(roles.code_research, .{});
            // >60% of real turns are prose (orch.Text — zero throwaway Out struct!)
            const notes = try r.generate(orch.Text, s, a, "Map backend touchpoints.", .{});
            try s.set("backend notes", notes);
        }
    }.run);
    research.go("frontend", alloc, struct {
        fn run(s: anytype, a: Allocator) !void {
            const r = try s.session(roles.code_research, .{});
            const notes = try r.generate(orch.Text, s, a, "Map UI touchpoints.", .{});
            try s.set("frontend notes", notes);
        }
    }.run);
    try research.wait();

    // 2. Scoped iteration with a warm multi-turn session owned by the outer scope
    const coder = try scope.session(roles.coding, .{ .name = "coder" });
    for (1..5) |iter| {
        var lap = try scope.child("fix"); // deterministic key: "root/fix.1", "root/fix.2", ...
        defer lap.deinit();
        try lap.set("iteration", iter);

        // Coder keeps conversation history & prompt cache across laps; lap context resets each lap
        const report = try coder.generate(orch.Text, &lap, alloc, implement_prompt, .{});
        try lap.set("worker report", report);

        // One-line deterministic check: runs command AND injects {command, exit_code, stdout, stderr} into lap!
        try lap.check("unit tests", &.{ "zig", "build", "test" }, .{});

        // Fresh QA validator sees ONLY the selected keys (no context drowning), returning typed Codec(Assessment)
        const qa = try lap.session(roles.qa_orchestration, .{ .name = "qa" });
        const assessment = try qa.generate(Assessment, &lap, alloc, validate_prompt, .{
            .context_keys = &.{ "goal", "worker report", "unit tests" },
        });
        try lap.setJson("assessment", assessment);

        if (assessment.passed) {
            // Optional native fork adopted by `lap` (dies when `lap.deinit()` runs!)
            const verifier = try coder.fork(&lap, "self-check");
            _ = try verifier.generate(orch.Text, &lap, alloc, "Double-check the diff for edge cases.", .{});
            break;
        }
    }

    // 3. Homogeneous fan_out across peer drafts with bounded concurrency & early .until quorum
    const reviews = try scope.fanOut(Review, alloc, "critics", peers, .{
        .concurrency = 3,
        .until = twoApproved,
    }, struct {
        fn critique(child: anytype, a: Allocator, peer_draft: []const u8) !Review {
            try child.set("peer draft", peer_draft);
            const critic = try child.session(roles.architectural_critique, .{ .name = "critic" });
            return try critic.generate(Review, child, a, critique_prompt, .{});
        }
    }.critique);
    try scope.setJson("reviews", reviews);
}
```

```mermaid
flowchart LR
    RunFn["Ordinary Zig Workflow Function + RoleBindings"] --> Rec["RecordDriver (Unified Run Writer)"]

    subgraph Chain["Comptime Duck-Typed 6-Op Driver (sessionStart/Fork/Steer/Close, turn, cmd)"]
        Rec --> Tape["TapeDriver (reads prior run.jsonl + steps/)"]
        Tape -- "cache hit (source=tape)" --> Rec
        Tape -- "miss / prompt edit / --from-step" --> Next["LiveDriver (Zig Session + Rex) or ScriptDriver ($0 test)"]
    end

    Rec --> Dir["Unified runs/<run-id>/ (run.json, run.jsonl, steps/*/prompt.md + response, graph.json)"]
    Dir -- "Feed back into future run" --> Tape
    Dir --> Proj["Shape Projector (shape.zig)"]
    Proj --> Graph["graph.json (Single Run, Chained Run, or Merged Rehearsals)"]
    Graph --> Viewers["External z-kit Canvas · Mermaid · ASCII · Evaluator Agents"]
```

---

## 2. The Developer Loop

### 2.1 Unit-Test Workflows & Inspect Literal `prompt.md` in 5ms for `$0` (`ScriptDriver`)

Run your real workflow function in `zig test` against `ScriptDriver` + `RecordDriver`. Tests verify scope shadowing, `check` evidence injection, retained multi-turn sessions, forks, `.until` cancellation, invalid-output self-repair, `DeliveryUncertain` halts, zero leaks under `testing.allocator`, and the **literal rendered `prompt.md`** bytes downstream agents see:

```zig
test "fix loop feeds unit-test failure into iter-2 coder prompt and reuses warm session" {
    var script = ScriptDriver.init(testing.allocator);
    defer script.deinit();

    // Order-independent matching by scope_path / session_name / cmd_name (safe under Group & fanOut!)
    try script.onScope("root/research.1/backend.1", .text("backend touches router.zig"));
    try script.onScope("root/research.1/frontend.1", .text("frontend touches panel.svelte"));

    try script.onSessionTurn("coder", 1, .text("initial patch applied"));
    try script.onCmd("root/fix.1", "unit tests", .{ .exit_code = 1, .stderr = "FAIL test_parse" });
    try script.onScope("root/fix.1", .ok(Assessment{ .passed = false, .gaps = &.{"fix test_parse"} }));

    try script.onSessionTurn("coder", 2, .text("fixed parser bug"));
    try script.onCmd("root/fix.2", "unit tests", .{ .exit_code = 0, .stdout = "All passed" });
    try script.onScope("root/fix.2", .ok(Assessment{ .passed = true, .gaps = &.{} }));
    try script.onSessionTurn("self-check", 1, .text("diff verified"));

    // Fan-out quorum: deterministic fan_out_index matching (never global arrival order!)
    try script.when(.{ .scope_prefix = "root/critics.1", .fan_out_index = 0 }, .ok(Review{ .approved = true }));
    try script.when(.{ .scope_prefix = "root/critics.1", .fan_out_index = 1 }, .ok(Review{ .approved = true }));

    var rec = try RecordDriver(ScriptDriver).init(io, testing.allocator, &script, .{
        .out_dir = "runs/rehearsal-fix-loop",
        .scenario = "fix_loop",
    });
    defer rec.deinit();

    // Promise 1: run-scoped arena backed by testing.allocator reclaims all Codec(T) slices on exit
    var run_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer run_arena.deinit();

    var root = try Scope(@TypeOf(rec)).init(io, testing.allocator, &rec, .{
        .project = ".",
        .workdir = ".",
        .roles = test_role_bindings,
    });
    defer root.deinit(); // automatically closes coder + any remaining child sessions/services

    try implementFeature(&root, run_arena.allocator(), "Add streaming parser");

    // Assert on the LITERAL rendered prompt.md that QA and coder received, plus session reuse & fork
    const qa1_prompt = try rec.readStepPrompt(testing.allocator, "root/fix.1#turn:2");
    defer testing.allocator.free(qa1_prompt);
    try testing.expect(std.mem.indexOf(u8, qa1_prompt, "FAIL test_parse") != null);
    try testing.expectEqualStrings(rec.sessionIdOf("root/fix.1#turn:1"), rec.sessionIdOf("root/fix.2#turn:1"));
}

test "fan_out .until quorum cancels held worker cleanly (Promise 3)" {
    var entered_gate = std.Io.Event.unset;
    var script = ScriptDriver.init(testing.allocator);
    defer script.deinit();

    // concurrency >= 3 ensures worker 0 starts alongside workers 1 & 2:
    // worker 0 sets entered_gate on entry (after releasing mutex) then parks until cancelled
    try script.when(.{ .scope_prefix = "root/critics.1", .fan_out_index = 0 }, .holdUntilCancelled(&entered_gate));
    try script.when(.{ .scope_prefix = "root/critics.1", .fan_out_index = 1 }, .okAfter(&entered_gate, Review{ .approved = true }));
    try script.when(.{ .scope_prefix = "root/critics.1", .fan_out_index = 2 }, .okAfter(&entered_gate, Review{ .approved = true }));
}

test "invalid output self-repairs inside generate; DeliveryUncertain halts immediately" {
    var script = ScriptDriver.init(testing.allocator);
    defer script.deinit();
    // Attempt 1 returns malformed JSON -> generate re-asks same session with Codec(T) Diagnostic -> Attempt 2 succeeds
    try script.onSessionTurn("qa", 1, .invalidOutput("{\"passed\":\"yes\"}"));
    try script.onSessionTurn("qa", 2, .ok(Assessment{ .passed = true, .gaps = &.{} }));
    // Separately: .uncertain("req_9f2a", true, "worker rebooted") halts immediately without retry
}
```

### 2.2 Run Distributed Across Machines with Keepalive (`LiveDriver` + Rex)

To run multi-step workflows unattended across laptop sleep and Wi-Fi drops **without** building a workflow replay VM:
1. Launch the compiled workflow binary inside a detached Rex block on an always-on host (e.g., `bob` with `loginctl enable-linger`). A tiny local pointer file lets your laptop attach, check status (OSC 7501 `program_status` + `run.jsonl`), wait, or cancel statelessly via `rex -S bob`.
2. Any role whose `RoleBinding` points to a remote host (`.host = .{ .kind = .rex, .name = "mac" }`) executes over Rex detached blocks automatically — **without changing a single line of workflow code**.

### 2.3 Debug a Failed Run or Iterate on a Prompt (`TapeDriver` + `ShapeGraph`)

Every production run writes `runs/<run-id>/` with literal `prompt.md`, `response.{md,json}` (or `raw_output.txt`), `run.jsonl` and `graph.json`. From that directory you can:
- **Pinpoint a failure:** Open `graph.json` in `z-kit` / Mermaid / CLI to see which turns shared a warm session or forked, and read the exact `prompt.md` + `raw_output.txt` of the failing turn.
- **Regression-test a production failure (`.overlay_script`):** Feed `runs/<prod-id>/` into `TapeDriver(ScriptDriver)`, override only the broken step, and run in 5ms for `$0`.
- **Iterate live on a downstream prompt (KISS `.branch_live`):** Edit `critique_prompt` and run `TapeDriver(LiveDriver)` against `runs/<prod-id>/`. Upstream turns (`research`, `fix`, `self-check`) match hashes and replay for `$0` (`source = .tape`); `critics` detects the changed `prompt_sha256`, prints one stderr handoff note, and runs live (`source = .live`) — **zero `git` shell-outs or working-tree policing**:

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

### 2.4 Proving Workflows & Observed Graph Completeness (Compiled Examples + `-ffuzz -fllvm` Coverage)

Beyond `zig test`, we prove workflows using **real compiled example executables** (`zig build-exe`) driven against fixture tapes in `TapeDriver(.strict)` mode (e.g., `./sprint_example --tape fixtures/happy`, `--tape fixtures/fix_loop`, `--tape fixtures/quorum_cancel`):

- **End-to-end binary proof:** Exercises real CLI wiring, role bindings, `Run` recording, `ShapeGraph` output, and every workflow branch in the actual executable — forcing alternate branches cheaply by cloning/overriding a recorded transcript at a branch point.
- **Pure-Zig machine-code coverage (`cov.zig`, ~60–80 LOC, gated behind `-Dcoverage`):** Zig `0.17.1` does not emit Clang/rustc `__llvm_covmap`/`profraw` sections, so we avoid `kcov`, `llvm-cov`, and `link_libc` completely by reusing Zig's native LLVM `SanitizerCoverage` instrumentation (matching Zig `0.17.1`'s `fuzzer.zig` and `std.debug.Coverage`):
  1. Compile the example binary with **`-ffuzz -fllvm`** (passing `-fllvm` explicitly so Debug builds on `x86_64-linux` use LLVM rather than the self-hosted backend).
  2. Export the four tiny SanitizerCoverage stubs gated behind `-Dcoverage`: `export threadlocal var __sancov_lowest_stack: usize = 0;` and no-op `export fn`s for `__sanitizer_cov_trace_pc_indir`, `__sanitizer_cov_8bit_counters_init`, and `__sanitizer_cov_pcs_init`.
  3. At process exit, read the linker-delimited 1:1 sections (on ELF/Linux: `__start___sancov_cntrs..__stop___sancov_cntrs` and `__start___sancov_pcs1..__stop___sancov_pcs1`; on Mach-O/macOS: `\x01section$start$__DATA$__sancov_cntrs..` / `__sancov_pcs1`), unslide PCs via `std.debug.getSelfDebugInfo().getModuleSlide(io, addr)` (ignoring LLVM's `addr == 1` placeholders), and resolve `(file, line)` via `std.debug.Coverage`.
  4. **Bitwise-OR merging across runs:** Because the unslid PC table is identical across invocations of the same binary, merging coverage across `N` `--tape` runs is a single bitwise-OR of the `[]u8` counter array into `cov.bin`, filtered and aggregated to **workflow-file line coverage** (avoiding false noise from `try` `OutOfMemory` error-return edges while catching every unhit `if`/`else`/`while`/`for`/`switch`/`break` body).
- **Completeness & complexity gate (~120 LOC combined):** Pairing the `run.jsonl` → `graph.json` observed transition union (normalizing ordinals and emitting directed edges `A → B` between adjacent workflow operations tagged by scenario) with the `-ffuzz` line-coverage gate proves no hidden workflow branch was omitted from `graph.json` and reports:
  ```text
  workflow.zig: 100% lines covered across N scenarios -> graph.json (V nodes, E edges)
  ```
  The scenario count `N` serves as an honest cyclomatic-complexity proxy discouraging unnecessary branching. *(Honest caveat: line/basic-block coverage proves every node and every `if`/`else` arm ran, though two independent sequential `if`s with no workflow step between them do not force all 4 cross-product combinations — by design, every emitted edge stays grounded in a real run with zero combinatorial solver.)*

---

## 3. Core & Layered Primitives Blueprint

**Philosophy ("No Wrappers"):** Provide crisp, composable primitives — never opaque tactic wrappers like `BakeOff()` or `CritiqueLoop()`.

### 3.1 Essential Core Primitives (Day 1)

1. **`Run` + `Scope` Tree & Automatic Cleanup (`scope.zig`):**
   - `Run` opens `<project>/runs/<run-id>/` (separating `project` run logs from `workdir` where agents/commands operate), binds the `RoleBinding` map, runs the workflow body, and aggregates close/recording errors without masking the workflow's real verdict.
   - `scope.child("name")` creates a deterministic hierarchical key with auto-incrementing ordinals (`root/fix.1`, `root/fix.2`, `root/critics.1/0`).
   - **Scope-owned automatic cleanup (`scope.deinit()`):** Closes children first → adopted sessions (bounded 10s timeout under `io.swapCancelProtection(.blocked)`; lazy sessions that never ran Turn 1 skip native close; close errors aggregate without masking body errors) → adopted services in LIFO reverse order.
   - **Reachability invariant:** A session created in an outer scope is valid in that scope and any descendant scope (`coder.generate(..., &lap, ...)`), and rejected outside its owner's subtree or after owner exit.
2. **Lexical Context (`set`, `setJson`, `check`) + Byte-Budget Spillover (`spill.zig`):**
   - **Single-write-per-scope + nearest-wins shadowing:** Setting the same key twice in one scope fails immediately; revision happens by shadowing in a child scope.
   - **Automatic prompt delivery:** `generate` walks parent pointers (nearest wins per key, rendered outermost-first as `## <key>\n\n<string or compact Codec JSON>`) and appends `prompt ++ "\n\n" ++ context` (nothing appended if empty).
   - **Per-turn context shaping:** `GenerateOpts.context_keys = &.{ ... }` filters visible keys so long workflows never drown a turn in unrelated keys; optional `GenerateOpts.context_template` supports custom key formatting when needed.
   - **Two-tier byte-budget spillover (zero BPE tokenizer):** Single entry > **32 KiB** or aggregate context > **96 KiB** spills atomically to `<run_dir>/artifacts/values/<scope>/<key>.{txt,json}` (content-addressed dedup) with bounded head/tail excerpt + `Complete value: <path>`. Remote Rex turns automatically push unpushed artifact hashes via `rex cp` and rewrite `<path>` to the remote path (explicit `task_files` attachment handles non-spilled binary/input files).
3. **Cognitive `Role`s & `RoleBinding` (`roles.zig`):**
   - Roles are open `[]const u8` strings with recommended shared constants (`roles.sprint_planning`, `roles.architectural_critique`, `roles.qa_orchestration`, `roles.code_review`, `roles.code_research`, `roles.coding`, `roles.devops`, etc.).
   - Bound at run startup to `RoleBinding{ route, model, effort, host, access }` — workflows stay 100% provider- and host-agnostic.
4. **Explicit, Lazy, Scope-Owned `Session`, `fork`, `generate` & `steer`:**
   - `scope.session(role, opts)` returns a lazy `*Session` adopted by `scope` (native session opens on Turn 1; free if never called).
   - `session.fork(&child_scope, name)` clones conversation history on the parent's binding and is adopted by `child_scope` (free lazy handle if parent never ran Turn 1).
   - `session.generate(Out, &active_scope, alloc, prompt, opts)` supports **first-class `orch.Text`** (prose, no schema — >60% of real turns) AND **typed `Codec(T)` structs** (decoded via `Codec(T).decodeWithWorkspace` + scratch `ExpandableWorkspace` whenever `!C.Workspace.is_fixed`, per [root.zig](../src/root.zig) and [meta.zig](../src/meta.zig)). Prompts live right at the call site (inline literal, file-local `const`, or `@embedFile` — all `[]const u8`).
   - **Bounded automatic invalid-output self-repair:** When a typed turn fails `Codec(T)` validation, `generate` automatically re-asks the *same* session up to `max_validation_attempts = 3` (configurable to `1` in tests) with `codec.Diagnostic` (`"Your previous answer was invalid and was discarded: <reason at path>. Answer again, correctly."`). `DeliveryUncertain` halts immediately without silent retry.
   - `session.steer(msg) !bool` injects a mid-turn steer returning whether it landed.
5. **Deterministic Commands (`cmd` & `check`):**
   - `scope.cmd(alloc, name, argv, opts)` captures `{ exit_code, stdout, stderr }` to step log files (`pgid = 0` + `PR_SET_PDEATHSIG` locally; `>stdout.log 2>stderr.log` over Rex). **Nonzero exit is NOT an error** (only spawn/cancel/IO failure returns error).
   - `scope.check(key, argv, opts)` (~20 LOC on top of `cmd` + `setJson`) runs the command and stores structured `CheckResult{ command, args, workdir, exit_code, stdout, stderr }` directly into scope context as deterministic evidence for subsequent turns and planners.
6. **Structured Concurrency (`Group` + `fanOut` + Scoped `for`):**
   - **`Group` (`group.zig`):** Heterogeneous named child scopes (`research.1/backend.1`, `research.1/frontend.1`) on `std.Io.Group`; first error cancels siblings; `wait()` joins all workers before returning.
   - **`fanOut` (`fan_out.zig`):** Homogeneous collection over `std.Io.Group` + bounded `std.Io.Queue` with slot-refilling `concurrency` and synchronous `.until` predicate; on match, stops dispatch, cancels local and remote work, drains and frees late arenas, and joins all workers (Promise 3).
   - **Scoped iteration:** Plain Zig `for (items) |item| { var s = try scope.child("item"); defer s.deinit(); ... }` gives clean lexical isolation, automatic per-item cleanup, and native Zig `try` error propagation.

### 3.2 Clean Layered Primitives (Composable on Top of Core — Zero Core Coupling)

| Layered Module | Est. LOC | Design (Zero Coupling into Core) |
| --- | ---: | --- |
| **`PromiseLoop`** (`promise_loop.zig`) | ~150–200 | Built purely on `Scope` + `planner.generate(Plan)` (`Plan{ tasks: []const Task, next: ?u32 }`) + `backlog.md` + **`task_scope.localText()`**. Each lap asks the planner to revise the backlog and pick `next` (or `null` to end dispatch), yields a fresh `task_scope` pre-populated with `"task"`, and feeds *only* `task_scope.localText()` (what the body `set`/`setJson`/`check`'d) back to the planner as `"Previous task record"` without polluting the outer scope. Separates dispatch end from workflow-owned goal validation. |
| **`Service`** (`service.zig`) | ~120–180 | Scope-owned foreground process group (`pgid = 0`), optional atomic `$ENV_FILE` readiness publication (for ephemeral ports like `DATABASE_URL`/`WEB_URL`), unexpected-exit watcher (even exit 0!) cancelling the owning scope, and LIFO `SIGTERM → SIGKILL` teardown inside `scope.deinit()` under `io.swapCancelProtection(.blocked)`. |
| **Pluggable Supervision** (`supervise.zig`) | ~100–150 | Turn-event observer (`TurnEvent` stream) + user-supplied `Screener` callback + `session.steer(msg)` — **zero Jev / `TYPESAFE_API_KEY` hardcoding**. Advisory only; always cancelled and joined when the worker turn exits. |

### 3.3 Comptime Duck-Typed 6-Operation `Driver` (`driver.zig`, `record.zig`, `script.zig`, `tape.zig`)

`Scope(comptime Driver: type)` uses **comptime duck typing** with **zero `VTable` and zero `*anyopaque`**:

```zig
// Comptime duck-typed 6-operation Driver contract (zero VTable, zero *anyopaque):
//   pub fn sessionStart(self: *Self, io: std.Io, alloc: Allocator, req: SessionStartReq) !SessionHandle
//   pub fn sessionFork(self: *Self, io: std.Io, alloc: Allocator, parent: *const SessionHandle, name: []const u8) !SessionHandle
//   pub fn sessionSteer(self: *Self, io: std.Io, handle: *SessionHandle, msg: []const u8) !bool
//   pub fn sessionClose(self: *Self, io: std.Io, handle: *SessionHandle) CloseOutcome
//   pub fn turn(self: *Self, comptime Out: type, io: std.Io, result_alloc: Allocator, handle: *SessionHandle, req: TurnRequest) TurnOutcome(Out)
//   pub fn cmd(self: *Self, io: std.Io, result_alloc: Allocator, req: CmdRequest) CmdOutcome

pub const Text = struct { text: []const u8 }; // first-class prose output (no JSON schema)

pub fn TurnOk(comptime Out: type) type {
    return struct {
        value: Out,                       // orch.Text or typed Codec(Out) decoded into result_alloc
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

- **Memory & `Codec(T)` rules:** For typed `Out != Text`, `LiveDriver` and `TapeDriver` decode into caller-owned `result_alloc` via **`Codec(Out).decodeWithWorkspace(result_alloc, &ws, raw_json, &diag)`** (scratch `ExpandableWorkspace` whenever `!C.Workspace.is_fixed`). **On `.ok`, raw provider bytes are discarded immediately** with the per-turn scratch arena; only `.invalid_output` retains `raw_output` + `codec.Diagnostic`.
- **`RecordDriver(comptime Inner: type)`:** Records `session_start`, `session_fork`, `session_steer`, `session_close`, write-ahead `intent` (flushed before dispatch under `std.Io.Mutex`), `settled`, and `warning` into `run.jsonl`; writes `prompt.md`, `context.json`, canonical `response.json` via **`Codec(Out).encodeWithOptions(writer, ok.value, .{ .validate_utf8 = false })`** for already-validated live typed outputs (default `validate_utf8 = true` for `ScriptDriver`; `response.md` for `orch.Text`), `raw_output.txt` on `.invalid_output`, `stdout.log`/`stderr.log` for `cmd`/`check`, and throttled OSC 7501 `program_status`.
- **`ScriptDriver` (`script.zig` — test/rehearsal-only, evaporates from release builds):** Protected by `std.Io.Mutex` (**always releasing `self.mutex` before waiting on any gate or cancel wait**). Matches deterministically by (1) exact `step_path` or `scope_path`, (2) `(session_name, turn_index)` or predicate (`.fan_out_index`, `.role`, `.prompt_contains`, `.context_contains`), (3) safe default (failing with `error.AmbiguousConcurrentScript` if multiple distinct sequential entries are hit concurrently inside `Group` or `fanOut`).
- **`TapeDriver(comptime Fallback: type)` (`tape.zig`):** Indexes prior `run.jsonl` by `step_path` (order-independent under `Group`/`fanOut`), normalizes `<run_dir>` → `$RUN_DIR` in `prompt_sha256`, hashes `argv + rel_workdir` into `input_sha256` for `cmd`/`check`, decodes through current `Codec(Out).decodeWithWorkspace` (`error.TapeSchemaMismatch`), preserves `DeliveryUncertain`, and supports `.strict`, `.overlay_script`, and **KISS `.branch_live`** (mutex-guarded `branched` with independent sibling checks inside concurrent `Group`/`fanOut` before latching at the join; one-line stderr handoff note; **zero `git` checks**; mid-session branch continues recorded `--session <id>` or returns `error.TapeSessionUnavailable`).

### 3.4 Unified Run Directory (`runs/<run-id>/`) & `Codec(T)` / `z-kit` Schemas

```text
runs/<run-id>/
  run.json                                # RunManifest
  run.jsonl                               # Write-ahead session_*, intent, settled and warning NDJSON events
  graph.json                              # Projected ShapeGraph (single run or merged rehearsals)
  artifacts/values/<scope>/<key>.{txt,json} # Content-addressed spilled scope values & large logs
  steps/
    0001-root__fix.1__turn_1/
      prompt.md                           # Literal rendered prompt bytes sent to the agent
      context.json                        # Manifest of visible scope keys & spilled paths
      response.md                         # Prose output (if Out == orch.Text)
      response.json                       # Canonical Codec(Out) JSON (if typed & ok)
      raw_output.txt                      # Unchanged raw output (if outcome == invalid_output)
      meta.json                           # Full StepEvent snapshot
    0002-root__fix.1__check_1/
      stdout.log
      stderr.log
      meta.json
```

All schemas use plain structs + exhaustive enums (honoring [meta.zig](../src/meta.zig) struct-only union payloads) and `pub const json_schema = .{ .require_nullable_fields = false };` so [encode.zig](../src/encode.zig) omits null optional keys, matching `z-kit`'s `key?: T` wire contract. Timestamps are RFC 3339 `[]const u8`; integer counts/durations use `u32`/`i32` (JS safe integer bounds).

```zig
pub const HostTarget = struct {
    kind: enum { local, rex, dynamic } = .local,
    name: ?[]const u8 = null,
    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const Access = enum { full, workspace, read_only };
pub const StepSource = enum { live, script, tape };
pub const StepKind = enum { turn, cmd, check, service };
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
    event: enum { session_start, session_fork, session_steer, session_close, intent, settled, warning },
    ts: []const u8,
    run_id: []const u8,
    parent_run_id: ?[]const u8 = null,
    step_path: ?[]const u8 = null,        // e.g. "root/fix.1#turn:1"; omitted on run-level warnings
    scope_path: ?[]const u8 = null,       // e.g. "root/fix.1"
    label: ?[]const u8 = null,            // cmd/check/service name or optional turn label
    kind: ?StepKind = null,
    source: ?StepSource = null,
    host: ?HostTarget = null,
    role: ?[]const u8 = null,
    access: ?Access = null,
    session_name: ?[]const u8 = null,     // e.g. "coder", "self-check"
    session_id: ?[]const u8 = null,
    fork_from: ?[]const u8 = null,
    is_prose: ?bool = null,               // true when Out == orch.Text
    attempt: ?u32 = null,                 // 1..max_validation_attempts during self-repair
    input_sha256: ?[]const u8 = null,     // turn: scope context digest; cmd/check: argv + rel_workdir
    prompt_sha256: ?[]const u8 = null,    // prompt.md with <run_dir> normalized to $RUN_DIR
    out_schema_sha256: ?[]const u8 = null,
    rex_label: ?[]const u8 = null,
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
    session_name: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    fork_from: ?[]const u8 = null,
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
    id: []const u8,                 // normalized: "root/critics.*/turn" or "root/fix.*/check:unit tests"
    scope_template: []const u8,     // "root/critics.*"
    label: []const u8,
    kind: StepKind,
    host: HostTarget,
    role: ?[]const u8 = null,
    access: ?Access = null,
    session_name: ?[]const u8 = null,
    fork_from: ?[]const u8 = null,
    observed_count: u32,
    sources: []const StepSource,
    instances: []const StepInstance,
    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const ShapeEdge = struct {
    from: []const u8,
    to: []const u8,
    kind: enum { seq, group, fan_out, loop_back, branch },
    count: u32,
    scenarios: []const []const u8,
    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const ShapeGraph = struct {
    format_version: u16 = 1,
    workflow: []const u8,
    source_runs: []const []const u8,
    nodes: []const ShapeNode,
    edges: []const ShapeEdge,
    pub const json_schema = .{ .require_nullable_fields = false };
};
```

---

## 4. Rex Rev 41 Remote Execution (`workflow/rex.zig`)

`agent` core keeps **zero Rex dependency** (only a ~30–50 LOC OSC 7501 `REX_BLOCK` seam). Optional `workflow/rex.zig` shells out to the `rex` CLI (`1.0.2-preview.3`, API rev 41, strict `additionalProperties: false`):

1. **Explicit host targeting & session preflight:** Always pass `-S HOST` explicitly (never rely on `REX_SERVER`, which silently falls back to local; check exit code `4` and `host_id`). Bootstrap Linux+systemd hosts with `rex server install --yes ssh://HOST` (`loginctl enable-linger`). Ensure one shared zero-window headless `orch` session (`session.create` without `initial_windows`) exists on `HOST` *before* calling `rex cp` (which requires an existing session and fails under `--no-fs`), staying well under `--max-sessions 64`.
2. **Exact `session.new_block` schema:** `rex block new` has no flags in Preview rev 41, so spawn detached blocks via `rex -S HOST api call session.new_block` with `{ session_id, flavor: "com.superlogical.terminal.shell", idempotency_key, label: "<run-id>:<step-path>", options: { shell: "none", command: [...], cwd: "<verified-dir>", exit: { on_completion: false } } }`. There is **no `placement` field**, keep-open is **`exit.on_completion: false`** (never `close.on_completion`), and argv is **`command`** (never `argv`). Always validate/create remote `workdir` and `<remote_run_dir>` explicitly because Rex's `cwd` silently falls back to `$HOME`.
3. **Remote session lifecycle & file-harvest contract (never parse PTY output):** Rex terminal blocks wrap children in a PTY (merged stdout/stderr, CRLF translation, 64 MiB scrollback cap).
   - `sessionStart` creates the lazy local handle with zero remote round-trip.
   - **Turn 1** runs `agent --role ... --access ... --prompt-file <p> [--output-schema <s>] --result-file <r>` in a detached Rex block and records the returned remote `session_id` on the handle.
   - **Turn 2+** on that handle passes our unified `--session <id>` CLI flag (`agent --session <id> --prompt-file <p> [--output-schema <s>] --result-file <r>`), preserving remote conversation state & prompt cache.
   - **`sessionSteer`** invokes `agent --session <id> --steer "<msg>"` (which interrupts via `steer.sock` or falls cleanly into `<session_dir>/queue/` if late).
   - **`sessionFork`** passes `--fork <id>` (recording the new child `session_id`; free lazy handle if parent never ran Turn 1).
   - **`sessionClose`** runs `agent --close <id>` in a detached Rex block under `io.swapCancelProtection(.blocked)` with a bounded 10s timeout (no-op if Turn 1 never ran).
   - Harvest `<r>` via `rex cp`, decode locally with `Codec(Out).decodeWithWorkspace` (or read prose for `orch.Text`), and call `block.close` (reclaiming `--max-blocks 1024`). Remote `cmd`/`check` steps redirect `>stdout.log 2>stderr.log` and harvest via `rex cp`.
4. **>60s reconnect, bounded-grace cancel & `gc`:** `rex events` disconnects slow consumers at **8 MiB** and client state expires after **60s** (`connection_state: "lost"`), while detached worker blocks survive. On disconnect/EOF, reconnect with backoff, match blocks in **`session.list_blocks`** by deterministic `label` (`<run-id>:<step-path>`) before ever retrying `session.new_block` (preventing double-spawn despite undocumented `idempotency_key` TTL), inspect `last_exit` via **`com.superlogical.terminal.process`**, harvest via `rex cp`, and call `block.close`. On cancel, send `ctrl+c` under `io.swapCancelProtection(.blocked)`, wait a **5s grace window** for `terminal.child_exited` so remote `agent` runs `Session.close`, then call `block.close` with a **10s unreachable timeout** (logging `warning_code = "orphan_block"` so Promise 3 never hangs). Provide `gc` to sweep dead-run blocks. *(Honest boundary: orchestrator host reboot stops an in-flight workflow; worker host reboot surfaces `DeliveryUncertain` and never auto-retries mutating steps.)*
5. **Secrets & trust boundary:** Never pass secrets via Rex `--env`, `options.env` or CLI argv (persisted plaintext in `0600` snapshots). Require host-local CLI logins, `~/.agent/config.json` or `0600` key files (noting `shell: "none"` skips `~/.zshrc`/`~/.bashrc` for embedded Pi). Rex uses transport-only OS-user trust — never `--allow-anonymous`; strictly single-user / trusted dev-fleet.

---

## 5. Module Map, Honest LOC Budget & Track A / Track B Split

| Tier & Subsystem | Files (`zig/src/workflow/`) | Est. Non-Test Zig LOC |
| --- | --- | ---: |
| **Core — Scope, context, spillover & roles** | `scope.zig`, `spill.zig`, `roles.zig` | ~620–780 |
| **Core — Concurrency & commands** | `group.zig`, `fan_out.zig`, `cmd.zig` (`cmd` + `check`) | ~520–670 |
| **Core — Comptime 6-op `Driver` stack** | `driver.zig`, `record.zig`, `tape.zig`, test-only `script.zig` | ~560–720 |
| **Core — Shape projector & emitters** | `shape.zig` (`graph.json`, Mermaid, ASCII) | ~220–300 |
| **Core — Pure-Zig `-Dcoverage` gate** | `cov.zig` (`-ffuzz -fllvm` sancov counters, `cov.bin` OR-merge, line coverage) | ~60–80 |
| **Core — Optional Rex adapter & CLI glue** | `rex.zig`, workflow CLI glue | ~610–810 |
| **Core Subtotal** | **Pure Zig `0.17.1`, zero `link_libc`, zero AST/UI/daemon bloat** | **~2,590–3,360** |
| **Layered — Adaptive `PromiseLoop`** | `promise_loop.zig` (`Scope` + `Plan` + `backlog.md` + `localText()`) | ~150–200 |
| **Layered — Scope-owned `Service`** | `service.zig` (`PGID`, `$ENV_FILE`, exit watcher, LIFO teardown) | ~120–180 |
| **Layered — Pluggable supervision** | `supervise.zig` (turn-event observer + screener + `session.steer`) | ~100–150 |
| **Total (Core + Layered)** | **~3.7–4.9% of Gimbal's 79,600 hand-prod LOC** | **~2,960–3,890** |

**Zero-throwaway Parallel Track A + Track B split:**
- **Track A (Core Harness):** Pure-Zig `config.zig`, `store.zig` (`owner.lock` `O_CLOEXEC`, `session.json`, `events.jsonl`, `steer.sock`, `queue/`), unified `--session`/`--steer` + `--fork`/`--close` + `--prompt-file`/`--output-schema`/`--result-file` CLI, pure-Zig `transport/` (`proc.zig`, `http_sse.zig`, `ws_unix.zig`), `session.zig`, 5 routes and embedded Pi.
- **Track B (Parallel right now — zero throwaway Rust-CLI bridge):** Build and unit-test `workflow/{scope,spill,roles,group,fan_out,cmd,driver,record,script,tape,shape,cov}.zig` (and layered `promise_loop`/`service`/`supervise`) immediately against `Codec(T)` + `std.Io` (unblocking `$0` rehearsals, `-Dcoverage` completeness proofs, and Z-Boy `graph.json` fixtures right away), then wire `LiveDriver`, `workflow/rex.zig` and the compiled sprint planner straight onto Track A's native Zig `session.zig` and Zig `agent` CLI once Track A's first route (`codex-cli`) lands.
