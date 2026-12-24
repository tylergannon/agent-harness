const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const agent = @import("agent");
const codec = @import("codec");
const build_options = @import("build_options");

test "agent module declarations compile" {
    testing.refAllDecls(agent);
}

fn expectOptStrings(expected: ?[]const u8, actual: ?[]const u8) !void {
    if (expected) |e| {
        const a = actual orelse return error.TestExpectedEqual;
        try testing.expectEqualStrings(e, a);
    } else {
        try testing.expectEqual(@as(?[]const u8, null), actual);
    }
}

fn expectOptNativeRef(expected: ?agent.NativeRef, actual: ?agent.NativeRef) !void {
    if (expected) |e| {
        const a = actual orelse return error.TestExpectedEqual;
        try testing.expectEqual(e.provider, a.provider);
        try testing.expectEqualStrings(e.kind, a.kind);
        try expectOptStrings(e.id, a.id);
    } else {
        try testing.expectEqual(@as(?agent.NativeRef, null), actual);
    }
}

fn expectEventEqual(expected: agent.Event, actual: agent.Event) !void {
    try testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
    switch (expected) {
        .session_bound => |e| {
            const a = actual.session_bound;
            try testing.expectEqualStrings(e.native_id, a.native_id);
            try expectOptNativeRef(e.native, a.native);
        },
        .step_started => |e| {
            const a = actual.step_started;
            try expectOptStrings(e.step_id, a.step_id);
            try expectOptNativeRef(e.native, a.native);
        },
        .step_ended => |e| {
            const a = actual.step_ended;
            try testing.expectEqual(e.status, a.status);
            try expectOptStrings(e.step_id, a.step_id);
            try expectOptStrings(e.reason, a.reason);
            try testing.expectEqual(e.tokens, a.tokens);
            try testing.expectEqual(e.cost_usd, a.cost_usd);
            try expectOptNativeRef(e.native, a.native);
        },
        .text_delta => |e| {
            const a = actual.text_delta;
            try testing.expectEqualStrings(e.text, a.text);
            try testing.expectEqual(e.final, a.final);
            try expectOptNativeRef(e.native, a.native);
        },
        .reasoning_delta => |e| {
            const a = actual.reasoning_delta;
            try testing.expectEqualStrings(e.text, a.text);
            try testing.expectEqual(e.final, a.final);
            try expectOptNativeRef(e.native, a.native);
        },
        .tool_started => |e| {
            const a = actual.tool_started;
            try expectOptStrings(e.call_id, a.call_id);
            try testing.expectEqualStrings(e.name, a.name);
            try expectOptStrings(e.input_json, a.input_json);
            try expectOptNativeRef(e.native, a.native);
        },
        .tool_progress => |e| {
            const a = actual.tool_progress;
            try expectOptStrings(e.call_id, a.call_id);
            try expectOptStrings(e.name, a.name);
            try testing.expectEqualStrings(e.detail, a.detail);
            try expectOptNativeRef(e.native, a.native);
        },
        .tool_finished => |e| {
            const a = actual.tool_finished;
            try expectOptStrings(e.call_id, a.call_id);
            try expectOptStrings(e.name, a.name);
            try testing.expectEqual(e.ok, a.ok);
            try expectOptStrings(e.output, a.output);
            try expectOptNativeRef(e.native, a.native);
        },
        .retry_scheduled => |e| {
            const a = actual.retry_scheduled;
            try testing.expectEqual(e.attempt, a.attempt);
            try testing.expectEqual(e.delay_ms, a.delay_ms);
            try testing.expectEqualStrings(e.reason, a.reason);
            try expectOptNativeRef(e.native, a.native);
        },
        .diagnostic => |e| {
            const a = actual.diagnostic;
            try testing.expectEqual(e.severity, a.severity);
            try testing.expectEqualStrings(e.message, a.message);
            try expectOptNativeRef(e.native, a.native);
        },
        .raw_native => |e| {
            const a = actual.raw_native;
            try testing.expectEqualStrings(e.kind, a.kind);
            try testing.expectEqualStrings(e.data_json, a.data_json);
            try expectOptNativeRef(e.native, a.native);
        },
    }
}

