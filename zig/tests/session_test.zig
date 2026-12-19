//! Wave 3A: End-to-end `SessionStore` + `Session` integration tests against `fake-codex`.
//! Covers full lifecycle, preflight rejections, Owned-PULL `EventStream` & `EventEnvelope`
//! lifetime, lock contention, steering seam, pre-exec vs post-exec outcomes, crash/timeout/cancel
//! uncertainty, structured output & `invalid-answer`, `retained-output`/`retained-input`,
//! P0 failed-final-checkpoint safety, retryable `archive-fail`, `native_id == null` close,
//! deleted-workdir close, and strict env isolation with 0 memory leaks.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const agent = @import("agent");
const build_options = @import("build_options");

const Store = agent.SessionStore;
const Session = agent.Session;
const config = agent.config;
const store = agent.store;
const codex_cli = agent.codex_cli;
const proc = agent.proc;
const types = agent.types;
const event_stream = agent.event_stream;
const EventStream = agent.EventStream;
const EventEnvelope = agent.EventEnvelope;

// ============================================================================
// Test harness & helpers
// ============================================================================

const Sandbox = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    state_root: []u8,
    workdir: []u8,
    codex_home: []u8,
    parent_env: std.process.Environ.Map,

    fn init(gpa: std.mem.Allocator, io: std.Io) !Sandbox {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();

        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(root);

        const state_root = try std.fs.path.join(gpa, &.{ root, "state" });
        errdefer gpa.free(state_root);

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
        try env.put("LANG", "C.UTF-8");
        try env.put("TZ", "UTC");
        try env.put("PLANTED_SECRET", "must-never-reach-codex");
        try env.put("OPENAI_API_KEY", "sk-secret-test");
        try env.put("ANTHROPIC_API_KEY", "sk-ant-secret-test");

        return .{
            .tmp = tmp,
            .root = root,
            .state_root = state_root,
            .workdir = workdir,
            .codex_home = codex_home,
            .parent_env = env,
        };
    }

    fn deinit(self: *Sandbox, gpa: std.mem.Allocator) void {
        self.parent_env.deinit();
        gpa.free(self.codex_home);
        gpa.free(self.workdir);
        gpa.free(self.state_root);
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    fn makeStore(self: *const Sandbox, gpa: std.mem.Allocator) !Store {
        return Store.init(gpa, self.state_root, .{
            .program = build_options.fake_codex_bin,
            .codex_home = self.codex_home,
            .parent_env = &self.parent_env,
            .interrupt_grace_ms = 250,
            .post_exit_drain_ms = 250,
            .canceled_drain_ms = 100,
        });
    }

    fn writeCodexFile(self: *const Sandbox, io: std.Io, gpa: std.mem.Allocator, rel: []const u8, data: []const u8) !void {
        const path = try std.fs.path.join(gpa, &.{ self.codex_home, rel });
        defer gpa.free(path);
        if (std.fs.path.dirname(path)) |parent| {
            try std.Io.Dir.cwd().createDirPath(io, parent);
        }
        const f = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, data);
    }

    fn deleteCodexFile(self: *const Sandbox, io: std.Io, gpa: std.mem.Allocator, rel: []const u8) !void {
        const path = try std.fs.path.join(gpa, &.{ self.codex_home, rel });
        defer gpa.free(path);
        std.Io.Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }

    fn readCodexFile(self: *const Sandbox, io: std.Io, gpa: std.mem.Allocator, rel: []const u8) ![]u8 {
        const path = try std.fs.path.join(gpa, &.{ self.codex_home, rel });
        defer gpa.free(path);
        const f = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer f.close(io);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = f.readStreaming(io, &.{&buf}) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            if (n == 0) break;
            try out.appendSlice(gpa, buf[0..n]);
        }
        return try out.toOwnedSlice(gpa);
    }

    fn codexFileExists(self: *const Sandbox, io: std.Io, gpa: std.mem.Allocator, rel: []const u8) !bool {
        const path = try std.fs.path.join(gpa, &.{ self.codex_home, rel });
        defer gpa.free(path);
        std.Io.Dir.cwd().access(io, path, .{}) catch return false;
        return true;
    }

    fn sessionsDirExists(self: *const Sandbox, io: std.Io, gpa: std.mem.Allocator) !bool {
        const path = try std.fs.path.join(gpa, &.{ self.state_root, store.SESSIONS_SUBDIR });
        defer gpa.free(path);
        var d = std.Io.Dir.cwd().openDir(io, path, .{}) catch return false;
        d.close(io);
        return true;
    }

    fn killRetainedPidIfPresent(self: *const Sandbox, io: std.Io, gpa: std.mem.Allocator) void {
        if (builtin.os.tag != .linux) return;
        const raw = self.readCodexFile(io, gpa, "retained") catch return;
        defer gpa.free(raw);
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        const pid = std.fmt.parseInt(std.os.linux.pid_t, trimmed, 10) catch return;
        _ = std.os.linux.kill(pid, .KILL);
    }
};

fn resolveCodexSelection(
    gpa: std.mem.Allocator,
    access: types.Access,
    effort: ?[]const u8,
    harness_args: ?[]const u8,
) !config.Selection {
    return config.resolveSelection(gpa, .{
        .provider = .codex,
        .model = "sol",
        .access = access,
        .effort = effort,
        .harness_args = harness_args,
    }, .{}, .shell, null);
}

fn readDiskRecord(
    io: std.Io,
    gpa: std.mem.Allocator,
    session_dir_path: []const u8,
) !struct { arena: std.heap.ArenaAllocator, record: store.SessionRecord } {
    var dir = try std.Io.Dir.cwd().openDir(io, session_dir_path, .{ .iterate = true });
    defer dir.close(io);

    const raw = try dir.readFileAlloc(io, store.SESSION_JSON_NAME, gpa, .limited(store.MAX_SESSION_JSON_BYTES));
    defer gpa.free(raw);

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();

    var ws = store.SessionRecordCodec.Workspace.init(gpa);
    defer ws.deinit();

    const rec = try store.SessionRecordCodec.decodeWithWorkspace(arena.allocator(), &ws, raw, null);
    return .{ .arena = arena, .record = rec };
}

fn readDiskEvents(
    io: std.Io,
    gpa: std.mem.Allocator,
    session_dir_path: []const u8,
) !struct { arena: std.heap.ArenaAllocator, events: []store.EventRow } {
    var dir = try std.Io.Dir.cwd().openDir(io, session_dir_path, .{ .iterate = true });
    defer dir.close(io);

    const raw = try dir.readFileAlloc(io, store.EVENTS_JSONL_NAME, gpa, .limited(4 * 1024 * 1024));
    defer gpa.free(raw);

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const alloc = arena.allocator();

    var ws: store.EventRowCodec.Workspace = .{};

    var list: std.ArrayList(store.EventRow) = .empty;

    const trimmed = std.mem.trimEnd(u8, raw, "\n");
    if (trimmed.len > 0) {
        var it = std.mem.splitScalar(u8, trimmed, '\n');
        while (it.next()) |line| {
            const row = try store.EventRowCodec.decodeWithWorkspace(alloc, &ws, line, null);
            try list.append(alloc, row);
        }
    }

    return .{
        .arena = arena,
        .events = try list.toOwnedSlice(alloc),
    };
}

fn parseTraceLineArgv(arena: std.mem.Allocator, trace_jsonl: []const u8, line_index: usize) ![]const []const u8 {
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, trace_jsonl, "\n"), '\n');
    var idx: usize = 0;
    while (it.next()) |line| : (idx += 1) {
        if (idx == line_index) {
            const val = try codex_cli.parseBoundedJsonValue(arena, line, codex_cli.MAX_EVENT_BYTES);
            const argv_arr = val.object.get("argv").?.array;
            const out = try arena.alloc([]const u8, argv_arr.items.len);
            for (argv_arr.items, 0..) |item, i| {
                out[i] = item.string;
            }
            return out;
        }
    }
    return error.TestExpectedEqual;
}

fn argvContains(argv: []const []const u8, needle: []const u8) bool {
    for (argv) |a| {
        if (std.mem.eql(u8, a, needle)) return true;
    }
    return false;
}

fn countFilesWithPrefix(io: std.Io, dir_path: []const u8, prefix: []const u8) !usize {
    var d = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    var count: usize = 0;
    while (try it.next(io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, prefix)) count += 1;
    }
    return count;
}

fn countLines(bytes: []const u8) usize {
    var count: usize = 0;
    for (bytes) |b| {
        if (b == '\n') count += 1;
    }
    return count;
}

// ============================================================================
// 1. Declarations & public library re-exports
// ============================================================================

test "session: public declarations compile" {
    testing.refAllDecls(agent);
    testing.refAllDecls(agent.session);
}

// ============================================================================
// 2. Full lifecycle: start -> observe & dupe -> resume (plain & override) -> assertions -> close
// ============================================================================

