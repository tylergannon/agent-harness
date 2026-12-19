const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const agent = @import("agent");
const codec = @import("codec");
const build_options = @import("build_options");

const AgentHarness = agent.AgentHarness;
const EventStream = agent.EventStream;
const EventEnvelope = agent.EventEnvelope;
const Event = agent.Event;

const Sandbox = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    workdir: []u8,
    codex_home: []u8,
    parent_env: std.process.Environ.Map,

    fn init(gpa: std.mem.Allocator, io: std.Io) !Sandbox {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();

        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(root);

        const workdir = try std.fs.path.join(gpa, &.{ root, "work" });
        errdefer gpa.free(workdir);
        try std.Io.Dir.cwd().createDirPath(io, workdir);

        const codex_home = try std.fs.path.join(gpa, &.{ root, "codex_home" });
        errdefer gpa.free(codex_home);
        try std.Io.Dir.cwd().createDirPath(io, codex_home);

        var env = std.process.Environ.Map.init(gpa);
        errdefer env.deinit();
        try env.put("HOME", root);
        try env.put("PATH", "/usr/local/bin:/usr/bin:/bin");

        return .{
            .tmp = tmp,
            .root = root,
            .workdir = workdir,
            .codex_home = codex_home,
            .parent_env = env,
        };
    }

    fn deinit(self: *Sandbox, gpa: std.mem.Allocator) void {
        self.parent_env.deinit();
        gpa.free(self.codex_home);
        gpa.free(self.workdir);
        gpa.free(self.root);
        self.tmp.cleanup();
        self.* = undefined;
    }

    fn writeCodexFile(self: *const Sandbox, io: std.Io, gpa: std.mem.Allocator, name: []const u8, data: []const u8) !void {
        const path = try std.fs.path.join(gpa, &.{ self.codex_home, name });
        defer gpa.free(path);
        const f = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, data);
    }

    fn readCodexFile(self: *const Sandbox, io: std.Io, gpa: std.mem.Allocator, name: []const u8) ![]u8 {
        const path = try std.fs.path.join(gpa, &.{ self.codex_home, name });
        defer gpa.free(path);
        const f = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer f.close(io);
        var r = f.reader(io, &.{});
        return r.interface.allocRemaining(gpa, .limited(256 * 1024));
    }

    fn initHarness(self: *const Sandbox, gpa: std.mem.Allocator) !AgentHarness {
        return AgentHarness.initCodexExec(gpa, .{
            .program = build_options.fake_codex_bin,
            .workdir = self.workdir,
            .codex_home = self.codex_home,
            .model = "gpt-6.2-sol",
            .parent_env = &self.parent_env,
            .interrupt_grace_ms = 200,
            .canceled_drain_ms = 50,
        });
    }
};

fn countLines(bytes: []const u8) usize {
    var n: usize = 0;
    for (bytes) |b| if (b == '\n') {
        n += 1;
    };
    return n;
}

test "agent_harness: store-free AgentHarness runs inline (events = null) with zero ~/.agent dir" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    var harness = try sb.initHarness(gpa);
    defer harness.deinit();

    const caps = harness.capabilities();
    try testing.expect(caps.resume_session);
    try testing.expect(caps.output_schema);
    try testing.expect(!caps.fork);
    try testing.expect(!caps.steer);

    // Turn 1 (fresh, explicit .full access, events == null inline single-thread).
    var rep1 = try harness.runTurn(io, .{
        .prompt = "first store-free turn",
        .access = .full,
    }, null);
    defer rep1.deinit();

    try testing.expect(rep1.accepted);
    try testing.expect(rep1.dispatch_attempted);
    try testing.expect(rep1.exec_confirmed);
    try testing.expectEqual(agent.HarnessInterruption.none, rep1.interruption);
    try testing.expectEqual(agent.OutcomeKind.completed, rep1.outcome.kind());
    try testing.expectEqualStrings("answer 1", rep1.outcome.completed.output);
    try testing.expect(rep1.usage != null);
    const tid1 = rep1.continuation.nativeId().?;
    try testing.expectEqual(@as(usize, 36), tid1.len);

    // Zero `~/.agent` directory was created!
    const agent_dir = try std.fs.path.join(gpa, &.{ sb.root, ".agent" });
    defer gpa.free(agent_dir);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().openDir(io, agent_dir, .{}));

    // Turn 2 (warm resume reusing harness continuation, explicit .read-only access).
    var rep2 = try harness.runTurn(io, .{
        .prompt = "second warm turn",
        .access = .@"read-only",
    }, null);
    defer rep2.deinit();

    try testing.expectEqual(agent.OutcomeKind.completed, rep2.outcome.kind());
    try testing.expectEqualStrings("answer 2", rep2.outcome.completed.output);
    try testing.expectEqualStrings(tid1, rep2.continuation.nativeId().?);

    // Verify `--sandbox read-only` was passed on turn 2.
    const calls = try sb.readCodexFile(io, gpa, "calls");
    defer gpa.free(calls);
    try testing.expect(std.mem.indexOf(u8, calls, "--sandbox danger-full-access") != null);
    try testing.expect(std.mem.indexOf(u8, calls, "--sandbox read-only") != null);
    try testing.expect(std.mem.indexOf(u8, calls, "resume --") != null);

    // Close archives the rollout cleanly.
    var closed = try harness.close(io, .{});
    defer closed.deinit();
    try testing.expect(closed.release_confirmed);
}