test "events: canonical 11-variant Event round-trips every field with type discriminator first" {
    const gpa = testing.allocator;
    const C = codec.Codec(agent.Event);
    var ws: C.Workspace = .{};

    const samples = [_]agent.Event{
        .{ .session_bound = .{
            .native_id = "thread-1",
            .native = .{ .provider = .codex, .kind = "thread.started", .id = "thread-1" },
        } },
        .{ .step_started = .{
            .step_id = "step-1",
            .native = .{ .provider = .claude, .kind = "message_start", .id = "msg-1" },
        } },
        .{ .step_ended = .{
            .status = .completed,
            .step_id = "step-1",
            .reason = "end_turn",
            .tokens = .{ .input = 100, .output = 25, .reasoning = 5, .cache = .{ .read = 40, .write = 10 } },
            .cost_usd = 0.0125,
            .native = .{ .provider = .codex, .kind = "turn.completed", .id = "turn-1" },
        } },
        .{ .text_delta = .{
            .text = "hello world",
            .final = true,
            .native = .{ .provider = .agy, .kind = "text_delta", .id = "td-1" },
        } },
        .{ .reasoning_delta = .{
            .text = "thinking...",
            .final = false,
            .native = .{ .provider = .codex, .kind = "reasoning.delta", .id = null },
        } },
        .{ .tool_started = .{
            .call_id = "c1",
            .name = "bash",
            .input_json = "{\"cmd\":\"ls\"}",
            .native = .{ .provider = .codex, .kind = "item.started", .id = "item-1" },
        } },
        .{ .tool_progress = .{
            .call_id = "c1",
            .name = "bash",
            .detail = "running",
            .native = .{ .provider = .codex, .kind = "item.updated", .id = "item-1" },
        } },
        .{ .tool_finished = .{
            .call_id = "c1",
            .name = "bash",
            .ok = false,
            .output = "exit 1",
            .native = .{ .provider = .codex, .kind = "item.completed", .id = "item-1" },
        } },
        .{ .retry_scheduled = .{
            .attempt = 2,
            .delay_ms = 500,
            .reason = "rate_limit",
            .native = .{ .provider = .pi, .kind = "retry", .id = "r-2" },
        } },
        .{ .diagnostic = .{
            .severity = .warning,
            .message = "stderr note",
            .native = .{ .provider = .@"codex-app-server", .kind = "diag", .id = "d-1" },
        } },
        .{ .raw_native = .{
            .kind = "custom.ev",
            .data_json = "{\"type\":\"custom.ev\"}",
            .native = .{ .provider = .codex, .kind = "custom.ev", .id = "raw-1" },
        } },
    };

    try testing.expectEqual(@as(usize, 11), @typeInfo(agent.Event).@"union".field_names.len);
    try testing.expectEqual(@as(usize, 11), samples.len);

    for (samples) |ev| {
        var out = std.Io.Writer.Allocating.init(gpa);
        defer out.deinit();
        try C.encode(&out.writer, ev);

        var expected_prefix_buf: [64]u8 = undefined;
        const expected_prefix = try std.fmt.bufPrint(&expected_prefix_buf, "{{\"type\":\"{s}\"", .{@tagName(ev)});
        try testing.expect(std.mem.startsWith(u8, out.written(), expected_prefix));

        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const decoded = try C.decodeWithWorkspace(arena.allocator(), &ws, out.written(), null);
        try expectEventEqual(ev, decoded);
    }
}