test "session: full lifecycle start, EventStream envelope retention, per-turn access on resume, and close" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    var s = try sb.makeStore(gpa);
    defer s.deinit();

    var sel = try resolveCodexSelection(gpa, .full, "high", "--enable web_search");
    defer sel.deinit();

    // Capture owned EventEnvelopes from EventStream to prove retained envelopes survive turn teardown.
    var retained_envelopes: std.ArrayList(EventEnvelope) = .empty;
    defer {
        for (retained_envelopes.items) |*env| env.deinit(gpa);
        retained_envelopes.deinit(gpa);
    }

    // Turn 1: Start fresh session and run opening turn.
    var session_id: types.SessionId = undefined;
    var expected_native_id: []u8 = undefined;
    var has_expected_native_id = false;
    defer if (has_expected_native_id) gpa.free(expected_native_id);
    var session_dir_path: []u8 = undefined;
    defer gpa.free(session_dir_path);

    {
        var sess = try s.start(io, gpa, .{
            .selection = &sel,
            .workdir = sb.workdir,
        });
        defer sess.deinit(io);

        session_id = sess.sessionId();
        session_dir_path = try gpa.dupe(u8, sess.sessionDirPath());

        // Initial session state on disk before any turn.
        try testing.expectEqual(types.Lifecycle.open, sess.record().lifecycle);
        try testing.expectEqual(types.TurnState.idle, sess.record().state);
        try testing.expectEqual(@as(u64, 0), sess.record().turn_count);
        try testing.expect(sess.nativeId() == null);
        try testing.expect(!sess.isResumable());

        var ev_buf: [32]EventEnvelope = undefined;
        var stream = EventStream.init(gpa, &ev_buf);
        defer stream.deinit(io);

        const DrainTask = struct {
            fn run(
                task_io: std.Io,
                task_gpa: std.mem.Allocator,
                st: *EventStream,
                out: *std.ArrayList(EventEnvelope),
            ) !void {
                while (true) {
                    var env = st.next(task_io) catch |err| switch (err) {
                        error.Closed => break,
                        error.Canceled => return err,
                    };
                    errdefer env.deinit(task_gpa);
                    try out.append(task_gpa, env);
                }
            }
        };

        var drain_fut = try io.concurrent(DrainTask.run, .{ io, gpa, &stream, &retained_envelopes });

        var meta: agent.TurnMeta = .{};
        var report = sess.runTurn(io, gpa, .{
            .prompt = "first prompt",
            .access = .full,
            .events = &stream,
            .meta_out = &meta,
        }) catch |err| {
            _ = drain_fut.cancel(io) catch {};
            return err;
        };
        defer report.deinit();
        try drain_fut.await(io);

        try testing.expectEqual(@as(u64, 1), meta.turn_number);
        try testing.expect(meta.exec_confirmed);
        try testing.expectEqual(agent.HarnessInterruption.none, meta.interruption);
        try testing.expect(report.resumable);
        try testing.expect(report.native_id != null);
        expected_native_id = try gpa.dupe(u8, report.native_id.?);
        has_expected_native_id = true;

        switch (report.outcome) {
            .completed => |c| {
                try testing.expectEqualStrings("answer 1", c.output);
                try testing.expect(c.usage != null);
                const mu = c.usage.?.models.get("gpt-6.2-sol").?;
                try testing.expectEqual(@as(u64, 6), mu.tokens.input);
                try testing.expectEqual(@as(u64, 4), mu.tokens.cache.read);
                try testing.expectEqual(@as(u64, 5), mu.tokens.output);
                try testing.expectEqual(@as(u64, 2), mu.tokens.reasoning);
            },
            else => return error.TestUnexpectedResult,
        }
    }

    // Retained owned envelopes survive completely after `sess.deinit()` and `report.deinit()`.
    try testing.expectEqual(@as(usize, 4), retained_envelopes.items.len);
    try testing.expect(retained_envelopes.items[0].event == .session_bound);
    try testing.expectEqualStrings(expected_native_id, retained_envelopes.items[0].event.session_bound.native_id);
    try testing.expect(retained_envelopes.items[1].event == .step_started);
    try testing.expect(retained_envelopes.items[2].event == .text_delta);
    try testing.expect(retained_envelopes.items[3].event == .step_ended);

    // Verify durable `session.json` and `events.jsonl` on disk.
    {
        var disk = try readDiskRecord(io, gpa, session_dir_path);
        defer disk.arena.deinit();
        try testing.expectEqual(types.Lifecycle.open, disk.record.lifecycle);
        try testing.expectEqual(types.TurnState.idle, disk.record.state);
        try testing.expectEqual(@as(u64, 1), disk.record.turn_count);
        try testing.expectEqualStrings(expected_native_id, disk.record.native_id.?);
        try testing.expect(disk.record.rolloutRelpath() != null);
        try testing.expect(std.mem.indexOf(u8, disk.record.rolloutRelpath().?, "2026/12/09/rollout-") != null);

        var disk_ev = try readDiskEvents(io, gpa, session_dir_path);
        defer disk_ev.arena.deinit();
        try testing.expectEqual(@as(usize, 4), disk_ev.events.len);
        try testing.expectEqual(@as(u64, 1), disk_ev.events[0].turn);
        try testing.expectEqual(@as(u64, 1), disk_ev.events[0].seq);
        try testing.expect(disk_ev.events[0].event == .session_bound);
        try testing.expect(disk_ev.events[3].event == .step_ended);
    }

    // Resume assertion conflict checks (must refuse without mutating session).
    {
        var err_msg: []const u8 = "";
        defer if (err_msg.len > 0) gpa.free(err_msg);
        try testing.expectError(error.SelectionConflict, s.resumeSession(io, gpa, &session_id, .{
            .provider = .claude,
            .err_msg = &err_msg,
        }));
        try testing.expect(err_msg.len > 0);
    }
    try testing.expectError(error.SelectionConflict, s.resumeSession(io, gpa, &session_id, .{
        .model = "gpt-6.1-sol",
    }));
    try testing.expectError(error.SelectionConflict, s.resumeSession(io, gpa, &session_id, .{
        .effort = .{ .value = .low },
    }));
    try testing.expectError(error.SelectionConflict, s.resumeSession(io, gpa, &session_id, .{
        .effort = .none_set,
    }));
    try testing.expectError(error.SelectionConflict, s.resumeSession(io, gpa, &session_id, .{
        .workdir = sb.codex_home,
    }));

    // Turn 2: Reopen via resume (matching assertions, default `.full` access).
    {
        var sess = try s.resumeSession(io, gpa, &session_id, .{
            .provider = .codex,
            .model = "gpt-6.2-sol",
            .effort = .{ .value = .high },
            .workdir = sb.workdir,
        });
        defer sess.deinit(io);

        var report = try sess.runTurn(io, gpa, .{ .prompt = "second prompt", .access = .full });
        defer report.deinit();

        try testing.expect(report.resumable);
        try testing.expectEqualStrings(expected_native_id, report.native_id.?);
        switch (report.outcome) {
            .completed => |c| try testing.expectEqualStrings("answer 2", c.output),
            else => return error.TestUnexpectedResult,
        }
    }

    // Turn 3 & Turn 4: Reopen and supply explicit per-turn access (`.@"read-only"` then `.full`)
    // on the same handle to confirm no access state is retained across turns.
    {
        var sess = try s.resumeSession(io, gpa, &session_id, .{});
        defer sess.deinit(io);

        var rep3 = try sess.runTurn(io, gpa, .{
            .prompt = "third prompt",
            .access = .@"read-only",
        });
        defer rep3.deinit();
        try testing.expectEqual(types.OutcomeKind.completed, rep3.outcome.kind());

        var rep4 = try sess.runTurn(io, gpa, .{ .prompt = "fourth prompt", .access = .full });
        defer rep4.deinit();
        try testing.expectEqual(types.OutcomeKind.completed, rep4.outcome.kind());
    }

    // Verify accumulated usage (4 turns x tokens) and that session.json stores NO access field.
    {
        var disk = try readDiskRecord(io, gpa, session_dir_path);
        defer disk.arena.deinit();
        try testing.expectEqual(@as(u64, 4), disk.record.turn_count);
        const total = disk.record.usage.?.models.get("gpt-6.2-sol").?;
        try testing.expectEqual(@as(u64, 24), total.tokens.input);
        try testing.expectEqual(@as(u64, 16), total.tokens.cache.read);
        try testing.expectEqual(@as(u64, 20), total.tokens.output);
        try testing.expectEqual(@as(u64, 8), total.tokens.reasoning);

        const sjson_path = try std.fs.path.join(gpa, &.{ session_dir_path, store.SESSION_JSON_NAME });
        defer gpa.free(sjson_path);
        const raw_sjson = try std.Io.Dir.cwd().readFileAlloc(io, sjson_path, gpa, .limited(store.MAX_SESSION_JSON_BYTES));
        defer gpa.free(raw_sjson);
        try testing.expect(std.mem.indexOf(u8, raw_sjson, "\"access\"") == null);
    }

    // Inspect trace.jsonl argv across all 4 turns:
    // - Call 0 (fresh, default full): has `--sandbox danger-full-access`, `approval_policy=never`, `--enable`, `web_search`
    // - Call 1 (resume, default full): has `--sandbox danger-full-access` + `approval_policy=never`, NO `--enable`, HAS `resume`
    // - Call 2 (resume, explicit read-only): HAS `--sandbox read-only`, `approval_policy=never`, NO `--enable`, HAS `resume`
    // - Call 3 (resume, default full): HAS `--sandbox danger-full-access` + `approval_policy=never`, NO `read-only`, HAS `resume`
    {
        const trace = try sb.readCodexFile(io, gpa, "trace.jsonl");
        defer gpa.free(trace);

        var ta = std.heap.ArenaAllocator.init(gpa);
        defer ta.deinit();
        const a = ta.allocator();

        const argv0 = try parseTraceLineArgv(a, trace, 0);
        try testing.expect(argvContains(argv0, "--sandbox"));
        try testing.expect(argvContains(argv0, "danger-full-access"));
        try testing.expect(argvContains(argv0, "approval_policy=never"));
        try testing.expect(argvContains(argv0, "--enable"));
        try testing.expect(!argvContains(argv0, "resume"));

        const argv1 = try parseTraceLineArgv(a, trace, 1);
        try testing.expect(argvContains(argv1, "--sandbox"));
        try testing.expect(argvContains(argv1, "danger-full-access"));
        try testing.expect(argvContains(argv1, "approval_policy=never"));
        try testing.expect(!argvContains(argv1, "--enable"));
        try testing.expect(argvContains(argv1, "resume"));

        const argv2 = try parseTraceLineArgv(a, trace, 2);
        try testing.expect(argvContains(argv2, "--sandbox"));
        try testing.expect(argvContains(argv2, "read-only"));
        try testing.expect(!argvContains(argv2, "danger-full-access"));
        try testing.expect(argvContains(argv2, "approval_policy=never"));
        try testing.expect(!argvContains(argv2, "--enable"));
        try testing.expect(argvContains(argv2, "resume"));

        const argv3 = try parseTraceLineArgv(a, trace, 3);
        try testing.expect(argvContains(argv3, "--sandbox"));
        try testing.expect(argvContains(argv3, "danger-full-access"));
        try testing.expect(!argvContains(argv3, "read-only"));
        try testing.expect(argvContains(argv3, "approval_policy=never"));
        try testing.expect(!argvContains(argv3, "--enable"));
        try testing.expect(argvContains(argv3, "resume"));
    }

    // Zero env secret leaks.
    try testing.expect(!(try sb.codexFileExists(io, gpa, "leaks")));

    // Non-destructive close.
    {
        var close_rep = try s.closeSession(io, gpa, &session_id, .{});
        defer close_rep.deinit();
        try testing.expect(!close_rep.already_closed);
        try testing.expect(close_rep.release_confirmed);
        try testing.expect(close_rep.warning == null);
    }

    // Rollout moved to archived_sessions/; session directory & history preserved on disk.
    {
        var archived = try codex_cli.findRollout(gpa, io, sb.codex_home, expected_native_id, null, true);
        try testing.expect(archived != null);
        archived.?.deinit(gpa);

        var disk = try readDiskRecord(io, gpa, session_dir_path);
        defer disk.arena.deinit();
        try testing.expectEqual(types.Lifecycle.closed, disk.record.lifecycle);
        try testing.expect(disk.record.release_confirmed);

        var disk_ev = try readDiskEvents(io, gpa, session_dir_path);
        defer disk_ev.arena.deinit();
        try testing.expectEqual(@as(usize, 16), disk_ev.events.len);
    }

    // Repeat close is idempotent (`already_closed == true`) and does not re-invoke archive.
    {
        const calls_before = try sb.readCodexFile(io, gpa, "calls");
        defer gpa.free(calls_before);
        const count_before = countLines(calls_before);

        var rep2 = try s.closeSession(io, gpa, &session_id, .{});
        defer rep2.deinit();
        try testing.expect(rep2.already_closed);
        try testing.expect(rep2.release_confirmed);

        const calls_after = try sb.readCodexFile(io, gpa, "calls");
        defer gpa.free(calls_after);
        try testing.expectEqual(count_before, countLines(calls_after));
    }

    // Resume after close is refused.
    try testing.expectError(error.SessionClosed, s.resumeSession(io, gpa, &session_id, .{}));
}

// ============================================================================
// 3. Preflight rejections create NO session dir & trigger NO dispatch
// ============================================================================

test "session: preflight rejection creates no session dir and triggers no dispatch" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    var s = try sb.makeStore(gpa);
    defer s.deinit();

    // 3a. Unsupported providers (claude, agy, pi, codex-app-server) fail BEFORE creating sessions/.
    for ([_]struct { p: types.Provider, m: []const u8 }{
        .{ .p = .claude, .m = "sonnet" },
        .{ .p = .agy, .m = "gemini-4-neon-low" },
        .{ .p = .pi, .m = "deepseek-flash" },
        .{ .p = .@"codex-app-server", .m = "sol" },
    }) |tc| {
        var sel = try config.resolveSelection(gpa, .{
            .provider = tc.p,
            .model = tc.m,
        }, .{}, .shell, null);
        defer sel.deinit();

        var err_msg: []const u8 = "";
        defer if (err_msg.len > 0) gpa.free(err_msg);

        try testing.expectError(error.UnsupportedProvider, s.start(io, gpa, .{
            .selection = &sel,
            .workdir = sb.workdir,
            .err_msg = &err_msg,
        }));
        try testing.expect(err_msg.len > 0);
        try testing.expect(!(try sb.sessionsDirExists(io, gpa)));
    }

    // 3b. Role tool filter on Codex is rejected (both by config.resolveSelection and Store.start).
    {
        var sel = try resolveCodexSelection(gpa, .full, null, null);
        defer sel.deinit();
        sel.tools = .{ .allow = &.{"read"} };
        try testing.expectError(error.UnsupportedToolFilter, s.start(io, gpa, .{
            .selection = &sel,
            .workdir = sb.workdir,
        }));
        try testing.expect(!(try sb.sessionsDirExists(io, gpa)));
    }

    // 3c. Invalid `--output-schema` at start creates NO session dir.
    {
        var sel = try resolveCodexSelection(gpa, .full, null, null);
        defer sel.deinit();

        for ([_][]const u8{
            "",
            "   ",
            "{not valid json",
            "[1, 2, 3]",
            "{\"type\":\"object\",\"type\":\"string\"}",
        }) |bad_schema| {
            var err_msg: []const u8 = "";
            defer if (err_msg.len > 0) gpa.free(err_msg);
            try testing.expectError(error.InvalidSchema, s.start(io, gpa, .{
                .selection = &sel,
                .workdir = sb.workdir,
                .output_schema = bad_schema,
                .err_msg = &err_msg,
            }));
            try testing.expect(err_msg.len > 0);
            try testing.expect(!(try sb.sessionsDirExists(io, gpa)));
        }
    }

    // 3d. Blank prompt or nonexistent workdir at start creates NO session dir.
    {
        var sel = try resolveCodexSelection(gpa, .full, null, null);
        defer sel.deinit();

        try testing.expectError(error.BlankPrompt, s.start(io, gpa, .{
            .selection = &sel,
            .workdir = sb.workdir,
            .prompt = "   \t\n ",
        }));
        try testing.expect(!(try sb.sessionsDirExists(io, gpa)));

        try testing.expectError(error.InvalidWorkdir, s.start(io, gpa, .{
            .selection = &sel,
            .workdir = "/nonexistent-workdir-sprint0019-preflight",
        }));
        try testing.expect(!(try sb.sessionsDirExists(io, gpa)));
    }

    // 3e. Invalid `--output-schema` and blank prompt on an existing confirmed session's `runTurn`
    // return `.invalid_schema` / `.failed` without incrementing `turn_count` or spawning fake-codex!
    {
        var sel = try resolveCodexSelection(gpa, .full, null, null);
        defer sel.deinit();

        var sess = try s.start(io, gpa, .{
            .selection = &sel,
            .workdir = sb.workdir,
        });
        defer sess.deinit(io);

        var rep1 = try sess.runTurn(io, gpa, .{ .prompt = "hello", .access = .full });
        defer rep1.deinit();
        try testing.expectEqual(types.OutcomeKind.completed, rep1.outcome.kind());

        const calls_before = try sb.readCodexFile(io, gpa, "calls");
        defer gpa.free(calls_before);
        try testing.expectEqual(@as(usize, 1), countLines(calls_before));

        var bad_schema_rep = try sess.runTurn(io, gpa, .{
            .prompt = "structured prompt",
            .access = .full,
            .output_schema = "[1,2]",
        });
        defer bad_schema_rep.deinit();
        try testing.expectEqual(types.OutcomeKind.invalid_schema, bad_schema_rep.outcome.kind());
        try testing.expect(bad_schema_rep.resumable);
        try testing.expectEqual(@as(u64, 1), sess.record().turn_count);
        try testing.expectEqual(types.TurnState.idle, sess.record().state);

        var blank_rep = try sess.runTurn(io, gpa, .{ .prompt = "  \n", .access = .full });
        defer blank_rep.deinit();
        try testing.expectEqual(types.OutcomeKind.failed, blank_rep.outcome.kind());
        try testing.expect(blank_rep.resumable);
        try testing.expectEqual(@as(u64, 1), sess.record().turn_count);

        const calls_after = try sb.readCodexFile(io, gpa, "calls");
        defer gpa.free(calls_after);
        try testing.expectEqual(@as(usize, 1), countLines(calls_after));
    }
}

// ============================================================================
// 4. Steering seam & lock contention (`SessionBusy`)
// ============================================================================