test "agent_harness: live EventStream streaming (events != null) with concurrent drainer" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    var harness = try sb.initHarness(gpa);
    defer harness.deinit();

    var ring: [16]EventEnvelope = undefined;
    var stream = EventStream.init(gpa, &ring);
    defer stream.deinit(io);

    const Worker = struct {
        fn run(h: *AgentHarness, w_io: std.Io, s: *EventStream) !agent.HarnessTurnReport {
            defer s.close(w_io);
            return h.runTurn(w_io, .{
                .prompt = "streamed turn",
                .access = .workspace,
            }, s);
        }
    };

    var fut = try io.concurrent(Worker.run, .{ &harness, io, &stream });
    var joined = false;
    defer if (!joined) {
        stream.close(io);
        var discarded = fut.cancel(io) catch null;
        if (discarded) |*r| r.deinit();
    };

    var saw_bound = false;
    var saw_started = false;
    var saw_text = false;
    var saw_ended = false;

    while (stream.next(io)) |env_val| {
        var env = env_val;
        defer env.deinit(gpa);
        switch (env.event) {
            .session_bound => |sb_ev| {
                try testing.expectEqual(@as(usize, 36), sb_ev.native_id.len);
                saw_bound = true;
            },
            .step_started => saw_started = true,
            .text_delta => |td| {
                try testing.expectEqualStrings("answer 1", td.text);
                try testing.expect(td.final);
                saw_text = true;
            },
            .step_ended => |se| {
                try testing.expectEqual(agent.event_stream.StepStatus.completed, se.status);
                try testing.expect(se.tokens != null);
                try testing.expectEqual(@as(u64, 6), se.tokens.?.input);
                try testing.expectEqual(@as(u64, 4), se.tokens.?.cache.read);
                try testing.expectEqual(@as(u64, 5), se.tokens.?.output);
                try testing.expectEqual(@as(u64, 2), se.tokens.?.reasoning);
                saw_ended = true;
            },
            else => {},
        }
    } else |err| switch (err) {
        error.Closed => {},
        error.Canceled => return err,
    }

    joined = true;
    var rep = try fut.await(io);
    defer rep.deinit();

    try testing.expectEqual(agent.OutcomeKind.completed, rep.outcome.kind());
    try testing.expect(saw_bound and saw_started and saw_text and saw_ended);
    try testing.expectEqual(@as(u64, 0), stream.droppedCount());
}