test "events: emitEvent supports void, null, optional, NoopEventSink, void-returning, and bool-returning sinks" {
    const ev: agent.Event = .{ .text_delta = .{ .text = "hi", .final = true } };

    try testing.expect(!agent.events.hasSink({}));
    try testing.expect(!agent.events.hasSink(null));
    try testing.expect(!agent.events.hasSink(agent.NoopEventSink{}));
    try testing.expect(agent.emitEvent({}, ev));
    try testing.expect(agent.emitEvent(null, ev));
    try testing.expect(agent.emitEvent(agent.NoopEventSink{}, ev));

    const VoidSink = struct {
        count: usize = 0,
        pub fn onEvent(self: *@This(), _: agent.Event) void {
            self.count += 1;
        }
    };
    var vs: VoidSink = .{};
    const opt_null: ?*VoidSink = null;
    const opt_some: ?*VoidSink = &vs;
    try testing.expect(!agent.events.hasSink(opt_null));
    try testing.expect(agent.events.hasSink(opt_some));
    try testing.expect(agent.emitEvent(opt_null, ev));
    try testing.expect(agent.emitEvent(opt_some, ev));
    try testing.expectEqual(@as(usize, 1), vs.count);

    const AbortSink = struct {
        seen: usize = 0,
        pub fn onEvent(self: *@This(), _: agent.Event) bool {
            self.seen += 1;
            return false;
        }
    };
    var as: AbortSink = .{};
    try testing.expect(!agent.emitEvent(&as, ev));
    try testing.expectEqual(@as(usize, 1), as.seen);
}

test "types: tightened isValidNativeId, Term, sanitizeBoundUtf8, mergeUsage, and clone OOM safety" {
    const types = agent.types;

    // 1. Tightened isValidNativeId rules
    try testing.expect(types.isValidNativeId("01950000-0000-7000-8000-000000000001"));
    try testing.expect(types.isValidNativeId("claude_session.123:abc"));
    var max_id_buf: [types.max_native_id_bytes]u8 = undefined;
    @memset(&max_id_buf, 'a');
    var over_id_buf: [types.max_native_id_bytes + 1]u8 = undefined;
    @memset(&over_id_buf, 'a');
    try testing.expect(types.isValidNativeId(&max_id_buf));
    try testing.expect(!types.isValidNativeId(""));
    try testing.expect(!types.isValidNativeId(&over_id_buf));
    try testing.expect(!types.isValidNativeId("   "));
    try testing.expect(!types.isValidNativeId("bad\x00id"));
    try testing.expect(!types.isValidNativeId("bad\nid"));
    try testing.expect(!types.isValidNativeId("bad\tid"));
    try testing.expect(!types.isValidNativeId("bad\x7fid"));
    try testing.expect(!types.isValidNativeId("bad/id"));
    try testing.expect(!types.isValidNativeId("bad\\id"));
    try testing.expect(!types.isValidNativeId(".."));
    try testing.expect(!types.isValidNativeId("foo..bar"));
    try testing.expect(!types.isValidNativeId(&[_]u8{ 0xff, 0xfe }));

    // 2. Term
    const zero_exit: types.Term = .{ .exited = 0 };
    const nonzero_exit: types.Term = .{ .exited = 2 };
    const sig_term: types.Term = .{ .signal = 15 };
    const unk_term: types.Term = .{ .unknown = 99 };
    try testing.expect(zero_exit.isZeroExit());
    try testing.expect(!nonzero_exit.isZeroExit());
    try testing.expect(!sig_term.isZeroExit());
    try testing.expect(!unk_term.isZeroExit());

    // 3. sanitizeBoundUtf8
    const gpa = testing.allocator;
    {
        const sanitized = try types.sanitizeBoundUtf8(gpa, "hi\xffworld", 32);
        defer gpa.free(sanitized);
        try testing.expectEqualStrings("hi\u{FFFD}world", sanitized);
    }
    {
        const bounded = try types.sanitizeBoundUtf8(gpa, "abcdefghij", 7);
        defer gpa.free(bounded);
        try testing.expectEqualStrings("abcd...", bounded);
    }

    // 4. mergeUsage + Usage.merge + GPA OOM safety on Continuation.clone and Usage.clone
    const usage_a: types.Usage = .{ .models = .{ .entries = &.{
        .{ .key = "gpt-5", .value = .{ .tokens = .{ .input = 10, .output = 2 }, .cost_usd = 0.05 } },
    } } };
    const usage_b: types.Usage = .{ .models = .{ .entries = &.{
        .{ .key = "gpt-5", .value = .{ .tokens = .{ .input = 5, .output = 3 }, .cost_usd = 0.02 } },
        .{ .key = "claude-4", .value = .{ .tokens = .{ .input = 20, .output = 4 }, .cost_usd = null } },
    } } };
    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const merged = try usage_a.merge(arena.allocator(), usage_b);
        try testing.expectEqual(@as(usize, 2), merged.models.len());
        const m_gpt = merged.models.get("gpt-5").?;
        try testing.expectEqual(@as(u64, 15), m_gpt.tokens.input);
        try testing.expectEqual(@as(u64, 5), m_gpt.tokens.output);
        try testing.expectApproxEqAbs(@as(f64, 0.07), m_gpt.cost_usd.?, 1e-9);
        try testing.expectEqual(@as(u64, 20), merged.models.get("claude-4").?.tokens.input);
    }

    // Exhaustive mid-clone OOM checks via FailingAllocator on GPA (must leak 0 bytes).
    const cont: types.Continuation = .{ .codex_exec = .{
        .codex_home = "/tmp/codex-home",
        .thread_id = "01950000-0000-7000-8000-000000000001",
        .rollout_relpath = "sessions/2026/rollout.jsonl",
    } };
    for (0..3) |fail_idx| {
        var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = fail_idx });
        try testing.expectError(error.OutOfMemory, cont.clone(failing.allocator()));
    }
    for (0..3) |fail_idx| {
        var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = fail_idx });
        try testing.expectError(error.OutOfMemory, usage_b.clone(failing.allocator()));
    }
    for (0..4) |fail_idx| {
        var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = fail_idx });
        try testing.expectError(error.OutOfMemory, types.mergeUsage(failing.allocator(), usage_a, usage_b));
    }

    // 5. Pure-data checkCodexNativeArgs
    try types.checkCodexNativeArgs(&.{ "--search", "-c", "foo=bar" }, gpa, null);
    var err_msg: []const u8 = "";
    defer if (err_msg.len > 0) gpa.free(err_msg);
    try testing.expectError(
        error.ForbiddenHarnessArg,
        types.checkCodexNativeArgs(&.{"-mfoo"}, gpa, &err_msg),
    );
    try testing.expect(err_msg.len > 0);
}

