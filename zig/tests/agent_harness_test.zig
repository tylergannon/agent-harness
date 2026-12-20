const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const agent = @import("agent");
const build_options = @import("build_options");

const AgentHarness = agent.AgentHarness;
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

test "agent_harness: store-free AgentHarness runs inline (sink = null) with zero ~/.agent dir" {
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
    try testing.expect(!harness.isClosed());
    try testing.expect(!harness.isUncertain());

    // Turn 1 (fresh, explicit .full access, sink = null).
    var rep1 = try harness.runTurn(io, gpa, .{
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
    var rep2 = try harness.runTurn(io, gpa, .{
        .prompt = "second warm turn",
        .access = .@"read-only",
    }, agent.NoopEventSink{});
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
    try testing.expect(harness.isClosed());
}

test "agent_harness: live inline EventSink delivery observes canonical events in order" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    var harness = try sb.initHarness(gpa);
    defer harness.deinit();

    const Collector = struct {
        saw_bound: bool = false,
        saw_started: bool = false,
        saw_text: bool = false,
        saw_ended: bool = false,
        bound_len: usize = 0,
        text_matches: bool = false,
        tokens_ok: bool = false,

        pub fn onEvent(self: *@This(), ev: Event) void {
            switch (ev) {
                .session_bound => |sb_ev| {
                    self.saw_bound = true;
                    self.bound_len = sb_ev.native_id.len;
                },
                .step_started => self.saw_started = true,
                .text_delta => |td| {
                    self.saw_text = true;
                    self.text_matches = std.mem.eql(u8, td.text, "answer 1") and td.final;
                },
                .step_ended => |se| {
                    self.saw_ended = true;
                    if (se.status == .completed) {
                        if (se.tokens) |t| {
                            self.tokens_ok = t.input == 6 and
                                t.cache.read == 4 and
                                t.output == 5 and
                                t.reasoning == 2;
                        }
                    }
                },
                else => {},
            }
        }
    };

    var sink: Collector = .{};
    var rep = try harness.runTurn(io, gpa, .{
        .prompt = "streamed turn",
        .access = .workspace,
    }, &sink);
    defer rep.deinit();

    try testing.expectEqual(agent.OutcomeKind.completed, rep.outcome.kind());
    try testing.expect(sink.saw_bound and sink.saw_started and sink.saw_text and sink.saw_ended);
    try testing.expectEqual(@as(usize, 36), sink.bound_len);
    try testing.expect(sink.text_matches);
    try testing.expect(sink.tokens_ok);
}

test "agent_harness: std.Io.Group.cancel cleanly cancels active unlimited-idle fake-codex turn promptly" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);
    try sb.writeCodexFile(io, gpa, "mode", "hang\n");

    var harness = try sb.initHarness(gpa);
    defer harness.deinit();

    var started_ev: std.Io.Event = .unset;
    var report_slot: ?agent.HarnessTurnReport = null;
    defer if (report_slot) |*r| r.deinit();

    const StartedNotifier = struct {
        io: std.Io,
        started: *std.Io.Event,

        pub fn onEvent(self: *@This(), ev: Event) void {
            if (ev == .step_started) {
                self.started.set(self.io);
            }
        }
    };

    const Worker = struct {
        fn run(
            h: *AgentHarness,
            w_io: std.Io,
            w_gpa: std.mem.Allocator,
            started: *std.Io.Event,
            out: *?agent.HarnessTurnReport,
        ) void {
            var notifier: StartedNotifier = .{ .io = w_io, .started = started };
            // Explicitly omit idle_timeout_ms so `proc.zig` runs with no inactivity limit.
            out.* = h.runTurn(w_io, w_gpa, .{
                .prompt = "hang until canceled",
                .access = .full,
                .idle_timeout_ms = null,
            }, &notifier) catch null;
        }
    };

    var group: std.Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, Worker.run, .{ &harness, io, gpa, &started_ev, &report_slot });

    // Wait until `step_started` proves fake-codex is actively executing and hanging.
    try started_ev.wait(io);

    const cancel_start = std.Io.Clock.awake.now(io);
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
    // Bounded graceful SIGINT teardown completes well under 1s.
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

    var rep = try harness.runTurn(io, gpa, .{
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

test "agent_harness: runTurn is refused after .uncertain and after close()" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    // 1. After an `.uncertain` turn, subsequent `runTurn` returns `error.SessionUncertain`.
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "mode", "crash-after-thread\n");

        var harness = try sb.initHarness(gpa);
        defer harness.deinit();

        var rep = try harness.runTurn(io, gpa, .{
            .prompt = "crash after thread",
            .access = .full,
        }, null);
        defer rep.deinit();
        try testing.expectEqual(agent.OutcomeKind.uncertain, rep.outcome.kind());
        try testing.expect(harness.isUncertain());

        try testing.expectError(error.SessionUncertain, harness.runTurn(io, gpa, .{
            .prompt = "should be refused",
            .access = .full,
        }, null));

        // Verify no second subprocess was spawned.
        const calls = try sb.readCodexFile(io, gpa, "calls");
        defer gpa.free(calls);
        try testing.expectEqual(@as(usize, 1), countLines(calls));
    }

    // 2. After `close()`, subsequent `runTurn` returns `error.SessionClosed`.
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);

        var harness = try sb.initHarness(gpa);
        defer harness.deinit();

        var c1 = try harness.close(io, .{});
        defer c1.deinit();
        try testing.expect(c1.release_confirmed);
        try testing.expect(c1.skipped_no_native_id);
        try testing.expect(harness.isClosed());

        try testing.expectError(error.SessionClosed, harness.runTurn(io, gpa, .{
            .prompt = "after close",
            .access = .full,
        }, null));
    }
}