test "session: steer returns error.Unsupported and lock contention returns SessionBusy" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    var s = try sb.makeStore(gpa);
    defer s.deinit();

    var sel = try resolveCodexSelection(gpa, .workspace, null, null);
    defer sel.deinit();

    var sess = try s.start(io, gpa, .{
        .selection = &sel,
        .workdir = sb.workdir,
    });
    const sid = sess.sessionId();

    // Steering seam on Codex CLI.
    try testing.expect(!sess.supportsSteering());
    try testing.expectError(error.Unsupported, sess.steer(io, "change direction"));

    // Complete one turn so session is otherwise resumable.
    var rep = try sess.runTurn(io, gpa, .{ .prompt = "initial", .access = .workspace });
    defer rep.deinit();
    try testing.expectEqual(types.OutcomeKind.completed, rep.outcome.kind());

    // While `sess` holds exclusive `owner.lock`, both resume and close fail with SessionBusy.
    try testing.expectError(error.SessionBusy, s.resumeSession(io, gpa, &sid, .{}));
    try testing.expectError(error.SessionBusy, s.closeSession(io, gpa, &sid, .{}));

    // Releasing `sess` allows reopen and close.
    sess.deinit(io);
    var close_rep = try s.closeSession(io, gpa, &sid, .{});
    defer close_rep.deinit();
    try testing.expect(close_rep.release_confirmed);
}

// ============================================================================
// 5. Checkpoint-before-dispatch, identity-before-observation & live streaming
// ============================================================================

test "session: checkpoint-before-dispatch, identity-before-observation, live stream, and EventEnvelope retention" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);
    try sb.writeCodexFile(io, gpa, "mode", "stream\n");

    var s = try sb.makeStore(gpa);
    defer s.deinit();

    var sel = try resolveCodexSelection(gpa, .full, null, null);
    defer sel.deinit();

    var sess = try s.start(io, gpa, .{
        .selection = &sel,
        .workdir = sb.workdir,
    });
    defer sess.deinit(io);

    const LiveState = struct {
        verified_thread_checkpoint: bool = false,
        verified_turn_accepted: bool = false,
        retained: std.ArrayList(EventEnvelope) = .empty,

        fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
            for (self.retained.items) |*env| env.deinit(alloc);
            self.retained.deinit(alloc);
        }

        fn run(
            task_io: std.Io,
            task_gpa: std.mem.Allocator,
            sandbox: *const Sandbox,
            session_dir: []const u8,
            st: *EventStream,
            state: *@This(),
        ) !void {
            while (true) {
                var env = st.next(task_io) catch |err| switch (err) {
                    error.Closed => break,
                    error.Canceled => return err,
                };
                errdefer env.deinit(task_gpa);

                switch (env.event) {
                    .session_bound => |bound| {
                        // Verify `session.json` ALREADY holds `state = .running` AND captured `native_id`
                        // on disk BEFORE `session_bound` was forwarded to us!
                        var disk = try readDiskRecord(task_io, task_gpa, session_dir);
                        defer disk.arena.deinit();
                        try testing.expectEqual(types.TurnState.running, disk.record.state);
                        try testing.expect(disk.record.active_turn != null);
                        try testing.expect(disk.record.native_id != null);
                        try testing.expectEqualStrings(bound.native_id, disk.record.native_id.?);

                        // Verify `events.jsonl` ALREADY contains `.session_bound`.
                        var disk_ev = try readDiskEvents(task_io, task_gpa, session_dir);
                        defer disk_ev.arena.deinit();
                        try testing.expect(disk_ev.events.len >= 1);
                        try testing.expect(disk_ev.events[0].event == .session_bound);
                        state.verified_thread_checkpoint = true;
                    },
                    .step_started => {
                        // Verify `active_turn.accepted == true` is persisted on disk.
                        var disk = try readDiskRecord(task_io, task_gpa, session_dir);
                        defer disk.arena.deinit();
                        try testing.expect(disk.record.active_turn != null and disk.record.active_turn.?.accepted);
                        state.verified_turn_accepted = true;
                        // Unblock fake-codex `stream` mode so it proceeds to emit item.completed & turn.completed.
                        try sandbox.writeCodexFile(task_io, task_gpa, "observed", "ok\n");
                    },
                    else => {},
                }
                try state.retained.append(task_gpa, env);
            }
        }
    };

    var ev_buf: [32]EventEnvelope = undefined;
    var stream = EventStream.init(gpa, &ev_buf);
    defer stream.deinit(io);

    var live: LiveState = .{};
    defer live.deinit(gpa);

    var live_fut = try io.concurrent(LiveState.run, .{ io, gpa, &sb, sess.sessionDirPath(), &stream, &live });

    var rep = sess.runTurn(io, gpa, .{
        .prompt = "stream test",
        .access = .full,
        .events = &stream,
    }) catch |err| {
        _ = live_fut.cancel(io) catch {};
        return err;
    };
    defer rep.deinit();
    try live_fut.await(io);

    try testing.expectEqual(types.OutcomeKind.completed, rep.outcome.kind());
    try testing.expect(live.verified_thread_checkpoint);
    try testing.expect(live.verified_turn_accepted);
    try testing.expectEqual(@as(usize, 4), live.retained.items.len);

    // Confirm fake-codex witnessed `observed` BEFORE exiting (true live streaming).
    const streamed = try sb.readCodexFile(io, gpa, "streamed");
    defer gpa.free(streamed);
    try testing.expectEqualStrings("yes\n", streamed);
}

// ============================================================================
// 6. Definite pre-exec failure (SpawnFailed) settles to idle
// ============================================================================

test "session: definite pre-exec SpawnFailed settles idle on fresh and resumed sessions" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    var sel = try resolveCodexSelection(gpa, .full, null, null);
    defer sel.deinit();

    // 6a. Fresh session with nonexistent binary -> `.failed`, disk settles to `lifecycle == .closed`
    // (`release_confirmed == true`, `state == .idle`, `resumable == false`, `native_id == null`).
    {
        var bad_store = try Store.init(gpa, sb.state_root, .{
            .program = "/nonexistent-codex-binary-sprint0019",
            .codex_home = sb.codex_home,
            .parent_env = &sb.parent_env,
        });
        defer bad_store.deinit();

        var sess = try bad_store.start(io, gpa, .{
            .selection = &sel,
            .workdir = sb.workdir,
        });
        const sid = sess.sessionId();
        const dir_path = try gpa.dupe(u8, sess.sessionDirPath());
        defer gpa.free(dir_path);

        var meta: agent.TurnMeta = .{};
        var rep = try sess.runTurn(io, gpa, .{
            .prompt = "hello",
            .access = .full,
            .meta_out = &meta,
        });
        defer rep.deinit();

        try testing.expect(!meta.exec_confirmed);
        try testing.expectEqual(types.OutcomeKind.failed, rep.outcome.kind());
        try testing.expect(!rep.resumable);
        try testing.expect(rep.native_id == null);
        try testing.expectEqual(types.TurnState.idle, sess.record().state);
        try testing.expectEqual(types.Lifecycle.closed, sess.record().lifecycle);
        try testing.expect(sess.record().release_confirmed);
        sess.deinit(io);

        // Disk holds `lifecycle == .closed`, `release_confirmed == true`, `state == .idle`, `native_id == null`.
        var disk = try readDiskRecord(io, gpa, dir_path);
        defer disk.arena.deinit();
        try testing.expectEqual(types.Lifecycle.closed, disk.record.lifecycle);
        try testing.expect(disk.record.release_confirmed);
        try testing.expectEqual(types.TurnState.idle, disk.record.state);
        try testing.expect(disk.record.native_id == null);

        // Cannot resume a closed session that failed pre-exec on its opening turn.
        try testing.expectError(error.SessionClosed, bad_store.resumeSession(io, gpa, &sid, .{}));

        // Closing again is idempotent (`already_closed == true`, `release_confirmed == true`).
        var close_rep = try bad_store.closeSession(io, gpa, &sid, .{});
        defer close_rep.deinit();
        try testing.expect(close_rep.already_closed);
        try testing.expect(close_rep.release_confirmed);
    }

    // 6b. Resumed session with SpawnFailed on Turn 2 settles `.idle` and remains resumable!
    {
        var good_store = try sb.makeStore(gpa);
        defer good_store.deinit();

        var sid: types.SessionId = undefined;
        {
            var sess = try good_store.start(io, gpa, .{
                .selection = &sel,
                .workdir = sb.workdir,
            });
            defer sess.deinit(io);
            sid = sess.sessionId();

            var rep1 = try sess.runTurn(io, gpa, .{ .prompt = "turn 1", .access = .full });
            defer rep1.deinit();
            try testing.expectEqual(types.OutcomeKind.completed, rep1.outcome.kind());
        }

        // Turn 2 with bad binary -> definite pre-exec `.failed`, `resumable == true`, `state == .idle`.
        {
            var bad_store = try Store.init(gpa, sb.state_root, .{
                .program = "/nonexistent-codex-binary-sprint0019",
                .codex_home = sb.codex_home,
                .parent_env = &sb.parent_env,
            });
            defer bad_store.deinit();

            var sess = try bad_store.resumeSession(io, gpa, &sid, .{});
            defer sess.deinit(io);

            var rep2 = try sess.runTurn(io, gpa, .{ .prompt = "turn 2 bad bin", .access = .full });
            defer rep2.deinit();
            try testing.expectEqual(types.OutcomeKind.failed, rep2.outcome.kind());
            try testing.expect(rep2.resumable);
            try testing.expectEqual(types.TurnState.idle, sess.record().state);
        }

        // Retry Turn 3 with working fake-codex succeeds cleanly!
        {
            var sess = try good_store.resumeSession(io, gpa, &sid, .{});
            defer sess.deinit(io);

            var rep3 = try sess.runTurn(io, gpa, .{ .prompt = "turn 3 recovered", .access = .full });
            defer rep3.deinit();
            try testing.expectEqual(types.OutcomeKind.completed, rep3.outcome.kind());
            try testing.expect(rep3.resumable);
        }
    }
}

// ============================================================================
// 7. Crash & rollout uncertainty recovery (`uncertain` refuses subsequent resume)
// ============================================================================

test "session: crash-after-thread, crash-before-thread, norollout, and unchanged-rollout persist uncertain" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sel = try resolveCodexSelection(gpa, .full, null, null);
    defer sel.deinit();

    // 7a. crash-after-thread: native_id captured on disk, state = uncertain, resume refused, close archives!
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "mode", "crash-after-thread\n");

        var s = try sb.makeStore(gpa);
        defer s.deinit();

        var sid: types.SessionId = undefined;
        var captured_nid: []u8 = undefined;
        var has_captured_nid = false;
        defer if (has_captured_nid) gpa.free(captured_nid);
        {
            var sess = try s.start(io, gpa, .{ .selection = &sel, .workdir = sb.workdir });
            defer sess.deinit(io);
            sid = sess.sessionId();

            var rep = try sess.runTurn(io, gpa, .{ .prompt = "crash after thread", .access = .full });
            defer rep.deinit();
            try testing.expect(!rep.resumable);
            try testing.expect(rep.native_id != null);
            captured_nid = try gpa.dupe(u8, rep.native_id.?);
            has_captured_nid = true;
            switch (rep.outcome) {
                .uncertain => |u| {
                    try testing.expect(u.accepted);
                    try testing.expect(std.mem.startsWith(u8, u.request_id, "req_"));
                },
                else => return error.TestUnexpectedResult,
            }
            try testing.expectEqual(types.TurnState.uncertain, sess.record().state);
        }

        // Subsequent resume refused.
        try testing.expectError(error.SessionUncertain, s.resumeSession(io, gpa, &sid, .{}));

        // Reset mode so archive can succeed for the captured native_id.
        try sb.writeCodexFile(io, gpa, "mode", "ok\n");
        var close_rep = try s.closeSession(io, gpa, &sid, .{});
        defer close_rep.deinit();
        try testing.expect(close_rep.release_confirmed);
        var archived = try codex_cli.findRollout(gpa, io, sb.codex_home, captured_nid, null, true);
        try testing.expect(archived != null);
        archived.?.deinit(gpa);
    }

    // 7b. crash-before-thread: native_id == null, state = uncertain, resume refused,
    // close skips archive AND reports `release_confirmed == false` + warning (Sprint 0019 Bug 1 fix).
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "mode", "crash-before-thread\n");

        var s = try sb.makeStore(gpa);
        defer s.deinit();

        var sid: types.SessionId = undefined;
        {
            var sess = try s.start(io, gpa, .{ .selection = &sel, .workdir = sb.workdir });
            defer sess.deinit(io);
            sid = sess.sessionId();

            var rep = try sess.runTurn(io, gpa, .{ .prompt = "crash before thread", .access = .full });
            defer rep.deinit();
            try testing.expect(!rep.resumable);
            try testing.expect(rep.native_id == null);
            switch (rep.outcome) {
                .uncertain => |u| try testing.expect(!u.accepted),
                else => return error.TestUnexpectedResult,
            }
        }

        try testing.expectError(error.SessionUncertain, s.resumeSession(io, gpa, &sid, .{}));

        const calls_before = try sb.readCodexFile(io, gpa, "calls");
        defer gpa.free(calls_before);
        const count_before = countLines(calls_before);

        var close_rep = try s.closeSession(io, gpa, &sid, .{});
        defer close_rep.deinit();
        try testing.expect(!close_rep.already_closed);
        try testing.expect(!close_rep.release_confirmed);
        try testing.expect(close_rep.warning != null);

        // Repeat close on closed uncertain `native_id == null` session is idempotent (`already_closed == true`).
        var close_rep2 = try s.closeSession(io, gpa, &sid, .{});
        defer close_rep2.deinit();
        try testing.expect(close_rep2.already_closed);
        try testing.expect(!close_rep2.release_confirmed);
        try testing.expect(close_rep2.warning != null);

        // Archive was NOT called because native_id == null.
        const calls_after = try sb.readCodexFile(io, gpa, "calls");
        defer gpa.free(calls_after);
        try testing.expectEqual(count_before, countLines(calls_after));
    }

    // 7c. norollout -> uncertain, refuses resume.
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "mode", "norollout\n");

        var s = try sb.makeStore(gpa);
        defer s.deinit();

        var sid: types.SessionId = undefined;
        {
            var sess = try s.start(io, gpa, .{ .selection = &sel, .workdir = sb.workdir });
            defer sess.deinit(io);
            sid = sess.sessionId();

            var rep = try sess.runTurn(io, gpa, .{ .prompt = "no rollout", .access = .full });
            defer rep.deinit();
            try testing.expect(!rep.resumable);
            try testing.expectEqual(types.OutcomeKind.uncertain, rep.outcome.kind());
        }

        try testing.expectError(error.SessionUncertain, s.resumeSession(io, gpa, &sid, .{}));
    }

    // 7d. unchanged-rollout on resume -> uncertain, refuses subsequent resume.
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);

        var s = try sb.makeStore(gpa);
        defer s.deinit();

        var sid: types.SessionId = undefined;
        {
            var sess = try s.start(io, gpa, .{ .selection = &sel, .workdir = sb.workdir });
            defer sess.deinit(io);
            sid = sess.sessionId();

            var rep1 = try sess.runTurn(io, gpa, .{ .prompt = "turn 1 ok", .access = .full });
            defer rep1.deinit();
            try testing.expectEqual(types.OutcomeKind.completed, rep1.outcome.kind());
        }

        try sb.writeCodexFile(io, gpa, "mode", "unchanged-rollout\n");
        {
            var sess = try s.resumeSession(io, gpa, &sid, .{});
            defer sess.deinit(io);

            var rep2 = try sess.runTurn(io, gpa, .{ .prompt = "turn 2 unchanged", .access = .full });
            defer rep2.deinit();
            try testing.expect(!rep2.resumable);
            try testing.expectEqual(types.OutcomeKind.uncertain, rep2.outcome.kind());
        }

        try testing.expectError(error.SessionUncertain, s.resumeSession(io, gpa, &sid, .{}));
    }
}