test "types: SessionId, NativeId, and Codex UUID validators" {
    const valid_sid = "session_0123456789abcdef0123456789abcdef";
    try testing.expect(agent.types.isValidSessionId(valid_sid));
    try testing.expect(agent.types.parseSessionId(valid_sid) != null);
    try testing.expect(!agent.types.isValidSessionId("session_0123456789ABCDEF0123456789abcdef"));
    try testing.expect(!agent.types.isValidSessionId("session_short"));
    try testing.expect(!agent.types.isValidSessionId("badpref_0123456789abcdef0123456789abcdef"));

    // Broadened provider-agnostic NativeId accepts any non-empty UTF-8 ID.
    try testing.expect(agent.types.isValidNativeId("claude-session-abc"));
    try testing.expect(!agent.types.isValidNativeId(""));

    // 36-char UUID validation lives inside codex_cli.
    const valid_nid = "550e8400-e29b-41d4-a716-446655440000";
    try testing.expect(agent.codex_cli.isValidThreadId(valid_nid));
    try testing.expect(!agent.codex_cli.isValidThreadId("550e8400e29b41d4a716446655440000"));
    try testing.expect(!agent.codex_cli.isValidThreadId("550e8400-e29b-41d4-a716-44665544000g"));
}

test "types: TurnOutcome kind and Usage codec.Map basics" {
    const outcome: agent.TurnOutcome = .{
        .completed = .{
            .output = "ok",
            .usage = .{
                .models = .{
                    .entries = &.{
                        .{
                            .key = "gpt-6.2-sol",
                            .value = .{
                                .tokens = .{ .input = 10, .output = 5 },
                                .cost_usd = 0.01,
                            },
                        },
                    },
                },
            },
        },
    };
    try testing.expectEqual(agent.OutcomeKind.completed, outcome.kind());
    const usage = outcome.completed.usage.?;
    try testing.expectEqual(@as(usize, 1), usage.models.len());
    const m = usage.models.get("gpt-6.2-sol").?;
    try testing.expectEqual(@as(u64, 10), m.tokens.input);
    try testing.expect(usage.models.get("missing") == null);
    _ = codec.Map(agent.ModelUsage).max_entries;
}