test "agent_harness: runTurnTyped(T) covers .completed, wire .invalid_output (no retry), and codec.ResourceError" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    const Verdict = struct {
        ok: bool,
        summary: []const u8,
        score: u32,
    };

    // (a) Happy path `.completed`: decodes directly into caller's result_alloc; raw JSON freed on .ok.
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "answer", "{\"ok\":true,\"summary\":\"all green\",\"score\":99}\n");

        var harness = try sb.initHarness(gpa);
        defer harness.deinit();

        var result_arena = std.heap.ArenaAllocator.init(gpa);
        defer result_arena.deinit();

        var rep = try harness.runTurnTyped(Verdict, io, .{
            .prompt = "return verdict",
            .access = .@"read-only",
        }, result_arena.allocator(), null);
        defer rep.deinit();

        try testing.expectEqual(agent.OutcomeKind.completed, rep.outcome.kind());
        try testing.expect(rep.outcome.completed.value.ok);
        try testing.expectEqualStrings("all green", rep.outcome.completed.value.summary);
        try testing.expectEqual(@as(u32, 99), rep.outcome.completed.value.score);
        try testing.expect(rep.outcome.completed.usage != null);
    }

    // (b) Wire schema violation -> `.invalid_output` with diagnostic, NEVER auto-retries (`calls == 1`).
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "answer", "{\"ok\":true,\"summary\":\"missing score\"}\n");

        var harness = try sb.initHarness(gpa);
        defer harness.deinit();

        var result_arena = std.heap.ArenaAllocator.init(gpa);
        defer result_arena.deinit();

        var rep = try harness.runTurnTyped(Verdict, io, .{
            .prompt = "return bad verdict",
            .access = .@"read-only",
        }, result_arena.allocator(), null);
        defer rep.deinit();

        try testing.expectEqual(agent.OutcomeKind.invalid_output, rep.outcome.kind());
        try testing.expect(std.mem.indexOf(u8, rep.outcome.invalid_output.reason, "invalid typed output") != null);

        const calls = try sb.readCodexFile(io, gpa, "calls");
        defer gpa.free(calls);
        try testing.expectEqual(@as(usize, 1), countLines(calls));
    }

    // (c) `codec.ResourceError` (`error.OutOfMemory` on result_alloc) propagates directly without touching Diagnostic.
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "answer", "{\"ok\":true,\"summary\":\"needs alloc\",\"score\":7}\n");

        var harness = try sb.initHarness(gpa);
        defer harness.deinit();

        var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
        try testing.expectError(
            error.OutOfMemory,
            harness.runTurnTyped(Verdict, io, .{
                .prompt = "return verdict",
                .access = .@"read-only",
            }, failing.allocator(), null),
        );
    }

    // (d) `codec.ResourceError` (`error.DepthLimit`) propagates directly without touching Diagnostic.
    {
        const DeepNode = struct {
            children: []const @This() = &.{},
        };

        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);

        // Build > codec.max_depth nested JSON: {"children":[{"children":[...]}]}
        var deep_json: std.ArrayList(u8) = .empty;
        defer deep_json.deinit(gpa);
        const depth = codec.max_depth + 4;
        for (0..depth) |_| try deep_json.appendSlice(gpa, "{\"children\":[");
        for (0..depth) |_| try deep_json.appendSlice(gpa, "]}");
        try deep_json.append(gpa, '\n');
        try sb.writeCodexFile(io, gpa, "answer", deep_json.items);

        var harness = try sb.initHarness(gpa);
        defer harness.deinit();

        var result_arena = std.heap.ArenaAllocator.init(gpa);
        defer result_arena.deinit();

        try testing.expectError(
            error.DepthLimit,
            harness.runTurnTyped(DeepNode, io, .{
                .prompt = "return deep tree",
                .access = .@"read-only",
            }, result_arena.allocator(), null),
        );
    }
}

test "agent_harness: std.Io.Group.cancel cleanly cancels active unlimited-deadline fake-codex turn within ~50ms tick" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);
    try sb.writeCodexFile(io, gpa, "mode", "hang\n");

    var harness = try sb.initHarness(gpa);
    defer harness.deinit();

    var ring: [16]EventEnvelope = undefined;
    var stream = EventStream.init(gpa, &ring);
    defer stream.deinit(io);

    var report_slot: ?agent.HarnessTurnReport = null;
    defer if (report_slot) |*r| r.deinit();

    const Worker = struct {
        fn run(h: *AgentHarness, w_io: std.Io, s: *EventStream, out: *?agent.HarnessTurnReport) void {
            defer s.close(w_io);
            // Explicitly omit deadline and timeout_ms so `proc.zig` exercises `remainingTimeoutMs == -1`.
            out.* = h.runTurn(w_io, .{
                .prompt = "hang until canceled",
                .access = .full,
                .deadline = null,
                .timeout_ms = null,
            }, s) catch null;
        }
    };

    var group: std.Io.Group = .init;
    defer group.cancel(io);
    defer stream.close(io);
    try group.concurrent(io, Worker.run, .{ &harness, io, &stream, &report_slot });

    // Wait until `step_started` proves fake-codex is actively executing and hanging.
    while (stream.next(io)) |env_val| {
        var env = env_val;
        const is_started = env.event == .step_started;
        env.deinit(gpa);
        if (is_started) break;
    } else |_| {}

    const cancel_start = std.Io.Clock.awake.now(io);
    stream.close(io);
    group.cancel(io);
    const cancel_elapsed_ms = @divTrunc(
        std.Io.Clock.awake.now(io).nanoseconds - cancel_start.nanoseconds,
        std.time.ns_per_ms,
    );

    const rep = report_slot orelse return error.TestUnexpectedResult;
    try testing.expect(rep.dispatch_attempted);
    try testing.expect(rep.exec_confirmed);
    try testing.expect(rep.accepted);
    try testing.expectEqual(agent.HarnessInterruption.canceled, rep.interruption);
    try testing.expectEqual(agent.OutcomeKind.uncertain, rep.outcome.kind());
    try testing.expect(rep.outcome.uncertain.accepted);
    // Bounded 50 ms poll tick + graceful SIGINT teardown completes well under 1s.
    try testing.expect(cancel_elapsed_ms < 1_000);
}