// ============================================================================
// 8. Timeout and std.Io cancellation -> uncertain + refuse resume
// ============================================================================

test "session: timeout and std.Io cancel settle uncertain and refuse resume" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sel = try resolveCodexSelection(gpa, .full, null, null);
    defer sel.deinit();

    // 8a. Timeout on `hang`.
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "mode", "hang\n");

        var s = try sb.makeStore(gpa);
        defer s.deinit();

        var sid: types.SessionId = undefined;
        {
            var sess = try s.start(io, gpa, .{ .selection = &sel, .workdir = sb.workdir });
            defer sess.deinit(io);
            sid = sess.sessionId();

            var meta: agent.TurnMeta = .{};
            var rep = try sess.runTurn(io, gpa, .{
                .prompt = "timeout test",
                .access = .full,
                .idle_timeout_ms = 120,
                .meta_out = &meta,
            });
            defer rep.deinit();

            try testing.expectEqual(agent.HarnessInterruption.timed_out, meta.interruption);
            try testing.expect(!rep.resumable);
            try testing.expectEqual(types.OutcomeKind.uncertain, rep.outcome.kind());
        }

        try testing.expectError(error.SessionUncertain, s.resumeSession(io, gpa, &sid, .{}));
    }

    // 8b. `std.Io` Future.cancel triggered upon `.step_started` on `hang`.
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "mode", "hang\n");

        var s = try sb.makeStore(gpa);
        defer s.deinit();

        var sid: types.SessionId = undefined;
        {
            var sess = try s.start(io, gpa, .{ .selection = &sel, .workdir = sb.workdir });
            defer sess.deinit(io);
            sid = sess.sessionId();

            var ev_buf: [32]EventEnvelope = undefined;
            var stream = EventStream.init(gpa, &ev_buf);
            defer stream.deinit(io);

            var meta: agent.TurnMeta = .{};
            const TurnTask = struct {
                fn run(
                    target: *Session,
                    task_io: std.Io,
                    task_gpa: std.mem.Allocator,
                    st: *EventStream,
                    meta_out: *agent.TurnMeta,
                ) agent.SessionError!types.TurnReport {
                    return target.runTurn(task_io, task_gpa, .{
                        .prompt = "cancel test",
                        .access = .full,
                        .events = st,
                        .meta_out = meta_out,
                    });
                }
            };

            var fut = try io.concurrent(TurnTask.run, .{ &sess, io, gpa, &stream, &meta });
            var canceled = false;
            while (true) {
                var env = stream.next(io) catch |err| switch (err) {
                    error.Closed => break,
                    error.Canceled => return err,
                };
                defer env.deinit(gpa);
                if (env.event == .step_started and !canceled) {
                    canceled = true;
                    stream.close(io);
                    break;
                }
            }
            try testing.expect(canceled);
            var rep = try fut.cancel(io);
            defer rep.deinit();

            try testing.expectEqual(agent.HarnessInterruption.canceled, meta.interruption);
            try testing.expect(!rep.resumable);
            try testing.expectEqual(types.OutcomeKind.uncertain, rep.outcome.kind());
        }

        try testing.expectError(error.SessionUncertain, s.resumeSession(io, gpa, &sid, .{}));
    }

    // 8c. Pre-canceled `std.Io` fails pre-dispatch without mutating `session.json` or spawning child!
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);

        var s = try sb.makeStore(gpa);
        defer s.deinit();

        var sess = try s.start(io, gpa, .{ .selection = &sel, .workdir = sb.workdir });
        defer sess.deinit(io);

        var ready_buf: [1]u8 = undefined;
        var ready_q: std.Io.Queue(u8) = .init(&ready_buf);
        var hold_buf: [1]u8 = undefined;
        var hold_q: std.Io.Queue(u8) = .init(&hold_buf);

        var meta: agent.TurnMeta = .{};
        const PreCanceledTask = struct {
            fn run(
                target: *Session,
                task_io: std.Io,
                task_gpa: std.mem.Allocator,
                ready: *std.Io.Queue(u8),
                hold: *std.Io.Queue(u8),
                meta_out: *agent.TurnMeta,
            ) agent.SessionError!types.TurnReport {
                ready.putOneUncancelable(task_io, 1) catch {};
                _ = hold.getOne(task_io) catch |err| switch (err) {
                    error.Canceled => task_io.recancel(),
                    error.Closed => {},
                };
                return target.runTurn(task_io, task_gpa, .{
                    .prompt = "never dispatched",
                    .access = .full,
                    .meta_out = meta_out,
                });
            }
        };

        var fut = try io.concurrent(PreCanceledTask.run, .{ &sess, io, gpa, &ready_q, &hold_q, &meta });
        _ = try ready_q.getOne(io);
        var rep = try fut.cancel(io);
        defer rep.deinit();

        try testing.expectEqual(agent.HarnessInterruption.canceled, meta.interruption);
        try testing.expect(!meta.exec_confirmed);
        try testing.expectEqual(types.OutcomeKind.failed, rep.outcome.kind());
        try testing.expectEqual(@as(u64, 0), sess.record().turn_count);
        try testing.expect(!(try sb.codexFileExists(io, gpa, "calls")));
    }
}

// ============================================================================
// 9. Structured output & `invalid-answer` (session remains resumable!)
// ============================================================================

test "session: valid structured output and invalid-answer keep session resumable and unlink temp schema" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    var s = try sb.makeStore(gpa);
    defer s.deinit();

    var sel = try resolveCodexSelection(gpa, .full, null, null);
    defer sel.deinit();

    const schema = "{\"type\":\"object\",\"properties\":{\"ok\":{\"type\":\"boolean\"}}}";

    // Turn 1: `invalid-answer` with `--output-schema` -> `.invalid_output`, `resumable == true`, `state == .idle`.
    try sb.writeCodexFile(io, gpa, "mode", "invalid-answer\n");

    var sid: types.SessionId = undefined;
    var dir_path: []u8 = undefined;
    defer gpa.free(dir_path);

    {
        var sess = try s.start(io, gpa, .{
            .selection = &sel,
            .workdir = sb.workdir,
            .output_schema = schema,
        });
        defer sess.deinit(io);
        sid = sess.sessionId();
        dir_path = try gpa.dupe(u8, sess.sessionDirPath());

        var rep1 = try sess.runTurn(io, gpa, .{
            .prompt = "return json",
            .access = .full,
            .output_schema = schema,
        });
        defer rep1.deinit();

        try testing.expect(rep1.resumable);
        try testing.expect(rep1.native_id != null);
        switch (rep1.outcome) {
            .invalid_output => |inv| {
                try testing.expectEqualStrings("not valid json {", inv.output);
                try testing.expect(inv.reason.len > 0);
                try testing.expect(inv.usage != null);
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(types.TurnState.idle, sess.record().state);
        try testing.expectEqual(@as(usize, 0), try countFilesWithPrefix(io, dir_path, "schema-"));
    }

    // Turn 2: Switch fake-codex back to `ok` -> session IS resumable and returns valid JSON!
    try sb.writeCodexFile(io, gpa, "mode", "ok\n");
    {
        var sess = try s.resumeSession(io, gpa, &sid, .{});
        defer sess.deinit(io);

        var rep2 = try sess.runTurn(io, gpa, .{
            .prompt = "return valid json now",
            .access = .full,
            .output_schema = schema,
        });
        defer rep2.deinit();

        try testing.expect(rep2.resumable);
        switch (rep2.outcome) {
            .completed => |c| try testing.expectEqualStrings("{\"ok\":true}", c.output),
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(usize, 0), try countFilesWithPrefix(io, dir_path, "schema-"));
    }
}

// ============================================================================
// 10. `retained-output` & `retained-input` bounded exit
// ============================================================================

test "session: retained-output and retained-input complete cleanly in bounded time" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sel = try resolveCodexSelection(gpa, .full, null, null);
    defer sel.deinit();

    // 10a. retained-output (grandchild keeps stdout/stderr open for 5s; post_exit_drain_ms = 150ms bounds exit).
    {
        var sb = try Sandbox.init(gpa, io);
        defer {
            sb.killRetainedPidIfPresent(io, gpa);
            sb.deinit(gpa);
        }
        try sb.writeCodexFile(io, gpa, "mode", "retained-output\n");
        try sb.writeCodexFile(io, gpa, "retain_ms", "5000\n");

        var s = try Store.init(gpa, sb.state_root, .{
            .program = build_options.fake_codex_bin,
            .codex_home = sb.codex_home,
            .parent_env = &sb.parent_env,
            .post_exit_drain_ms = 150,
        });
        defer s.deinit();

        var sess = try s.start(io, gpa, .{ .selection = &sel, .workdir = sb.workdir });
        defer sess.deinit(io);

        const t0 = std.Io.Clock.awake.now(io);
        var rep = try sess.runTurn(io, gpa, .{ .prompt = "retained output test", .access = .full });
        defer rep.deinit();
        const elapsed_ms = @divTrunc(std.Io.Clock.awake.now(io).nanoseconds - t0.nanoseconds, std.time.ns_per_ms);

        try testing.expectEqual(types.OutcomeKind.completed, rep.outcome.kind());
        try testing.expect(rep.resumable);
        try testing.expect(elapsed_ms < 2000);
    }

    // 10b. retained-input (grandchild holds stdin open without reading; turn completes without blocking).
    {
        var sb = try Sandbox.init(gpa, io);
        defer {
            sb.killRetainedPidIfPresent(io, gpa);
            sb.deinit(gpa);
        }
        try sb.writeCodexFile(io, gpa, "mode", "retained-input\n");
        try sb.writeCodexFile(io, gpa, "retain_ms", "5000\n");

        var s = try sb.makeStore(gpa);
        defer s.deinit();

        var sess = try s.start(io, gpa, .{ .selection = &sel, .workdir = sb.workdir });
        defer sess.deinit(io);

        const t0 = std.Io.Clock.awake.now(io);
        var rep = try sess.runTurn(io, gpa, .{ .prompt = "retained input test", .access = .full });
        defer rep.deinit();
        const elapsed_ms = @divTrunc(std.Io.Clock.awake.now(io).nanoseconds - t0.nanoseconds, std.time.ns_per_ms);

        try testing.expectEqual(types.OutcomeKind.completed, rep.outcome.kind());
        try testing.expect(rep.resumable);
        try testing.expect(elapsed_ms < 2000);
    }
}

// ============================================================================
// 11. `archive-fail` (closing + retryable), `native_id == null` close, deleted-workdir close
// ============================================================================