test "wave0: Linux 0.17.1 syscall & std.Io compile and smoke probes" {
    if (builtin.os.tag != .linux) return;

    const linux = std.os.linux;
    const io = testing.io;

    // 1. linux.pidfd_open on our own PID
    const self_pid: linux.pid_t = linux.getpid();
    const pidfd_rc = linux.pidfd_open(self_pid, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(pidfd_rc));
    const pidfd: linux.fd_t = @intCast(pidfd_rc);
    defer _ = linux.close(pidfd);

    // 2. linux.poll with 0ms timeout (non-blocking check)
    var pfds = [_]linux.pollfd{
        .{ .fd = pidfd, .events = linux.POLL.IN, .revents = 0 },
    };
    const poll_rc = linux.poll(&pfds, pfds.len, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(poll_rc));
    try testing.expectEqual(@as(usize, 0), poll_rc);

    // 3. linux.waitid signature probe (expect ECHILD when waiting on self_pid with WNOHANG|WNOWAIT)
    var siginfo: linux.siginfo_t = std.mem.zeroes(linux.siginfo_t);
    const waitid_rc = linux.waitid(.PID, self_pid, &siginfo, linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT, null);
    try testing.expectEqual(linux.E.CHILD, linux.errno(waitid_rc));

    // 4. linux.wait4 signature probe (status: *i32)
    var wait4_status: i32 = 0;
    const wait4_rc = linux.wait4(self_pid, &wait4_status, linux.W.NOHANG, null);
    try testing.expectEqual(linux.E.CHILD, linux.errno(wait4_rc));

    // 5. linux.prctl(PR.SET_PDEATHSIG) compile + benign GET_PDEATHSIG runtime check
    //    (We verify the exact PR.SET_PDEATHSIG + SIG.TERM conversion compiles without altering the test runner's PDEATHSIG.)
    if (false) {
        _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.TERM), 0, 0, 0);
    }
    var current_pdeathsig: c_int = -1;
    const prctl_rc = linux.prctl(@backingInt(linux.PR.GET_PDEATHSIG), @intFromPtr(&current_pdeathsig), 0, 0, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(prctl_rc));

    // 6. Dir.createFileAtomic + File.tryLock + linux.statx + .iterate=true dir fsync
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Open tmp dir with .iterate = true so Linux does not use O_PATH (allows fsync)
    var syncable_dir = try tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer syncable_dir.close(io);

    {
        var af = try syncable_dir.createFileAtomic(io, "atomic.json", .{
            .permissions = .fromMode(0o600),
            .replace = true,
        });
        defer af.deinit(io);
        var wbuf: [128]u8 = undefined;
        var w = af.file.writer(io, &wbuf);
        try w.interface.writeAll("{\"ok\":true}\n");
        try w.interface.flush();
        try af.file.sync(io);
        try af.replace(io);
    }

    // Real Linux directory fsync (fails with EBADF if opened as O_PATH)
    const dir_fsync_rc = linux.fsync(syncable_dir.handle);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(dir_fsync_rc));

    // File.tryLock + linux.statx verification
    const lock_file = try syncable_dir.createFile(io, "owner.lock", .{
        .exclusive = true,
        .permissions = .fromMode(0o600),
    });
    defer lock_file.close(io);
    const locked = try lock_file.tryLock(io, .exclusive);
    try testing.expect(locked);

    var stx: linux.Statx = std.mem.zeroes(linux.Statx);
    const statx_rc = linux.statx(
        syncable_dir.handle,
        "owner.lock",
        linux.AT.SYMLINK_NOFOLLOW,
        .{ .TYPE = true, .MODE = true, .NLINK = true, .UID = true },
        &stx,
    );
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(statx_rc));
    try testing.expectEqual(@as(u32, 1), stx.nlink);
    try testing.expectEqual(linux.geteuid(), stx.uid);
    try testing.expectEqual(@as(u16, 0), stx.mode & 0o077);
}