test "agent_harness: close() after crash-before-thread (dispatch_attempted, thread_id == null) reports release_confirmed = false" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);
    try sb.writeCodexFile(io, gpa, "mode", "crash-before-thread\n");

    var harness = try sb.initHarness(gpa);
    defer harness.deinit();

    var rep = try harness.runTurn(io, .{
        .prompt = "crash before thread",
        .access = .full,
    }, null);
    defer rep.deinit();

    try testing.expect(rep.dispatch_attempted);
    try testing.expect(rep.continuation.nativeId() == null);
    try testing.expectEqual(agent.OutcomeKind.uncertain, rep.outcome.kind());

    var close_res = try harness.close(io, .{});
    defer close_res.deinit();
    try testing.expect(!close_res.release_confirmed);
    try testing.expect(close_res.skipped_no_native_id);
    try testing.expect(close_res.warning != null);
}

test "agent_harness: runTurn and runTurnTyped are refused after .uncertain and after close()" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    const Simple = struct { ok: bool };

    // 1. After an `.uncertain` turn, subsequent `runTurn` and `runTurnTyped` return `error.SessionUncertain`.
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "mode", "crash-after-thread\n");

        var harness = try sb.initHarness(gpa);
        defer harness.deinit();

        var rep = try harness.runTurn(io, .{
            .prompt = "crash after thread",
            .access = .full,
        }, null);
        defer rep.deinit();
        try testing.expectEqual(agent.OutcomeKind.uncertain, rep.outcome.kind());

        try testing.expectError(error.SessionUncertain, harness.runTurn(io, .{
            .prompt = "should be refused",
            .access = .full,
        }, null));

        var res_arena = std.heap.ArenaAllocator.init(gpa);
        defer res_arena.deinit();
        try testing.expectError(error.SessionUncertain, harness.runTurnTyped(Simple, io, .{
            .prompt = "typed should be refused",
            .access = .@"read-only",
        }, res_arena.allocator(), null));

        // Verify no second subprocess was spawned.
        const calls = try sb.readCodexFile(io, gpa, "calls");
        defer gpa.free(calls);
        try testing.expectEqual(@as(usize, 1), countLines(calls));
    }

    // 2. After `close()`, subsequent `runTurn` and `runTurnTyped` return `error.SessionClosed`.
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);

        var harness = try sb.initHarness(gpa);
        defer harness.deinit();

        var c1 = try harness.close(io, .{});
        defer c1.deinit();
        try testing.expect(c1.release_confirmed);
        try testing.expect(c1.skipped_no_native_id);

        try testing.expectError(error.SessionClosed, harness.runTurn(io, .{
            .prompt = "after close",
            .access = .full,
        }, null));

        var res_arena = std.heap.ArenaAllocator.init(gpa);
        defer res_arena.deinit();
        try testing.expectError(error.SessionClosed, harness.runTurnTyped(Simple, io, .{
            .prompt = "typed after close",
            .access = .@"read-only",
        }, res_arena.allocator(), null));
    }
}