test "session: archive-fail persists closing and retries cleanly, native_id==null skips archive, deleted-workdir close succeeds" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sel = try resolveCodexSelection(gpa, .full, null, null);
    defer sel.deinit();

    // 11a. archive-fail -> lifecycle = closing, release_confirmed = false, resume refused -> retry succeeds!
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);

        var s = try sb.makeStore(gpa);
        defer s.deinit();

        var sid: types.SessionId = undefined;
        var dir_path: []u8 = undefined;
        defer gpa.free(dir_path);

        {
            var sess = try s.start(io, gpa, .{ .selection = &sel, .workdir = sb.workdir });
            defer sess.deinit(io);
            sid = sess.sessionId();
            dir_path = try gpa.dupe(u8, sess.sessionDirPath());

            var rep = try sess.runTurn(io, gpa, .{ .prompt = "turn before archive fail", .access = .full });
            defer rep.deinit();
            try testing.expectEqual(types.OutcomeKind.completed, rep.outcome.kind());
        }

        // Inject archive failure.
        try sb.writeCodexFile(io, gpa, "archive_mode", "fail\n");
        {
            var crep = try s.closeSession(io, gpa, &sid, .{});
            defer crep.deinit();
            try testing.expect(!crep.already_closed);
            try testing.expect(!crep.release_confirmed);
            try testing.expect(crep.warning != null);
            try testing.expect(std.mem.indexOf(u8, crep.warning.?, "simulated archive failure") != null);
        }

        // Disk persists `lifecycle == .closing` and `release_confirmed == false`; resume refused.
        {
            var disk = try readDiskRecord(io, gpa, dir_path);
            defer disk.arena.deinit();
            try testing.expectEqual(types.Lifecycle.closing, disk.record.lifecycle);
            try testing.expect(!disk.record.release_confirmed);
        }
        try testing.expectError(error.SessionClosed, s.resumeSession(io, gpa, &sid, .{}));

        // Archive recovers -> retryable close succeeds and transitions to `closed`!
        try sb.deleteCodexFile(io, gpa, "archive_mode");
        {
            var crep2 = try s.closeSession(io, gpa, &sid, .{});
            defer crep2.deinit();
            try testing.expect(!crep2.already_closed);
            try testing.expect(crep2.release_confirmed);
            try testing.expect(crep2.warning == null);
        }

        var disk2 = try readDiskRecord(io, gpa, dir_path);
        defer disk2.arena.deinit();
        try testing.expectEqual(types.Lifecycle.closed, disk2.record.lifecycle);
        try testing.expect(disk2.record.release_confirmed);
    }

    // 11b. `native_id == null` close skips archive completely and sets `release_confirmed == true`.
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);

        var s = try sb.makeStore(gpa);
        defer s.deinit();

        var sess = try s.start(io, gpa, .{ .selection = &sel, .workdir = sb.workdir });
        defer sess.deinit(io);

        var crep = try sess.close(io, gpa, .{});
        defer crep.deinit();
        try testing.expect(!crep.already_closed);
        try testing.expect(crep.release_confirmed);
        try testing.expect(crep.warning == null);
        try testing.expectEqual(types.Lifecycle.closed, sess.record().lifecycle);
        try testing.expect(!(try sb.codexFileExists(io, gpa, "calls")));
    }

    // 11c. Deleted-workdir close falls back to `codex_home` cwd and succeeds.
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);

        var s = try sb.makeStore(gpa);
        defer s.deinit();

        var sid: types.SessionId = undefined;
        {
            var sess = try s.start(io, gpa, .{ .selection = &sel, .workdir = sb.workdir });
            defer sess.deinit(io);
            sid = sess.sessionId();

            var rep = try sess.runTurn(io, gpa, .{ .prompt = "before workdir deletion", .access = .full });
            defer rep.deinit();
            try testing.expectEqual(types.OutcomeKind.completed, rep.outcome.kind());
        }

        // Delete the workdir completely before closing!
        try std.Io.Dir.cwd().deleteDir(io, sb.workdir);

        var crep = try s.closeSession(io, gpa, &sid, .{});
        defer crep.deinit();
        try testing.expect(!crep.already_closed);
        try testing.expect(crep.release_confirmed);
        try testing.expect(crep.warning == null);
    }
}

// ============================================================================
// 12. P0 failed-final-checkpoint safety contract
// ============================================================================

test "session: P0 failed final checkpoint never silently leaves idle on disk" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sel = try resolveCodexSelection(gpa, .full, null, null);
    defer sel.deinit();

    // 12a. Pre-replace failure (`fail_replace = true, settle_only = true`) -> degrades to `.uncertain`,
    // disk stays `.running`, next resume recovers to `.uncertain` and refuses resume.
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);
        var s = try sb.makeStore(gpa);
        defer s.deinit();

        var sid: types.SessionId = undefined;
        var dir_path: []u8 = undefined;
        defer gpa.free(dir_path);

        {
            var sess = try s.start(io, gpa, .{ .selection = &sel, .workdir = sb.workdir });
            defer sess.deinit(io);
            sid = sess.sessionId();
            dir_path = try gpa.dupe(u8, sess.sessionDirPath());

            var hooks: store.FaultHooks = .{ .fail_replace = true, .settle_only = true };
            sess.setFaultHooks(&hooks);
            var rep = try sess.runTurn(io, gpa, .{
                .prompt = "fail replace",
                .access = .full,
            });
            defer rep.deinit();
            sess.setFaultHooks(null);

            try testing.expect(!rep.resumable);
            try testing.expectEqual(types.OutcomeKind.uncertain, rep.outcome.kind());
        }

        {
            var disk = try readDiskRecord(io, gpa, dir_path);
            defer disk.arena.deinit();
            try testing.expectEqual(types.TurnState.running, disk.record.state);
        }
        try testing.expectError(error.SessionUncertain, s.resumeSession(io, gpa, &sid, .{}));
    }

    // 12b. Post-replace `fsyncDir` failure (mask 0b01, settle_only = true) -> fallback atomic `.uncertain` succeeds ->
    // degrades to `.uncertain`, disk holds `.uncertain`, resume refused.
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);
        var s = try sb.makeStore(gpa);
        defer s.deinit();

        var sid: types.SessionId = undefined;
        var dir_path: []u8 = undefined;
        defer gpa.free(dir_path);

        {
            var sess = try s.start(io, gpa, .{ .selection = &sel, .workdir = sb.workdir });
            defer sess.deinit(io);
            sid = sess.sessionId();
            dir_path = try gpa.dupe(u8, sess.sessionDirPath());

            var hooks: store.FaultHooks = .{ .fail_dir_sync_mask = 0b01, .settle_only = true };
            sess.setFaultHooks(&hooks);
            var rep = try sess.runTurn(io, gpa, .{
                .prompt = "fail first dir sync",
                .access = .full,
            });
            defer rep.deinit();
            sess.setFaultHooks(null);

            try testing.expect(!rep.resumable);
            try testing.expectEqual(types.OutcomeKind.uncertain, rep.outcome.kind());
        }

        {
            var disk = try readDiskRecord(io, gpa, dir_path);
            defer disk.arena.deinit();
            try testing.expectEqual(types.TurnState.uncertain, disk.record.state);
        }
        try testing.expectError(error.SessionUncertain, s.resumeSession(io, gpa, &sid, .{}));
    }

    // 12c. Post-replace `fsyncDir` failure AND fallback `fsyncDir` failure (mask 0b11, settle_only = true) ->
    // returns `error.CheckpointFailed` (never silently returns `.uncertain` while `.idle` may be on disk).
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);
        var s = try sb.makeStore(gpa);
        defer s.deinit();

        var sess = try s.start(io, gpa, .{ .selection = &sel, .workdir = sb.workdir });
        defer sess.deinit(io);

        var hooks: store.FaultHooks = .{ .fail_dir_sync_mask = 0b11, .settle_only = true };
        sess.setFaultHooks(&hooks);
        try testing.expectError(error.CheckpointFailed, sess.runTurn(io, gpa, .{
            .prompt = "fail both dir syncs",
            .access = .full,
        }));
        sess.setFaultHooks(null);
    }
}

// ============================================================================
// 13. Events write warning, partial-line, error-then-complete & unknown-event resilience
// ============================================================================

test "session: events.jsonl write failure warns without poisoning verdict; partial-line uncertain; error-then-complete and unknown-event complete" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sel = try resolveCodexSelection(gpa, .full, null, null);
    defer sel.deinit();

    // 13a. `events.jsonl` write failure latches `storage_warning` and keeps draining until `error.Closed`
    // without erasing `accepted` or poisoning a known `.completed` verdict.
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);
        var s = try sb.makeStore(gpa);
        defer s.deinit();

        var sess = try s.start(io, gpa, .{ .selection = &sel, .workdir = sb.workdir });
        defer sess.deinit(io);

        var hooks: store.FaultHooks = .{ .fail_events_append = true };
        sess.setFaultHooks(&hooks);
        defer sess.setFaultHooks(null);

        var meta: agent.TurnMeta = .{};
        var rep = try sess.runTurn(io, gpa, .{
            .prompt = "events write fails",
            .access = .full,
            .meta_out = &meta,
        });
        defer rep.deinit();

        try testing.expect(meta.storage_warning);
        try testing.expect(rep.resumable);
        try testing.expectEqual(types.OutcomeKind.completed, rep.outcome.kind());
        try testing.expectEqual(types.TurnState.idle, sess.record().state);
        try testing.expect(sess.record().last_outcome.?.accepted);
    }

    // 13b. `partial-line` settles uncertain and refuses resume.
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "mode", "partial-line\n");
        var s = try sb.makeStore(gpa);
        defer s.deinit();

        var sid: types.SessionId = undefined;
        {
            var sess = try s.start(io, gpa, .{ .selection = &sel, .workdir = sb.workdir });
            defer sess.deinit(io);
            sid = sess.sessionId();

            var rep = try sess.runTurn(io, gpa, .{ .prompt = "partial line", .access = .full });
            defer rep.deinit();
            try testing.expect(!rep.resumable);
            try testing.expectEqual(types.OutcomeKind.uncertain, rep.outcome.kind());
        }
        try testing.expectError(error.SessionUncertain, s.resumeSession(io, gpa, &sid, .{}));
    }

    // 13c. `error-then-complete` succeeds and preserves diagnostic event in `events.jsonl`.
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "mode", "error-then-complete\n");
        var s = try sb.makeStore(gpa);
        defer s.deinit();

        var sess = try s.start(io, gpa, .{ .selection = &sel, .workdir = sb.workdir });
        defer sess.deinit(io);

        var rep = try sess.runTurn(io, gpa, .{ .prompt = "transient error", .access = .full });
        defer rep.deinit();
        try testing.expectEqual(types.OutcomeKind.completed, rep.outcome.kind());
        try testing.expect(rep.resumable);

        var evs = try readDiskEvents(io, gpa, sess.sessionDirPath());
        defer evs.arena.deinit();
        var saw_diagnostic = false;
        for (evs.events) |row| {
            if (row.event == .diagnostic) saw_diagnostic = true;
        }
        try testing.expect(saw_diagnostic);
    }

    // 13d. `unknown-event` completes and preserves `custom.progress` verbatim in `events.jsonl` as `.raw_native`.
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "mode", "unknown-event\n");
        var s = try sb.makeStore(gpa);
        defer s.deinit();

        var sess = try s.start(io, gpa, .{ .selection = &sel, .workdir = sb.workdir });
        defer sess.deinit(io);

        var rep = try sess.runTurn(io, gpa, .{ .prompt = "unknown event", .access = .full });
        defer rep.deinit();
        try testing.expectEqual(types.OutcomeKind.completed, rep.outcome.kind());
        try testing.expect(rep.resumable);

        var evs = try readDiskEvents(io, gpa, sess.sessionDirPath());
        defer evs.arena.deinit();
        var saw_custom = false;
        for (evs.events) |row| {
            switch (row.event) {
                .raw_native => |rn| {
                    if (std.mem.eql(u8, rn.kind, "custom.progress")) {
                        try testing.expect(std.mem.indexOf(u8, rn.data_json, "\"working\"") != null);
                        saw_custom = true;
                    }
                },
                else => {},
            }
        }
        try testing.expect(saw_custom);
    }
}

// ============================================================================
// 14. Large-event (> 96 KiB) EventEnvelope lifetime, missing rollout pre-dispatch check,
//     and beginTurn durability failure
// ============================================================================

test "session: large-event EventEnvelope survives turn teardown, missing rollout fails pre-dispatch, beginTurn fault blocks spawn" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sel = try resolveCodexSelection(gpa, .full, null, null);
    defer sel.deinit();

    // 14a. > 96 KiB agent_message exceeds Fold's 64 KiB scratch retain limit (delivered via pass_env).
    // Retained EventEnvelopes must remain byte-for-byte valid after scratch reset and session teardown.
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);

        const big_answer = try gpa.alloc(u8, 96 * 1024);
        defer gpa.free(big_answer);
        @memset(big_answer, 'Z');
        try sb.parent_env.put("FAKE_CODEX_ANSWER", big_answer);

        var s = try Store.init(gpa, sb.state_root, .{
            .program = build_options.fake_codex_bin,
            .codex_home = sb.codex_home,
            .parent_env = &sb.parent_env,
            .pass_env = &.{"FAKE_CODEX_ANSWER"},
            .interrupt_grace_ms = 250,
            .post_exit_drain_ms = 250,
            .canceled_drain_ms = 100,
        });
        defer s.deinit();

        const Catcher = struct {
            text_env: ?EventEnvelope = null,
            done_env: ?EventEnvelope = null,

            fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
                if (self.text_env) |*env| env.deinit(alloc);
                if (self.done_env) |*env| env.deinit(alloc);
            }

            fn run(task_io: std.Io, task_gpa: std.mem.Allocator, st: *EventStream, out: *@This()) !void {
                while (true) {
                    var env = st.next(task_io) catch |err| switch (err) {
                        error.Closed => break,
                        error.Canceled => return err,
                    };
                    if (env.event == .text_delta) {
                        if (out.text_env) |*old| old.deinit(task_gpa);
                        out.text_env = env;
                    } else if (env.event == .step_ended) {
                        if (out.done_env) |*old| old.deinit(task_gpa);
                        out.done_env = env;
                    } else {
                        env.deinit(task_gpa);
                    }
                }
            }
        };
        var catcher: Catcher = .{};
        defer catcher.deinit(gpa);

        var sid: types.SessionId = undefined;
        var rollout_rel: []u8 = undefined;
        defer gpa.free(rollout_rel);

        {
            var sess = try s.start(io, gpa, .{ .selection = &sel, .workdir = sb.workdir });
            defer sess.deinit(io);
            sid = sess.sessionId();

            var ev_buf: [32]EventEnvelope = undefined;
            var stream = EventStream.init(gpa, &ev_buf);
            defer stream.deinit(io);

            var catch_fut = try io.concurrent(Catcher.run, .{ io, gpa, &stream, &catcher });

            var rep = sess.runTurn(io, gpa, .{
                .prompt = "large payload",
                .access = .full,
                .events = &stream,
            }) catch |err| {
                _ = catch_fut.cancel(io) catch {};
                return err;
            };
            defer rep.deinit();
            try catch_fut.await(io);

            switch (rep.outcome) {
                .completed => |c| try testing.expectEqualStrings(big_answer, c.output),
                else => return error.TestUnexpectedResult,
            }
            rollout_rel = try gpa.dupe(u8, sess.record().rolloutRelpath().?);
        }

        // Verify retained large EventEnvelope survived subsequent step_ended + session.deinit().
        try testing.expect(catcher.text_env != null);
        try testing.expect(catcher.done_env != null);
        try testing.expectEqualStrings(big_answer, catcher.text_env.?.event.text_delta.text);

        // 14b. Delete rollout from disk before resume -> runTurn fails pre-dispatch without incrementing turn_count or spawning!
        const rollout_full = try std.fs.path.join(gpa, &.{ sb.codex_home, "sessions", rollout_rel });
        defer gpa.free(rollout_full);
        try std.Io.Dir.cwd().deleteFile(io, rollout_full);

        const calls_before = try sb.readCodexFile(io, gpa, "calls");
        defer gpa.free(calls_before);
        try testing.expectEqual(@as(usize, 1), countLines(calls_before));

        {
            var sess = try s.resumeSession(io, gpa, &sid, .{});
            defer sess.deinit(io);

            var rep = try sess.runTurn(io, gpa, .{ .prompt = "missing rollout turn", .access = .full });
            defer rep.deinit();
            try testing.expectEqual(types.OutcomeKind.failed, rep.outcome.kind());
            try testing.expect(rep.resumable);
            try testing.expectEqual(@as(u64, 1), sess.record().turn_count);
            try testing.expectEqual(types.TurnState.idle, sess.record().state);
        }

        const calls_after = try sb.readCodexFile(io, gpa, "calls");
        defer gpa.free(calls_after);
        try testing.expectEqual(@as(usize, 1), countLines(calls_after));
    }

    // 14c. If `beginTurn` checkpoint fails before dispatch, Codex is NEVER spawned!
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);
        var s = try sb.makeStore(gpa);
        defer s.deinit();

        var sess = try s.start(io, gpa, .{ .selection = &sel, .workdir = sb.workdir });
        defer sess.deinit(io);

        var hooks: store.FaultHooks = .{ .fail_replace = true };
        sess.setFaultHooks(&hooks);
        try testing.expectError(error.IoError, sess.runTurn(io, gpa, .{ .prompt = "blocked by checkpoint", .access = .full }));
        sess.setFaultHooks(null);

        try testing.expectEqual(types.TurnState.idle, sess.record().state);
        try testing.expectEqual(@as(u64, 0), sess.record().turn_count);
        try testing.expect(!(try sb.codexFileExists(io, gpa, "calls")));
    }
}