test "wave0: agent and fake-codex binaries execute cleanly" {
    const io = testing.io;

    const agent_res = try std.process.run(testing.allocator, io, .{
        .argv = &.{ build_options.agent_bin, "--version" },
    });
    defer testing.allocator.free(agent_res.stdout);
    defer testing.allocator.free(agent_res.stderr);
    try testing.expect(agent_res.term.success());
    try testing.expect(std.mem.startsWith(u8, agent_res.stdout, "agent "));

    const fake_res = try std.process.run(testing.allocator, io, .{
        .argv = &.{build_options.fake_codex_bin},
    });
    defer testing.allocator.free(fake_res.stdout);
    defer testing.allocator.free(fake_res.stderr);
    try testing.expect(fake_res.term.success());
}

const CountingAllocator = struct {
    backing: std.mem.Allocator,
    alloc_count: usize = 0,
    resize_count: usize = 0,
    remap_count: usize = 0,
    free_count: usize = 0,

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = allocFn,
                .resize = resizeFn,
                .remap = remapFn,
                .free = freeFn,
            },
        };
    }

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.alloc_count += 1;
        return ptr;
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.resize_count += 1;
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.remap_count += 1;
        return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.free_count += 1;
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

fn encodeToSlice(comptime T: type, allocator: std.mem.Allocator, value: T) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    try codec.Codec(T).encode(&out.writer, value);
    return try out.toOwnedSlice();
}

fn schemaToSlice(comptime T: type, allocator: std.mem.Allocator, options: codec.SchemaOptions) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    try codec.Codec(T).writeSchema(&out.writer, options);
    return try out.toOwnedSlice();
}

test "codec integration: agent.Usage round-trip, single allocation, and schema" {
    const C = codec.Codec(agent.Usage);
    var ws = C.Workspace.init(testing.allocator);
    defer ws.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var counter = CountingAllocator{ .backing = arena.allocator() };

    const input =
        \\{"models":{"gpt-6.2-sol":{"tokens":{"input":1200,"output":340,"reasoning":80,"cache":{"read":500,"write":0}},"cost_usd":0.0125},"claude-fable-5-2":{"tokens":{"input":50,"output":25,"reasoning":0,"cache":{"read":0,"write":10}}}}}
    ;

    const usage = try C.decodeWithWorkspace(counter.allocator(), &ws, input, null);
    try testing.expectEqual(@as(usize, 1), counter.alloc_count);
    try testing.expectEqual(@as(usize, 2), usage.models.len());

    const sol = usage.models.get("gpt-6.2-sol").?;
    try testing.expectEqual(@as(u64, 1200), sol.tokens.input);
    try testing.expectEqual(@as(u64, 340), sol.tokens.output);
    try testing.expectEqual(@as(u64, 80), sol.tokens.reasoning);
    try testing.expectEqual(@as(u64, 500), sol.tokens.cache.read);
    try testing.expectApproxEqAbs(@as(f64, 0.0125), sol.cost_usd.?, 1e-12);

    const fable = usage.models.get("claude-fable-5-2").?;
    try testing.expectEqual(@as(u64, 50), fable.tokens.input);
    try testing.expect(fable.cost_usd == null);

    const encoded = try encodeToSlice(agent.Usage, testing.allocator, usage);
    defer testing.allocator.free(encoded);
    try testing.expectEqualStrings(input, encoded);

    const schema = try schemaToSlice(agent.Usage, testing.allocator, .{});
    defer testing.allocator.free(schema);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, schema, .{});
    defer parsed.deinit();
    const models_schema = parsed.value.object.get("properties").?.object.get("models").?.object;
    try testing.expectEqualStrings("object", models_schema.get("type").?.string);
    try testing.expect(models_schema.get("additionalProperties").? == .object);
}