test "agent_harness: pre-fork expired deadline returns definite .failed + .timed_out (NOT .uncertain)" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    var harness = try sb.initHarness(gpa);
    defer harness.deinit();

    const past = std.Io.Timestamp{
        .nanoseconds = std.Io.Clock.awake.now(io).nanoseconds - 10 * std.time.ns_per_ms,
    };

    var rep = try harness.runTurn(io, .{
        .prompt = "already expired",
        .access = .full,
        .deadline = past,
    }, null);
    defer rep.deinit();

    try testing.expect(!rep.dispatch_attempted);
    try testing.expect(!rep.exec_confirmed);
    try testing.expect(!rep.accepted);
    try testing.expectEqual(agent.HarnessInterruption.timed_out, rep.interruption);
    try testing.expectEqual(agent.OutcomeKind.failed, rep.outcome.kind());

    // Harness was NOT marked uncertain, so a subsequent normal turn still succeeds!
    var ok_rep = try harness.runTurn(io, .{
        .prompt = "valid follow-up",
        .access = .full,
    }, null);
    defer ok_rep.deinit();
    try testing.expectEqual(agent.OutcomeKind.completed, ok_rep.outcome.kind());
    try testing.expectEqualStrings("answer 1", ok_rep.outcome.completed.output);
}

test "agent_harness: runTurnTyped(T) live EventStream, non-completed outcomes, InvalidRequest, and WireDiagnostic" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    const Nested = struct {
        meta: struct {
            score: u32,
        },
        ok: bool,
    };

    // 1. Caller-supplied `req.output_schema != null` is rejected with `error.InvalidRequest`.
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);

        var harness = try sb.initHarness(gpa);
        defer harness.deinit();

        var res_arena = std.heap.ArenaAllocator.init(gpa);
        defer res_arena.deinit();
        try testing.expectError(error.InvalidRequest, harness.runTurnTyped(Nested, io, .{
            .prompt = "should fail",
            .access = .@"read-only",
            .output_schema = "{\"type\":\"object\"}",
        }, res_arena.allocator(), null));
    }

    // 2. Live EventStream streaming alongside `runTurnTyped(T)`.
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "answer", "{\"meta\":{\"score\":42},\"ok\":true}\n");

        var harness = try sb.initHarness(gpa);
        defer harness.deinit();

        var ring: [16]EventEnvelope = undefined;
        var stream = EventStream.init(gpa, &ring);
        defer stream.deinit(io);

        var res_arena = std.heap.ArenaAllocator.init(gpa);
        defer res_arena.deinit();

        const TypedWorker = struct {
            fn run(
                h: *AgentHarness,
                w_io: std.Io,
                alloc: std.mem.Allocator,
                s: *EventStream,
            ) agent.TypedTurnError!agent.TypedTurnReport(Nested) {
                defer s.close(w_io);
                return h.runTurnTyped(Nested, w_io, .{
                    .prompt = "streamed typed turn",
                    .access = .@"read-only",
                }, alloc, s);
            }
        };

        var fut = try io.concurrent(TypedWorker.run, .{ &harness, io, res_arena.allocator(), &stream });
        var joined = false;
        defer if (!joined) {
            stream.close(io);
            var discarded = fut.cancel(io) catch null;
            if (discarded) |*r| r.deinit();
        };

        var saw_bound = false;
        var saw_started = false;
        var saw_text = false;
        var saw_ended = false;
        while (stream.next(io)) |env_val| {
            var env = env_val;
            defer env.deinit(gpa);
            switch (env.event) {
                .session_bound => saw_bound = true,
                .step_started => saw_started = true,
                .text_delta => saw_text = true,
                .step_ended => saw_ended = true,
                else => {},
            }
        } else |err| switch (err) {
            error.Closed => {},
            error.Canceled => return err,
        }

        joined = true;
        var rep = try fut.await(io);
        defer rep.deinit();

        try testing.expectEqual(agent.OutcomeKind.completed, rep.outcome.kind());
        try testing.expect(rep.outcome.completed.value.ok);
        try testing.expectEqual(@as(u32, 42), rep.outcome.completed.value.meta.score);
        try testing.expect(saw_bound and saw_started and saw_text and saw_ended);
    }

    // 3. Structured `WireDiagnostic` (`reason`, `offset`, `path`) on nested wire rejection.
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);
        const bad_json = "{\"meta\":{\"score\":\"not-a-number\"},\"ok\":true}";
        try sb.writeCodexFile(io, gpa, "answer", bad_json ++ "\n");

        var harness = try sb.initHarness(gpa);
        defer harness.deinit();

        var res_arena = std.heap.ArenaAllocator.init(gpa);
        defer res_arena.deinit();

        var rep = try harness.runTurnTyped(Nested, io, .{
            .prompt = "return bad nested score",
            .access = .@"read-only",
        }, res_arena.allocator(), null);
        defer rep.deinit();

        try testing.expectEqual(agent.OutcomeKind.invalid_output, rep.outcome.kind());
        const inv = rep.outcome.invalid_output;
        const expected_offset = std.mem.indexOf(u8, bad_json, "\"not-a-number\"").?;
        try testing.expectEqual(codec.Reason.Syntax, inv.diagnostic.reason);
        try testing.expectEqual(expected_offset, inv.diagnostic.offset);
        try testing.expectEqualStrings("$.meta.score", inv.diagnostic.path);
        try testing.expect(std.mem.indexOf(u8, inv.reason, "$.meta.score") != null);
        try testing.expect(std.mem.indexOf(u8, inv.reason, "Syntax") != null);
    }

    // 4. Non-`.completed` outcomes: `.failed` (blank prompt) and `.uncertain` (`crash-after-thread`).
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);

        var harness = try sb.initHarness(gpa);
        defer harness.deinit();

        var res_arena = std.heap.ArenaAllocator.init(gpa);
        defer res_arena.deinit();

        var fail_rep = try harness.runTurnTyped(Nested, io, .{
            .prompt = "   ",
            .access = .@"read-only",
        }, res_arena.allocator(), null);
        defer fail_rep.deinit();
        try testing.expectEqual(agent.OutcomeKind.failed, fail_rep.outcome.kind());

        try sb.writeCodexFile(io, gpa, "mode", "crash-after-thread\n");
        var unc_rep = try harness.runTurnTyped(Nested, io, .{
            .prompt = "crash mid-turn",
            .access = .@"read-only",
        }, res_arena.allocator(), null);
        defer unc_rep.deinit();
        try testing.expectEqual(agent.OutcomeKind.uncertain, unc_rep.outcome.kind());
        try testing.expect(unc_rep.outcome.uncertain.accepted);
    }
}