// ============================================================================
// 15. SessionStore.initFromOptions, missing CODEX_HOME canonicalization, EffortAssertion, SessionStore.open
// ============================================================================

test "session: SessionStore.initFromOptions, missing codex_home canonicalization, EffortAssertion.fromRaw, and SessionStore.open" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    // EffortAssertion.fromRaw
    try testing.expectEqual(agent.EffortAssertion.unspecified, try agent.EffortAssertion.fromRaw(null));
    try testing.expectEqual(agent.EffortAssertion.none_set, try agent.EffortAssertion.fromRaw(""));
    try testing.expectEqual(agent.EffortAssertion{ .value = .xhigh }, try agent.EffortAssertion.fromRaw("xhigh"));
    try testing.expectError(error.InvalidEffort, agent.EffortAssertion.fromRaw("ultra-bogus"));

    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    // Point CODEX_HOME to a non-existent nested subdirectory; Store.start must canonicalize it cleanly.
    const future_codex_home = try std.fs.path.join(gpa, &.{ sb.root, "not_yet_created", "codex" });
    defer gpa.free(future_codex_home);

    var s = try Store.initFromOptions(gpa, .{
        .env_state_dir = sb.state_root,
        .home_dir = sb.root,
    }, .{
        .program = build_options.fake_codex_bin,
        .codex_home = future_codex_home,
        .parent_env = &sb.parent_env,
    });
    defer s.deinit();
    try testing.expectEqualStrings(sb.state_root, s.stateRoot());

    var sel = try resolveCodexSelection(gpa, .full, null, null);
    defer sel.deinit();

    var sid: types.SessionId = undefined;
    {
        var sess = try s.start(io, gpa, .{
            .selection = &sel,
            .workdir = sb.workdir,
        });
        defer sess.deinit(io);
        sid = sess.sessionId();
        try testing.expectEqualStrings(future_codex_home, sess.record().codexHome().?);

        var rep = try sess.runTurn(io, gpa, .{ .prompt = "create codex_home on fly", .access = .full });
        defer rep.deinit();
        try testing.expectEqual(types.OutcomeKind.completed, rep.outcome.kind());
    }

    // Store.open(.inspect) opens under exclusive lock for inspection.
    {
        var inspected = try s.open(io, gpa, &sid, .inspect);
        defer inspected.deinit(io);
        try testing.expectEqual(@as(u64, 1), inspected.record().turn_count);
        try testing.expect(inspected.isResumable());
    }
}

// ============================================================================
// 16. Regression tests: monotonic accepted on events write failure, post-dispatch error,
//     invalid UTF-8 / oversized diagnostics, archive timeout stop_reason, bypass harness args
// ============================================================================

test "session: monotonic accepted preserved on uncertain crash even when events.jsonl write fails" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);
    try sb.writeCodexFile(io, gpa, "mode", "crash-after-thread\n");

    var s = try sb.makeStore(gpa);
    defer s.deinit();

    var sel = try resolveCodexSelection(gpa, .full, null, null);
    defer sel.deinit();

    var sid: types.SessionId = undefined;
    var dir_path: []u8 = undefined;
    {
        var sess = try s.start(io, gpa, .{ .selection = &sel, .workdir = sb.workdir });
        defer sess.deinit(io);
        sid = sess.sessionId();
        dir_path = try gpa.dupe(u8, sess.sessionDirPath());

        // Inject events.jsonl append fault so the drain loop hits storage warning during the turn.
        var hooks: store.FaultHooks = .{ .fail_events_append = true };
        sess.setFaultHooks(&hooks);
        defer sess.setFaultHooks(null);

        var meta: agent.TurnMeta = .{};
        var rep = try sess.runTurn(io, gpa, .{
            .prompt = "crash after thread with events fault",
            .access = .full,
            .meta_out = &meta,
        });
        defer rep.deinit();

        try testing.expect(meta.storage_warning);
        try testing.expectEqual(types.TurnState.uncertain, sess.record().state);
        switch (rep.outcome) {
            .uncertain => |u| try testing.expect(u.accepted),
            else => return error.TestUnexpectedResult,
        }
    }
    defer gpa.free(dir_path);

    // Disk must hold `.uncertain` with monotonic `accepted == true` and `native_id` preserved.
    var disk = try readDiskRecord(io, gpa, dir_path);
    defer disk.arena.deinit();
    try testing.expectEqual(types.TurnState.uncertain, disk.record.state);
    try testing.expect(disk.record.active_turn == null);
    try testing.expect(disk.record.native_id != null);
    try testing.expect(disk.record.last_outcome != null);
    try testing.expect(disk.record.last_outcome.?.accepted);

    // Subsequent resume is refused; close succeeds cleanly.
    try testing.expectError(error.SessionUncertain, s.resumeSession(io, gpa, &sid, .{}));
    try sb.writeCodexFile(io, gpa, "mode", "ok\n");
    var close_rep = try s.closeSession(io, gpa, &sid, .{});
    defer close_rep.deinit();
    try testing.expect(close_rep.release_confirmed);
}

test "session: post-dispatch transport error settles uncertain on resume and blocks replay" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    var sel = try resolveCodexSelection(gpa, .full, null, null);
    defer sel.deinit();

    var good_store = try sb.makeStore(gpa);
    defer good_store.deinit();

    var sid: types.SessionId = undefined;
    {
        var sess = try good_store.start(io, gpa, .{ .selection = &sel, .workdir = sb.workdir });
        defer sess.deinit(io);
        sid = sess.sessionId();

        var rep1 = try sess.runTurn(io, gpa, .{ .prompt = "turn 1", .access = .full });
        defer rep1.deinit();
        try testing.expectEqual(types.OutcomeKind.completed, rep1.outcome.kind());
    }

    // Turn 2 hits a post-exec poll transport error -> MUST settle `.uncertain`, NEVER `.idle`!
    {
        const faults: proc.FaultHooks = .{ .fail_poll_after_exec = true };
        var fault_store = try Store.init(gpa, sb.state_root, .{
            .program = build_options.fake_codex_bin,
            .codex_home = sb.codex_home,
            .parent_env = &sb.parent_env,
            .interrupt_grace_ms = 50,
            .canceled_drain_ms = 20,
            .proc_faults = &faults,
        });
        defer fault_store.deinit();

        var sess = try fault_store.resumeSession(io, gpa, &sid, .{});
        defer sess.deinit(io);

        var rep2 = try sess.runTurn(io, gpa, .{ .prompt = "turn 2 post-exec poll failure", .access = .full });
        defer rep2.deinit();
        try testing.expect(!rep2.resumable);
        try testing.expectEqual(types.OutcomeKind.uncertain, rep2.outcome.kind());
        try testing.expectEqual(types.TurnState.uncertain, sess.record().state);
    }

    // Replay is refused!
    try testing.expectError(error.SessionUncertain, good_store.resumeSession(io, gpa, &sid, .{}));
}

test "session: invalid UTF-8 stderr, oversized error.message, archive timeout stop_reason, and harness-arg bypass protection" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sel = try resolveCodexSelection(gpa, .full, null, null);
    defer sel.deinit();

    // 1. invalid-utf8-stderr settles cleanly as `.uncertain` (NOT CorruptSession!) and closes.
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "mode", "invalid-utf8-stderr\n");

        var s = try sb.makeStore(gpa);
        defer s.deinit();

        var sid: types.SessionId = undefined;
        {
            var sess = try s.start(io, gpa, .{ .selection = &sel, .workdir = sb.workdir });
            defer sess.deinit(io);
            sid = sess.sessionId();

            var rep = try sess.runTurn(io, gpa, .{ .prompt = "bad utf8 stderr", .access = .full });
            defer rep.deinit();
            try testing.expectEqual(types.OutcomeKind.uncertain, rep.outcome.kind());
            try testing.expect(std.unicode.utf8ValidateSlice(rep.outcome.uncertain.reason));
            try testing.expectEqual(types.TurnState.uncertain, sess.record().state);
        }

        try sb.writeCodexFile(io, gpa, "mode", "ok\n");
        var close_rep = try s.closeSession(io, gpa, &sid, .{});
        defer close_rep.deinit();
        try testing.expect(close_rep.release_confirmed);
    }

    // 2. oversized-error-event (> 1 MiB) settles cleanly with bounded reason and reopens/closes cleanly.
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "mode", "oversized-error-event\n");

        var s = try sb.makeStore(gpa);
        defer s.deinit();

        var sid: types.SessionId = undefined;
        {
            var sess = try s.start(io, gpa, .{ .selection = &sel, .workdir = sb.workdir });
            defer sess.deinit(io);
            sid = sess.sessionId();

            var rep = try sess.runTurn(io, gpa, .{ .prompt = "huge error event", .access = .full });
            defer rep.deinit();
            try testing.expectEqual(types.OutcomeKind.uncertain, rep.outcome.kind());
            try testing.expect(rep.outcome.uncertain.reason.len <= codex_cli.MAX_REASON_BYTES);
        }

        try sb.writeCodexFile(io, gpa, "mode", "ok\n");
        var close_rep = try s.closeSession(io, gpa, &sid, .{});
        defer close_rep.deinit();
        try testing.expect(close_rep.release_confirmed);
    }

    // 3. Session.close timeout propagates CloseReport.stop_reason == .timed_out.
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);

        var s = try sb.makeStore(gpa);
        defer s.deinit();

        var sid: types.SessionId = undefined;
        {
            var sess = try s.start(io, gpa, .{ .selection = &sel, .workdir = sb.workdir });
            defer sess.deinit(io);
            sid = sess.sessionId();

            var rep = try sess.runTurn(io, gpa, .{ .prompt = "complete before archive hang", .access = .full });
            defer rep.deinit();
            try testing.expectEqual(types.OutcomeKind.completed, rep.outcome.kind());
        }

        try sb.writeCodexFile(io, gpa, "archive_mode", "hang\n");
        var close_rep = try s.closeSession(io, gpa, &sid, .{ .timeout_ms = 150 });
        defer close_rep.deinit();
        try testing.expect(!close_rep.release_confirmed);
        try testing.expectEqual(@as(?types.CloseStopReason, .timed_out), close_rep.stop_reason);
    }

    // 4. Store.start rejects bypass harness-arg forms for direct library callers.
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);

        var s = try sb.makeStore(gpa);
        defer s.deinit();

        const bypasses = [_][]const []const u8{
            &.{"-c=sandbox_mode=read-only"},
            &.{ "-c", "\"approval_policy\"=never" },
            &.{ "-c", "model=gpt-5" },
            &.{"-c"},
        };
        for (bypasses) |bad_args| {
            var manual_sel = sel;
            manual_sel.harness_args = bad_args;
            try testing.expectError(error.ForbiddenHarnessArg, s.start(io, gpa, .{
                .selection = &manual_sel,
                .workdir = sb.workdir,
            }));
        }
    }
}