test "codec integration: UserConfig-shaped nested optional maps with agent.Effort and agent.Access" {
    const ToolFilter = struct {
        allow: ?[]const []const u8 = null,
        deny: ?[]const []const u8 = null,
        pub const json_schema = .{ .require_nullable_fields = false };
    };
    const RoleConfig = struct {
        model: ?[]const u8 = null,
        effort: ?agent.Effort = null,
        access: ?agent.Access = null,
        tools: ?ToolFilter = null,
        pub const json_schema = .{ .require_nullable_fields = false };
    };
    const RouterConfig = struct {
        baseURL: []const u8,
        apiKeyEnv: []const u8,
        contextWindow: ?u64 = null,
        maxTokens: ?u64 = null,
        pub const json_schema = .{ .require_nullable_fields = false };
    };
    const CompactionOverride = struct {
        reserveTokens: ?u64 = null,
        keepRecentTokens: ?u64 = null,
        pub const json_schema = .{ .require_nullable_fields = false };
    };
    const CompactionConfig = struct {
        enabled: ?bool = null,
        reserveTokens: ?u64 = null,
        keepRecentTokens: ?u64 = null,
        modelOverrides: ?codec.Map(CompactionOverride) = null,
        pub const json_schema = .{ .require_nullable_fields = false };
    };
    const UserConfig = struct {
        default: ?[]const u8 = null,
        providers: ?codec.Map([]const u8) = null,
        callers: ?codec.Map([]const u8) = null,
        roles: ?codec.Map(RoleConfig) = null,
        aliases: ?codec.Map([]const u8) = null,
        router: ?[]const u8 = null,
        routers: ?codec.Map(RouterConfig) = null,
        access: ?agent.Access = null,
        compaction: ?CompactionConfig = null,
        pub const json_schema = .{ .require_nullable_fields = false };
    };

    const C = codec.Codec(UserConfig);
    var ws = C.Workspace.init(testing.allocator);
    defer ws.deinit();

    // 1. Completely empty config `{}` -> all null, 0 allocations.
    {
        var counter = CountingAllocator{ .backing = testing.allocator };
        const cfg = try C.decodeWithWorkspace(counter.allocator(), &ws, "{}", null);
        try testing.expectEqual(@as(usize, 0), counter.alloc_count);
        try testing.expect(cfg.providers == null);
        try testing.expect(cfg.roles == null);
        try testing.expect(cfg.compaction == null);
    }

    // 2. Populated config with multiple nested maps -> single exact allocation!
    const input =
        \\{
        \\  "default": "sol",
        \\  "providers": { "codex": "gpt-6.2-sol", "claude": "fable" },
        \\  "callers": { "shell": "sol" },
        \\  "roles": {
        \\    "reviewer": { "model": "sol", "effort": "high", "access": "read-only", "tools": { "allow": ["read", "grep"] } },
        \\    "builder": { "model": "fable", "access": "workspace" }
        \\  },
        \\  "aliases": { "fast": "sol-6.1" },
        \\  "routers": {
        \\    "local": { "baseURL": "http://127.0.0.1:8080/v1", "apiKeyEnv": "LOCAL_KEY", "maxTokens": 8192 }
        \\  },
        \\  "access": "full",
        \\  "compaction": {
        \\    "enabled": true,
        \\    "modelOverrides": { "gpt-6.2-sol": { "reserveTokens": 4096 } }
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var counter = CountingAllocator{ .backing = arena.allocator() };
    const cfg = try C.decodeWithWorkspace(counter.allocator(), &ws, input, null);

    try testing.expectEqual(@as(usize, 1), counter.alloc_count);
    try testing.expectEqual(@as(usize, 0), counter.resize_count);
    try testing.expectEqual(@as(usize, 0), counter.remap_count);

    try testing.expectEqualStrings("gpt-6.2-sol", cfg.providers.?.get("codex").?.*);
    const rev = cfg.roles.?.get("reviewer").?;
    try testing.expectEqual(agent.Effort.high, rev.effort.?);
    try testing.expectEqual(agent.Access.@"read-only", rev.access.?);
    try testing.expectEqual(@as(usize, 2), rev.tools.?.allow.?.len);
    try testing.expectEqualStrings("read", rev.tools.?.allow.?[0]);
    try testing.expectEqual(@as(u64, 4096), cfg.compaction.?.modelOverrides.?.get("gpt-6.2-sol").?.reserveTokens.?);

    const enc = try encodeToSlice(UserConfig, testing.allocator, cfg);
    defer testing.allocator.free(enc);
    var arena2 = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena2.deinit();
    const cfg2 = try C.decodeWithWorkspace(arena2.allocator(), &ws, enc, null);
    try testing.expectEqualStrings("gpt-6.2-sol", cfg2.providers.?.get("codex").?.*);
    try testing.expectEqualStrings("http://127.0.0.1:8080/v1", cfg2.routers.?.get("local").?.baseURL);
}
