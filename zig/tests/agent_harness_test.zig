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