test "session: stateless per-turn access (never stored in session.json, explicit per turn)" {
    if (builtin.os.tag != .linux) return;
    const gpa = testing.allocator;
    const io = testing.io;

    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    var s = try sb.makeStore(gpa);
    defer s.deinit();

    var sel = try resolveCodexSelection(gpa, .workspace, null, null);
    defer sel.deinit();

    var session_id: types.SessionId = undefined;
    var session_dir_path: []u8 = undefined;
    defer gpa.free(session_dir_path);

    // Turn 1: fresh turn with explicit `.workspace` access.
    {
        var sess = try s.start(io, gpa, .{ .selection = &sel, .workdir = sb.workdir });
        defer sess.deinit(io);
        session_id = sess.sessionId();
        session_dir_path = try gpa.dupe(u8, sess.sessionDirPath());

        var rep = try sess.runTurn(io, gpa, .{
            .prompt = "turn 1 workspace",
            .access = sel.access,
        });
        defer rep.deinit();
        try testing.expectEqual(types.OutcomeKind.completed, rep.outcome.kind());
    }

    // Turn 2: resume with explicit `.full` (NOT sticky to turn 1's `.workspace`).
    {
        var sess = try s.resumeSession(io, gpa, &session_id, .{});
        defer sess.deinit(io);

        var rep = try sess.runTurn(io, gpa, .{ .prompt = "turn 2 full", .access = .full });
        defer rep.deinit();
        try testing.expectEqual(types.OutcomeKind.completed, rep.outcome.kind());
    }

    // Turn 3: resume with explicit `.@"read-only"`.
    {
        var sess = try s.resumeSession(io, gpa, &session_id, .{});
        defer sess.deinit(io);

        var rep = try sess.runTurn(io, gpa, .{
            .prompt = "turn 3 read-only",
            .access = .@"read-only",
        });
        defer rep.deinit();
        try testing.expectEqual(types.OutcomeKind.completed, rep.outcome.kind());
    }

    // Turn 4 & 5: reopen and supply `.workspace` then `.full` explicitly.
    {
        var sess = try s.resumeSession(io, gpa, &session_id, .{});
        defer sess.deinit(io);

        var rep4 = try sess.runTurn(io, gpa, .{
            .prompt = "turn 4 workspace",
            .access = .workspace,
        });
        defer rep4.deinit();
        try testing.expectEqual(types.OutcomeKind.completed, rep4.outcome.kind());

        var rep5 = try sess.runTurn(io, gpa, .{
            .prompt = "turn 5 full",
            .access = .full,
        });
        defer rep5.deinit();
        try testing.expectEqual(types.OutcomeKind.completed, rep5.outcome.kind());
    }

    // session.json must have turn_count == 5 and NO "access" field.
    {
        var disk = try readDiskRecord(io, gpa, session_dir_path);
        defer disk.arena.deinit();
        try testing.expectEqual(@as(u64, 5), disk.record.turn_count);

        const sjson_path = try std.fs.path.join(gpa, &.{ session_dir_path, store.SESSION_JSON_NAME });
        defer gpa.free(sjson_path);
        const raw_sjson = try std.Io.Dir.cwd().readFileAlloc(io, sjson_path, gpa, .limited(store.MAX_SESSION_JSON_BYTES));
        defer gpa.free(raw_sjson);
        try testing.expect(std.mem.indexOf(u8, raw_sjson, "\"access\"") == null);
    }

    // Opening turn with harness_args must still reject non-full TurnOptions.access pre-dispatch.
    {
        var full_sel = try resolveCodexSelection(gpa, .full, null, "--enable web_search");
        defer full_sel.deinit();

        var sess = try s.start(io, gpa, .{ .selection = &full_sel, .workdir = sb.workdir });
        defer sess.deinit(io);

        try testing.expectError(error.HarnessArgsRequiresFullAccess, sess.runTurn(io, gpa, .{
            .prompt = "blocked opening turn",
            .access = .workspace,
        }));
        try testing.expectEqual(@as(u64, 0), sess.record().turn_count);
    }

    // Verify exact sandbox flags across all 5 turns.
    {
        const trace = try sb.readCodexFile(io, gpa, "trace.jsonl");
        defer gpa.free(trace);

        var ta = std.heap.ArenaAllocator.init(gpa);
        defer ta.deinit();
        const a = ta.allocator();

        const argv0 = try parseTraceLineArgv(a, trace, 0);
        try testing.expect(argvContains(argv0, "--sandbox"));
        try testing.expect(argvContains(argv0, "workspace-write"));
        try testing.expect(argvContains(argv0, "approval_policy=never"));
        try testing.expect(!argvContains(argv0, "resume"));

        const argv1 = try parseTraceLineArgv(a, trace, 1);
        try testing.expect(argvContains(argv1, "--sandbox"));
        try testing.expect(argvContains(argv1, "danger-full-access"));
        try testing.expect(!argvContains(argv1, "workspace-write"));
        try testing.expect(argvContains(argv1, "approval_policy=never"));
        try testing.expect(argvContains(argv1, "resume"));

        const argv2 = try parseTraceLineArgv(a, trace, 2);
        try testing.expect(argvContains(argv2, "--sandbox"));
        try testing.expect(argvContains(argv2, "read-only"));
        try testing.expect(!argvContains(argv2, "workspace-write"));
        try testing.expect(argvContains(argv2, "approval_policy=never"));
        try testing.expect(argvContains(argv2, "resume"));

        const argv3 = try parseTraceLineArgv(a, trace, 3);
        try testing.expect(argvContains(argv3, "--sandbox"));
        try testing.expect(argvContains(argv3, "workspace-write"));
        try testing.expect(!argvContains(argv3, "read-only"));
        try testing.expect(argvContains(argv3, "approval_policy=never"));
        try testing.expect(argvContains(argv3, "resume"));

        const argv4 = try parseTraceLineArgv(a, trace, 4);
        try testing.expect(argvContains(argv4, "--sandbox"));
        try testing.expect(argvContains(argv4, "danger-full-access"));
        try testing.expect(!argvContains(argv4, "workspace-write"));
        try testing.expect(argvContains(argv4, "approval_policy=never"));
        try testing.expect(argvContains(argv4, "resume"));
    }
}

// ============================================================================
// 17. Mid-turn OOM settlement preserves `accepted` and `native_id` on disk
// ============================================================================

const SessionOomTrigger = enum {
    on_running_identity,
    on_running_accepted,
};

const OneShotSessionOomAllocator = struct {
    child: std.mem.Allocator,
    trigger: SessionOomTrigger,
    target_session: ?*const Session = null,
    triggered: std.atomic.Value(bool) = .init(false),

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

    fn shouldFail(self: *@This()) bool {
        const sess = self.target_session orelse return false;
        if (self.triggered.load(.acquire)) return false;
        const rec = sess.record();
        const ready = switch (self.trigger) {
            .on_running_identity => rec.state == .running,
            .on_running_accepted => rec.state == .running and rec.native_id != null and sess.handle.events_offset > 0,
        };
        if (!ready) return false;
        return self.triggered.cmpxchgStrong(false, true, .acq_rel, .acquire) == null;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.shouldFail()) return null;
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

test "session: mid-turn OOM preserves captured TurnReport native_id and accepted on disk" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sel = try resolveCodexSelection(gpa, .full, null, null);
    defer sel.deinit();

    // 17a. OOM inside `recordNativeIdentity` (before `native_id` is written to disk):
    // `defer` cancels `turn_fut` and captures `TurnReport` so `errdefer` settles `.uncertain`
    // with `native_id` and `continuation` preserved on disk!
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "mode", "hang\n");
        try sb.writeCodexFile(io, gpa, "retain_ms", "15000\n");

        var s = try sb.makeStore(gpa);
        defer s.deinit();

        var oom: OneShotSessionOomAllocator = .{
            .child = gpa,
            .trigger = .on_running_identity,
        };

        var sid: types.SessionId = undefined;
        var dir_path: ?[]u8 = null;
        defer if (dir_path) |p| gpa.free(p);
        {
            var sess = try s.start(io, oom.allocator(), .{
                .selection = &sel,
                .workdir = sb.workdir,
            });
            defer sess.deinit(io);
            sid = sess.sessionId();
            dir_path = try gpa.dupe(u8, sess.sessionDirPath());

            oom.target_session = &sess;
            defer oom.target_session = null;

            try testing.expectError(error.OutOfMemory, sess.runTurn(io, gpa, .{
                .prompt = "oom on recordNativeIdentity",
                .access = .full,
                .idle_timeout_ms = 5000,
            }));
            try testing.expect(oom.triggered.load(.acquire));
            try testing.expectEqual(types.TurnState.uncertain, sess.record().state);
        }

        var disk = try readDiskRecord(io, gpa, dir_path.?);
        defer disk.arena.deinit();
        try testing.expectEqual(types.TurnState.uncertain, disk.record.state);
        try testing.expect(disk.record.active_turn == null);
        try testing.expect(disk.record.native_id != null);
        try testing.expect(disk.record.continuation != null);
        try testing.expect(disk.record.continuation.?.nativeId() != null);
        try testing.expectEqualStrings(disk.record.native_id.?, disk.record.continuation.?.nativeId().?);

        try testing.expectError(error.SessionUncertain, s.resumeSession(io, gpa, &sid, .{}));
        try sb.writeCodexFile(io, gpa, "mode", "ok\n");
        var close_rep = try s.closeSession(io, gpa, &sid, .{});
        defer close_rep.deinit();
        try testing.expect(close_rep.release_confirmed);
    }

    // 17b. OOM inside `markTurnAccepted` (after `step_started` observed):
    // `errdefer` cancels `turn_fut` and settles `.uncertain` preserving BOTH `accepted == true`
    // and `native_id` on disk!
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "mode", "hang\n");
        try sb.writeCodexFile(io, gpa, "retain_ms", "15000\n");

        var s = try sb.makeStore(gpa);
        defer s.deinit();

        var oom: OneShotSessionOomAllocator = .{
            .child = gpa,
            .trigger = .on_running_accepted,
        };

        var sid: types.SessionId = undefined;
        var dir_path: ?[]u8 = null;
        defer if (dir_path) |p| gpa.free(p);
        {
            var sess = try s.start(io, oom.allocator(), .{
                .selection = &sel,
                .workdir = sb.workdir,
            });
            defer sess.deinit(io);
            sid = sess.sessionId();
            dir_path = try gpa.dupe(u8, sess.sessionDirPath());

            oom.target_session = &sess;
            defer oom.target_session = null;

            try testing.expectError(error.OutOfMemory, sess.runTurn(io, gpa, .{
                .prompt = "oom on markTurnAccepted",
                .access = .full,
                .idle_timeout_ms = 5000,
            }));
            try testing.expect(oom.triggered.load(.acquire));
            try testing.expectEqual(types.TurnState.uncertain, sess.record().state);
        }

        var disk = try readDiskRecord(io, gpa, dir_path.?);
        defer disk.arena.deinit();
        try testing.expectEqual(types.TurnState.uncertain, disk.record.state);
        try testing.expect(disk.record.active_turn == null);
        try testing.expect(disk.record.native_id != null);
        try testing.expect(disk.record.last_outcome != null);
        try testing.expect(disk.record.last_outcome.?.accepted);

        try testing.expectError(error.SessionUncertain, s.resumeSession(io, gpa, &sid, .{}));
        try sb.writeCodexFile(io, gpa, "mode", "ok\n");
        var close_rep = try s.closeSession(io, gpa, &sid, .{});
        defer close_rep.deinit();
        try testing.expect(close_rep.release_confirmed);
    }
}

// ============================================================================
// 18. Identity persistence failure aborts child immediately & withholds session_bound
// ============================================================================

test "session: recordNativeIdentity failure aborts child immediately without persisting or forwarding session_bound" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);
    try sb.writeCodexFile(io, gpa, "mode", "hang\n");
    try sb.writeCodexFile(io, gpa, "retain_ms", "15000\n");

    var s = try sb.makeStore(gpa);
    defer s.deinit();

    var sel = try resolveCodexSelection(gpa, .full, null, null);
    defer sel.deinit();

    var sid: types.SessionId = undefined;
    var dir_path: []u8 = undefined;
    var forwarded_count: usize = 0;
    var forwarded_session_bound: bool = false;

    {
        var sess = try s.start(io, gpa, .{
            .selection = &sel,
            .workdir = sb.workdir,
        });
        defer sess.deinit(io);
        sid = sess.sessionId();
        dir_path = try gpa.dupe(u8, sess.sessionDirPath());

        // Bit 0 (`beginTurn`) = 0 (succeeds); bit 1 (`recordNativeIdentity`) = 1 (fails);
        // bit 2 (`settleTurn`) = 0 (succeeds).
        var hooks: store.FaultHooks = .{ .fail_dir_sync_mask = 0b010 };
        sess.setFaultHooks(&hooks);
        defer sess.setFaultHooks(null);

        var ev_buf: [16]EventEnvelope = undefined;
        var stream = EventStream.init(gpa, &ev_buf);
        defer stream.deinit(io);

        const CountTask = struct {
            fn run(
                task_io: std.Io,
                task_gpa: std.mem.Allocator,
                st: *EventStream,
                total_out: *usize,
                bound_out: *bool,
            ) void {
                while (true) {
                    var env = st.next(task_io) catch break;
                    defer env.deinit(task_gpa);
                    total_out.* += 1;
                    if (env.event == .session_bound) bound_out.* = true;
                }
            }
        };

        var drain_fut = try io.concurrent(CountTask.run, .{ io, gpa, &stream, &forwarded_count, &forwarded_session_bound });

        const t0 = std.Io.Clock.awake.now(io);
        var rep = sess.runTurn(io, gpa, .{
            .prompt = "fail identity persist",
            .access = .full,
            .events = &stream,
        }) catch |err| {
            _ = drain_fut.cancel(io);
            return err;
        };
        defer rep.deinit();
        const elapsed_ms = @divTrunc(std.Io.Clock.awake.now(io).nanoseconds - t0.nanoseconds, std.time.ns_per_ms);
        drain_fut.await(io);

        // Child must be canceled immediately instead of waiting for 15s hang.
        try testing.expect(elapsed_ms < 2500);
        try testing.expect(!rep.resumable);
        switch (rep.outcome) {
            .uncertain => |u| try testing.expect(std.mem.indexOf(u8, u.reason, "identity") != null),
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(types.TurnState.uncertain, sess.record().state);
    }
    defer gpa.free(dir_path);

    // Caller stream MUST NOT have observed `.session_bound` (nor any subsequent events).
    try testing.expect(!forwarded_session_bound);
    try testing.expectEqual(@as(usize, 0), forwarded_count);

    // `events.jsonl` MUST NOT contain `.session_bound`.
    {
        var disk_ev = try readDiskEvents(io, gpa, dir_path);
        defer disk_ev.arena.deinit();
        try testing.expectEqual(@as(usize, 0), disk_ev.events.len);
    }

    // `session.json` settled `.uncertain` and subsequent resume is refused.
    {
        var disk = try readDiskRecord(io, gpa, dir_path);
        defer disk.arena.deinit();
        try testing.expectEqual(types.TurnState.uncertain, disk.record.state);
    }
    try testing.expectError(error.SessionUncertain, s.resumeSession(io, gpa, &sid, .{}));
}