test "agent_harness: pre-fork zero idle_timeout_ms returns definite .failed + .timed_out (NOT .uncertain)" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    var harness = try sb.initHarness(gpa);
    defer harness.deinit();

    var rep = try harness.runTurn(io, gpa, .{
        .prompt = "already expired",
        .access = .full,
        .idle_timeout_ms = 0,
    }, null);
    defer rep.deinit();

    try testing.expect(!rep.dispatch_attempted);
    try testing.expect(!rep.exec_confirmed);
    try testing.expect(!rep.accepted);
    try testing.expectEqual(agent.HarnessInterruption.timed_out, rep.interruption);
    try testing.expectEqual(agent.OutcomeKind.failed, rep.outcome.kind());

    // Harness was NOT marked uncertain, so a subsequent normal turn still succeeds!
    var ok_rep = try harness.runTurn(io, gpa, .{
        .prompt = "valid follow-up",
        .access = .full,
    }, null);
    defer ok_rep.deinit();
    try testing.expectEqual(agent.OutcomeKind.completed, ok_rep.outcome.kind());
    try testing.expectEqualStrings("answer 1", ok_rep.outcome.completed.output);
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

        var rep1 = try harness.runTurn(io, gpa, .{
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

test "agent_harness: sink returning false aborts turn and suppresses teardown stderr diagnostics" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);
    try sb.writeCodexFile(io, gpa, "mode", "stderr-flood\n");

    var harness = try sb.initHarness(gpa);
    defer harness.deinit();

    const AbortOnBoundSink = struct {
        events_seen: usize = 0,
        saw_after_abort: bool = false,
        aborted: bool = false,

        pub fn onEvent(self: *@This(), ev: Event) bool {
            if (self.aborted) {
                self.saw_after_abort = true;
                return false;
            }
            self.events_seen += 1;
            if (ev == .session_bound) {
                self.aborted = true;
                return false;
            }
            return true;
        }
    };

    var sink: AbortOnBoundSink = .{};
    var rep = try harness.runTurn(io, gpa, .{
        .prompt = "abort on session_bound",
        .access = .full,
    }, &sink);
    defer rep.deinit();

    try testing.expect(sink.aborted);
    try testing.expectEqual(@as(usize, 1), sink.events_seen);
    try testing.expect(!sink.saw_after_abort);
    try testing.expectEqual(agent.OutcomeKind.uncertain, rep.outcome.kind());
    try testing.expect(harness.isUncertain());
}