test "agent_harness: runTurnTyped(T) frees raw JSON before returning (CountingAllocator)" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const base_gpa = testing.allocator;

    const CountingAllocator = struct {
        child: std.mem.Allocator,
        live_bytes: usize = 0,
        peak_bytes: usize = 0,

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{
                .ptr = self,
                .vtable = &.{
                    .alloc = alloc,
                    .resize = resize,
                    .remap = remap,
                    .free = free,
                },
            };
        }

        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const ptr = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
            self.live_bytes += len;
            if (self.live_bytes > self.peak_bytes) self.peak_bytes = self.live_bytes;
            return ptr;
        }

        fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
            if (new_len >= memory.len) {
                self.live_bytes += new_len - memory.len;
                if (self.live_bytes > self.peak_bytes) self.peak_bytes = self.live_bytes;
            } else {
                self.live_bytes -= memory.len - new_len;
            }
            return true;
        }

        fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const ptr = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
            if (new_len >= memory.len) {
                self.live_bytes += new_len - memory.len;
                if (self.live_bytes > self.peak_bytes) self.peak_bytes = self.live_bytes;
            } else {
                self.live_bytes -= memory.len - new_len;
            }
            return ptr;
        }

        fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.child.rawFree(memory, alignment, ret_addr);
            self.live_bytes -= memory.len;
        }
    };

    const Small = struct { ok: bool, score: u32 };

    var sb = try Sandbox.init(base_gpa, io);
    defer sb.deinit(base_gpa);

    // 48 KiB JSON answer (whitespace-padded valid JSON) so raw JSON allocation is unmistakable.
    const pad_len: usize = 48 * 1024;
    const big_answer = try base_gpa.alloc(u8, pad_len + 24);
    defer base_gpa.free(big_answer);
    @memset(big_answer[0..pad_len], ' ');
    @memcpy(big_answer[pad_len..], "{\"ok\":true,\"score\":77}\n\n");
    try sb.writeCodexFile(io, base_gpa, "answer", big_answer);

    var counter: CountingAllocator = .{ .child = base_gpa };
    const counting_gpa = counter.allocator();

    var harness = try sb.initHarness(counting_gpa);
    defer harness.deinit();

    const baseline_live = counter.live_bytes;
    var result_arena = std.heap.ArenaAllocator.init(base_gpa);
    defer result_arena.deinit();

    var rep = try harness.runTurnTyped(Small, io, .{
        .prompt = "padded json",
        .access = .@"read-only",
    }, result_arena.allocator(), null);
    defer rep.deinit();

    try testing.expectEqual(agent.OutcomeKind.completed, rep.outcome.kind());
    try testing.expect(rep.outcome.completed.value.ok);
    try testing.expectEqual(@as(u32, 77), rep.outcome.completed.value.score);

    // Peak allocations definitely held the 48 KiB raw JSON during the turn...
    try testing.expect(counter.peak_bytes >= baseline_live + pad_len);
    // ...and BEFORE `rep.deinit()` is even called, the 48 KiB raw JSON has already been freed!
    const retained_while_rep_alive = counter.live_bytes - baseline_live;
    try testing.expect(retained_while_rep_alive < 16 * 1024);
}