// ============================================================================
// 19. markTurnAccepted failure surfaces storage_warning without dropping verdict
// ============================================================================

test "session: markTurnAccepted failure surfaces meta.storage_warning while preserving completed turn" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    var s = try sb.makeStore(gpa);
    defer s.deinit();

    var sel = try resolveCodexSelection(gpa, .full, null, null);
    defer sel.deinit();

    var sess = try s.start(io, gpa, .{
        .selection = &sel,
        .workdir = sb.workdir,
    });
    defer sess.deinit(io);

    // Bit 0 (`beginTurn`) = 0; bit 1 (`recordNativeIdentity`) = 0;
    // bit 2 (`markTurnAccepted`) = 1 (fails); bit 3 (`settleTurn`) = 0.
    var hooks: store.FaultHooks = .{ .fail_dir_sync_mask = 0b100 };
    sess.setFaultHooks(&hooks);
    defer sess.setFaultHooks(null);

    var meta: agent.TurnMeta = .{};
    var rep = try sess.runTurn(io, gpa, .{
        .prompt = "markTurnAccepted fault",
        .access = .full,
        .meta_out = &meta,
    });
    defer rep.deinit();

    try testing.expect(meta.storage_warning);
    try testing.expect(rep.resumable);
    try testing.expectEqual(types.OutcomeKind.completed, rep.outcome.kind());
    try testing.expectEqual(types.TurnState.idle, sess.record().state);

    var disk_ev = try readDiskEvents(io, gpa, sess.sessionDirPath());
    defer disk_ev.arena.deinit();
    try testing.expectEqual(@as(usize, 4), disk_ev.events.len);
}

// ============================================================================
// 20. Cancel during findRollout returns .canceled, not missing-rollout .failed
// ============================================================================

test "session: cancel during resumed findRollout returns canceled interruption instead of missing rollout" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    var s = try sb.makeStore(gpa);
    defer s.deinit();

    var sel = try resolveCodexSelection(gpa, .full, null, null);
    defer sel.deinit();

    var sid: types.SessionId = undefined;
    {
        var sess = try s.start(io, gpa, .{ .selection = &sel, .workdir = sb.workdir });
        defer sess.deinit(io);
        sid = sess.sessionId();

        var rep1 = try sess.runTurn(io, gpa, .{ .prompt = "turn 1 before cancel", .access = .full });
        defer rep1.deinit();
        try testing.expectEqual(types.OutcomeKind.completed, rep1.outcome.kind());
    }

    var sess = try s.resumeSession(io, gpa, &sid, .{});
    defer sess.deinit(io);

    var ready_buf: [1]u8 = undefined;
    var ready_q: std.Io.Queue(u8) = .init(&ready_buf);
    var hold_buf: [1]u8 = undefined;
    var hold_q: std.Io.Queue(u8) = .init(&hold_buf);

    var meta: agent.TurnMeta = .{};
    const CanceledResumeTask = struct {
        fn run(
            target: *Session,
            task_io: std.Io,
            task_gpa: std.mem.Allocator,
            ready: *std.Io.Queue(u8),
            hold: *std.Io.Queue(u8),
            meta_out: *agent.TurnMeta,
        ) agent.SessionError!types.TurnReport {
            ready.putOneUncancelable(task_io, 1) catch {};
            _ = hold.getOne(task_io) catch |err| switch (err) {
                error.Canceled => task_io.recancel(),
                error.Closed => {},
            };
            return target.runTurn(task_io, task_gpa, .{
                .prompt = "canceled during findRollout",
                .access = .full,
                .meta_out = meta_out,
            });
        }
    };

    var fut = try io.concurrent(CanceledResumeTask.run, .{ &sess, io, gpa, &ready_q, &hold_q, &meta });
    _ = try ready_q.getOne(io);
    var rep = try fut.cancel(io);
    defer rep.deinit();

    try testing.expectEqual(agent.HarnessInterruption.canceled, meta.interruption);
    try testing.expect(!meta.exec_confirmed);
    try testing.expect(rep.resumable);
    try testing.expectEqual(@as(u64, 1), sess.record().turn_count);
    try testing.expectEqual(types.TurnState.idle, sess.record().state);
    switch (rep.outcome) {
        .failed => |f| {
            try testing.expect(std.mem.indexOf(u8, f.reason, "canceled") != null);
            try testing.expect(std.mem.indexOf(u8, f.reason, "missing") == null);
        },
        else => return error.TestUnexpectedResult,
    }

    const calls = try sb.readCodexFile(io, gpa, "calls");
    defer gpa.free(calls);
    try testing.expectEqual(@as(usize, 1), countLines(calls));
}

// ============================================================================
// 21. Cancel during drain preserves teardown stderr diagnostics
// ============================================================================

test "session: cancel during drain persists and forwards teardown stderr diagnostics" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    const script_path = try std.fs.path.join(gpa, &.{ sb.root, "cancel_stderr_codex.sh" });
    defer gpa.free(script_path);
    const script_body =
        "#!/bin/sh\n" ++
        "printf '{\"type\":\"thread.started\",\"thread_id\":\"00000000-0000-4000-8000-000000000042\"}\\n'\n" ++
        "printf '{\"type\":\"turn.started\"}\\n'\n" ++
        "printf 'teardown-stderr-on-cancel\\n' >&2\n" ++
        "exec /bin/sleep 30\n";
    {
        const f = try std.Io.Dir.cwd().createFile(io, script_path, .{
            .truncate = true,
            .permissions = .fromMode(0o755),
        });
        defer f.close(io);
        try f.writeStreamingAll(io, script_body);
    }

    var s = try Store.init(gpa, sb.state_root, .{
        .program = script_path,
        .codex_home = sb.codex_home,
        .parent_env = &sb.parent_env,
        .interrupt_grace_ms = 100,
        .canceled_drain_ms = 50,
    });
    defer s.deinit();

    var sel = try resolveCodexSelection(gpa, .full, null, null);
    defer sel.deinit();

    var sess = try s.start(io, gpa, .{
        .selection = &sel,
        .workdir = sb.workdir,
    });
    defer sess.deinit(io);

    var ev_buf: [16]EventEnvelope = undefined;
    var stream = EventStream.init(gpa, &ev_buf);
    defer stream.deinit(io);

    var started_buf: [1]u8 = undefined;
    var started_q: std.Io.Queue(u8) = .init(&started_buf);

    var saw_forwarded_diag = false;
    const ConsumerTask = struct {
        fn run(
            task_io: std.Io,
            task_gpa: std.mem.Allocator,
            st: *EventStream,
            started: *std.Io.Queue(u8),
            diag_out: *bool,
        ) void {
            var notified = false;
            while (true) {
                var env = st.next(task_io) catch break;
                defer env.deinit(task_gpa);
                switch (env.event) {
                    .step_started => if (!notified) {
                        notified = true;
                        started.putOneUncancelable(task_io, 1) catch {};
                    },
                    .diagnostic => |d| {
                        if (std.mem.indexOf(u8, d.message, "teardown-stderr-on-cancel") != null) {
                            diag_out.* = true;
                        }
                    },
                    else => {},
                }
            }
        }
    };

    const TurnTask = struct {
        fn run(
            target: *Session,
            task_io: std.Io,
            task_gpa: std.mem.Allocator,
            st: *EventStream,
            meta_out: *agent.TurnMeta,
        ) agent.SessionError!types.TurnReport {
            return target.runTurn(task_io, task_gpa, .{
                .prompt = "cancel with stderr diag",
                .access = .full,
                .events = st,
                .meta_out = meta_out,
            });
        }
    };

    var meta: agent.TurnMeta = .{};
    var consumer_fut = try io.concurrent(ConsumerTask.run, .{ io, gpa, &stream, &started_q, &saw_forwarded_diag });
    var turn_fut = io.concurrent(TurnTask.run, .{ &sess, io, gpa, &stream, &meta }) catch |err| {
        stream.close(io);
        consumer_fut.await(io);
        return err;
    };

    _ = try started_q.getOne(io);
    var rep = try turn_fut.cancel(io);
    defer rep.deinit();
    consumer_fut.await(io);

    try testing.expectEqual(agent.HarnessInterruption.canceled, meta.interruption);
    try testing.expect(!rep.resumable);
    try testing.expectEqual(types.OutcomeKind.uncertain, rep.outcome.kind());
    try testing.expect(saw_forwarded_diag);

    var disk_ev = try readDiskEvents(io, gpa, sess.sessionDirPath());
    defer disk_ev.arena.deinit();
    var saw_disk_diag = false;
    for (disk_ev.events) |row| {
        switch (row.event) {
            .diagnostic => |d| {
                if (std.mem.indexOf(u8, d.message, "teardown-stderr-on-cancel") != null) {
                    saw_disk_diag = true;
                }
            },
            else => {},
        }
    }
    try testing.expect(saw_disk_diag);
}

// ============================================================================
// 22. Two-allocator EventStream forwarding (DebugAllocator + smp_allocator)
// ============================================================================

test "session: two-allocator opts.events forwarding satisfies EventEnvelope owner guard" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    const runTwoAllocCheck = struct {
        fn exec(
            check_io: std.Io,
            sb: *const Sandbox,
            turn_gpa: std.mem.Allocator,
            stream_gpa: std.mem.Allocator,
        ) !void {
            var s = try sb.makeStore(turn_gpa);
            defer s.deinit();

            var sel = try resolveCodexSelection(turn_gpa, .full, null, null);
            defer sel.deinit();

            var sess = try s.start(check_io, turn_gpa, .{
                .selection = &sel,
                .workdir = sb.workdir,
            });
            defer sess.deinit(check_io);

            var ev_buf: [16]EventEnvelope = undefined;
            var stream = EventStream.init(stream_gpa, &ev_buf);
            defer stream.deinit(check_io);

            var received: usize = 0;
            var owner_ok = true;
            const DrainTask = struct {
                fn run(
                    task_io: std.Io,
                    alloc: std.mem.Allocator,
                    st: *EventStream,
                    count_out: *usize,
                    ok_out: *bool,
                ) void {
                    while (true) {
                        var env = st.next(task_io) catch break;
                        if (!env.matchesOwner(alloc)) ok_out.* = false;
                        env.deinit(alloc);
                        count_out.* += 1;
                    }
                }
            };

            var drain_fut = try check_io.concurrent(DrainTask.run, .{ check_io, stream_gpa, &stream, &received, &owner_ok });
            var rep = sess.runTurn(check_io, turn_gpa, .{
                .prompt = "two allocators",
                .access = .full,
                .events = &stream,
            }) catch |err| {
                _ = drain_fut.cancel(check_io);
                return err;
            };
            defer rep.deinit();
            drain_fut.await(check_io);

            try testing.expectEqual(types.OutcomeKind.completed, rep.outcome.kind());
            try testing.expect(owner_ok);
            try testing.expectEqual(@as(usize, 4), received);
        }
    }.exec;

    // 22a. DebugAllocator for SessionStore/Session/runTurn + smp_allocator for EventStream.
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);

        var dbg: std.heap.DebugAllocator(.{ .thread_safe = true }) = .init;
        {
            errdefer _ = dbg.deinit();
            try runTwoAllocCheck(io, &sb, dbg.allocator(), std.heap.smp_allocator);
        }
        try testing.expectEqual(std.heap.Check.ok, dbg.deinit());
    }

    // 22b. smp_allocator for SessionStore/Session/runTurn + DebugAllocator for EventStream.
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);

        var dbg: std.heap.DebugAllocator(.{ .thread_safe = true }) = .init;
        {
            errdefer _ = dbg.deinit();
            try runTwoAllocCheck(io, &sb, std.heap.smp_allocator, dbg.allocator());
        }
        try testing.expectEqual(std.heap.Check.ok, dbg.deinit());
    }
}

// ============================================================================
// 23. Second Session.close() idempotency on same handle for uncertain native_id == null
// ============================================================================

test "session: second Session.close() on same handle is idempotent for uncertain native_id == null" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;

    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);
    try sb.writeCodexFile(io, gpa, "mode", "crash-before-thread\n");

    var s = try sb.makeStore(gpa);
    defer s.deinit();

    var sel = try resolveCodexSelection(gpa, .full, null, null);
    defer sel.deinit();

    var sess = try s.start(io, gpa, .{
        .selection = &sel,
        .workdir = sb.workdir,
    });
    defer sess.deinit(io);

    var rep = try sess.runTurn(io, gpa, .{
        .prompt = "crash before thread",
        .access = .full,
    });
    defer rep.deinit();
    try testing.expectEqual(types.OutcomeKind.uncertain, rep.outcome.kind());
    try testing.expect(rep.native_id == null);

    const calls_before = try sb.readCodexFile(io, gpa, "calls");
    defer gpa.free(calls_before);
    const count_before = countLines(calls_before);

    var close1 = try sess.close(io, gpa, .{});
    defer close1.deinit();
    try testing.expect(!close1.already_closed);
    try testing.expect(!close1.release_confirmed);
    try testing.expect(close1.warning != null);
    try testing.expectEqual(types.Lifecycle.closed, sess.record().lifecycle);

    // Second close directly on the same handle must return `already_closed == true` without archiving.
    var close2 = try sess.close(io, gpa, .{});
    defer close2.deinit();
    try testing.expect(close2.already_closed);
    try testing.expect(!close2.release_confirmed);
    try testing.expect(close2.warning != null);
    try testing.expectEqualStrings(close1.warning.?, close2.warning.?);

    const calls_after = try sb.readCodexFile(io, gpa, "calls");
    defer gpa.free(calls_after);
    try testing.expectEqual(count_before, countLines(calls_after));
}