test "agent_harness: cloneContinuation survives turn mutation and deinit, and close() is idempotent on second call" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    var cloned_arena = std.heap.ArenaAllocator.init(gpa);
    defer cloned_arena.deinit();

    var cloned_cont: agent.Continuation = undefined;
    {
        var harness = try sb.initHarness(gpa);
        defer harness.deinit();

        var rep1 = try harness.runTurn(io, .{
            .prompt = "turn 1",
            .access = .full,
        }, null);
        defer rep1.deinit();
        try testing.expectEqual(agent.OutcomeKind.completed, rep1.outcome.kind());

        cloned_cont = try harness.cloneContinuation(cloned_arena.allocator());

        // First close archives rollout and increments calls count (2: turn 1 + archive).
        var c1 = try harness.close(io, .{});
        defer c1.deinit();
        try testing.expect(c1.release_confirmed);
        try testing.expect(!c1.already_archived);

        const calls_after_c1 = try sb.readCodexFile(io, gpa, "calls");
        defer gpa.free(calls_after_c1);
        const count_after_c1 = countLines(calls_after_c1);
        try testing.expectEqual(@as(usize, 2), count_after_c1);

        // Second close is an idempotent no-op (does NOT respawn fake-codex!).
        var c2 = try harness.close(io, .{});
        defer c2.deinit();
        try testing.expect(c2.release_confirmed);
        try testing.expect(c2.already_archived);
        try testing.expect(!c2.skipped_no_native_id);

        const calls_after_c2 = try sb.readCodexFile(io, gpa, "calls");
        defer gpa.free(calls_after_c2);
        try testing.expectEqual(count_after_c1, countLines(calls_after_c2));
    }

    // `cloned_cont` remains completely valid even after `harness.deinit()`!
    try testing.expectEqualStrings(sb.codex_home, cloned_cont.codex_exec.codex_home);
    try testing.expectEqual(@as(usize, 36), cloned_cont.nativeId().?.len);
    try testing.expect(cloned_cont.codex_exec.rollout_relpath != null);
}

test "agent_harness: stalled EventStream consumer cannot starve turn deadline (pushUntil)" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    var harness = try sb.initHarness(gpa);
    defer harness.deinit();

    // Capacity-2 ring with NO consumer draining it at all; fake-codex emits 4 JSONL lines
    // (thread.started, turn.started, item.completed, turn.completed), so line 3 hits full ring.
    var ring: [2]EventEnvelope = undefined;
    var stream = EventStream.init(gpa, &ring);
    defer stream.deinit(io);

    const start = std.Io.Clock.awake.now(io);
    var rep = try harness.runTurn(io, .{
        .prompt = "stalled consumer deadline test",
        .access = .full,
        .timeout_ms = 120,
    }, &stream);
    defer rep.deinit();
    const elapsed_ms = @divTrunc(
        std.Io.Clock.awake.now(io).nanoseconds - start.nanoseconds,
        std.time.ns_per_ms,
    );

    // Must respect the 120ms deadline cleanly instead of deadlocking forever!
    try testing.expect(elapsed_ms >= 90);
    try testing.expect(elapsed_ms < 1_500);
    try testing.expectEqual(agent.HarnessInterruption.timed_out, rep.interruption);
    try testing.expectEqual(agent.OutcomeKind.uncertain, rep.outcome.kind());
    try testing.expect(stream.droppedCount() >= 1);
}
