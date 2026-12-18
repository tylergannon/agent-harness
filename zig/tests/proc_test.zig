//! Wave 1B: Linux fork/exec, closed fds 0..2, PDEATHSIG, waitid+SIGKILL teardown,
//! wake-pipe cancel, stdin-EOF cancel, retained-pipe drain, and 1,000-spawn FD stability tests.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const agent = @import("agent");
const proc = agent.proc;

fn countOpenFds(io: std.Io) !usize {
    var dir = try std.Io.Dir.openDirAbsolute(io, "/proc/self/fd", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(io)) |_| {
        count += 1;
    }
    return count;
}

fn waitPidGone(io: std.Io, pid: std.os.linux.pid_t, max_wait_ms: u64) bool {
    const linux = std.os.linux;
    const deadline = proc.deadlineFromMs(std.Io.Clock.awake.now(io), max_wait_ms);
    while (true) {
        const rc = linux.kill(pid, @fromBackingInt(0));
        if (linux.errno(rc) == .SRCH) return true;
        // Check if PID is a zombie waiting on init/subreaper; if dead/zombie we can keep waiting briefly.
        if (std.Io.Clock.awake.now(io).nanoseconds >= deadline.nanoseconds) return false;
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
}

fn elapsedMs(start: std.Io.Timestamp, end: std.Io.Timestamp) i64 {
    const diff_ns = end.nanoseconds - start.nanoseconds;
    return @intCast(@divTrunc(diff_ns, std.time.ns_per_ms));
}

fn threadCpuMs() u64 {
    const linux = std.os.linux;
    var ts: linux.timespec = .{ .sec = 0, .nsec = 0 };
    _ = linux.clock_gettime(linux.CLOCK.THREAD_CPUTIME_ID, &ts);
    const sec: u64 = @intCast(@max(ts.sec, 0));
    const nsec: u64 = @intCast(@max(ts.nsec, 0));
    return sec * 1000 + nsec / 1_000_000;
}

// ============================================================================
// Pure unit tests (all platforms)
// ============================================================================

test "proc: remainingTimeoutMs clamping and sub-ms rounding" {
    const now: std.Io.Timestamp = .{ .nanoseconds = 10_000_000_000 };

    // Infinite wait
    try testing.expectEqual(@as(i32, -1), proc.remainingTimeoutMs(now, null));

    // Expired / exact deadline
    try testing.expectEqual(@as(i32, 0), proc.remainingTimeoutMs(now, now));
    try testing.expectEqual(@as(i32, 0), proc.remainingTimeoutMs(now, .{ .nanoseconds = now.nanoseconds - 1 }));
    try testing.expectEqual(@as(i32, 0), proc.remainingTimeoutMs(now, .{ .nanoseconds = now.nanoseconds - 5_000_000_000 }));

    // Sub-millisecond positive remainders round up to 1 ms (never 0 ms busy-spin)
    try testing.expectEqual(@as(i32, 1), proc.remainingTimeoutMs(now, .{ .nanoseconds = now.nanoseconds + 1 }));
    try testing.expectEqual(@as(i32, 1), proc.remainingTimeoutMs(now, .{ .nanoseconds = now.nanoseconds + 500_000 }));
    try testing.expectEqual(@as(i32, 1), proc.remainingTimeoutMs(now, .{ .nanoseconds = now.nanoseconds + 1_000_000 }));
    try testing.expectEqual(@as(i32, 2), proc.remainingTimeoutMs(now, .{ .nanoseconds = now.nanoseconds + 1_000_001 }));

    // Huge future deadline (> maxInt(i32) ms) clamps safely without overflow
    const hundred_years_ns: i96 = 100 * 365 * 24 * 3600 * @as(i96, std.time.ns_per_s);
    try testing.expectEqual(
        std.math.maxInt(i32),
        proc.remainingTimeoutMs(now, .{ .nanoseconds = now.nanoseconds + hundred_years_ns }),
    );
}

// ============================================================================
// Linux process supervision tests
// ============================================================================

test "proc: normal stdout/stderr streaming, stdin, exit status, and zero leaks" {
    if (!proc.is_linux) return;

    const io = testing.io;
    const gpa = testing.allocator;

    const Collector = struct {
        gpa: std.mem.Allocator,
        lines: std.ArrayList([]u8) = .empty,

        fn deinit(self: *@This()) void {
            for (self.lines.items) |l| self.gpa.free(l);
            self.lines.deinit(self.gpa);
        }

        fn onLine(ctx: *anyopaque, line: []const u8) proc.CallbackError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const copy = try self.gpa.dupe(u8, line);
            errdefer self.gpa.free(copy);
            try self.lines.append(self.gpa, copy);
        }
    };

    var col: Collector = .{ .gpa = gpa };
    defer col.deinit();

    var res = try proc.run(gpa, io, .{
        .argv = &.{
            "/bin/sh",
            "-c",
            "printf 'line1\\n\\nline3\\n'; cat; printf 'diag-err\\n' >&2; exit 7",
        },
        .stdin_data = "from-stdin\n",
        .on_stdout_line = .{ .context = &col, .onLine = Collector.onLine },
    });
    defer res.deinit(gpa);

    try testing.expect(res.exec_confirmed);
    try testing.expectEqual(proc.StopReason.exited, res.stop_reason);
    try testing.expectEqual(proc.Term{ .exited = 7 }, res.term);
    try testing.expect(!res.has_partial_stdout_line);
    try testing.expect(!res.post_exit_drain_timed_out);
    try testing.expectEqualStrings("diag-err\n", res.stderr);
    try testing.expect(!res.stderr_truncated);

    try testing.expectEqual(@as(usize, 4), col.lines.items.len);
    try testing.expectEqualStrings("line1", col.lines.items[0]);
    try testing.expectEqualStrings("", col.lines.items[1]);
    try testing.expectEqualStrings("line3", col.lines.items[2]);
    try testing.expectEqualStrings("from-stdin", col.lines.items[3]);
}

test "proc: bidirectional large stdin/stdout streaming and >256KiB line shrink" {
    if (!proc.is_linux) return;

    const io = testing.io;
    const gpa = testing.allocator;

    // 300 KiB single line followed by a small second line:
    // exceeds both Linux 64 KiB pipe buffer (tests nonblocking stdin+stdout multiplexing)
    // and LINE_BUF_SHRINK_THRESHOLD (256 KiB).
    const big_len: usize = 300 * 1024;
    const payload = try gpa.alloc(u8, big_len + 1 + 6);
    defer gpa.free(payload);
    @memset(payload[0..big_len], 'A');
    payload[big_len] = '\n';
    @memcpy(payload[big_len + 1 ..], "small\n");

    const Counter = struct {
        count: usize = 0,
        first_len: usize = 0,
        second_ok: bool = false,

        fn onLine(ctx: *anyopaque, line: []const u8) proc.CallbackError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.count == 0) {
                self.first_len = line.len;
            } else if (self.count == 1) {
                self.second_ok = std.mem.eql(u8, line, "small");
            }
            self.count += 1;
        }
    };

    var counter: Counter = .{};
    var res = try proc.run(gpa, io, .{
        .argv = &.{"/bin/cat"},
        .stdin_data = payload,
        .on_stdout_line = .{ .context = &counter, .onLine = Counter.onLine },
    });
    defer res.deinit(gpa);

    try testing.expect(res.exec_confirmed);
    try testing.expectEqual(proc.Term{ .exited = 0 }, res.term);
    try testing.expectEqual(@as(usize, 2), counter.count);
    try testing.expectEqual(big_len, counter.first_len);
    try testing.expect(counter.second_ok);
    try testing.expect(!res.has_partial_stdout_line);
}

test "proc: large stdin to non-reading child tolerates EPIPE cleanly" {
    if (!proc.is_linux) return;

    const io = testing.io;
    const gpa = testing.allocator;

    const big_stdin = try gpa.alloc(u8, 256 * 1024);
    defer gpa.free(big_stdin);
    @memset(big_stdin, 'Z');

    var res = try proc.run(gpa, io, .{
        .argv = &.{"/bin/true"},
        .stdin_data = big_stdin,
    });
    defer res.deinit(gpa);

    try testing.expect(res.exec_confirmed);
    try testing.expectEqual(proc.StopReason.exited, res.stop_reason);
    try testing.expectEqual(proc.Term{ .exited = 0 }, res.term);
}

test "proc: partial final stdout line, line length cap, callback abort, and bounded stderr tail" {
    if (!proc.is_linux) return;

    const io = testing.io;
    const gpa = testing.allocator;

    const NoopCb = struct {
        fn onLine(_: *anyopaque, _: []const u8) proc.CallbackError!void {}
        fn failProto(_: *anyopaque, _: []const u8) proc.CallbackError!void {
            return error.ProtocolError;
        }
    };
    var dummy: u8 = 0;

    // 1. Partial final line without trailing newline
    {
        var res = try proc.run(gpa, io, .{
            .argv = &.{ "/bin/sh", "-c", "printf 'complete\\npartial-tail'" },
            .on_stdout_line = .{ .context = &dummy, .onLine = NoopCb.onLine },
        });
        defer res.deinit(gpa);
        try testing.expect(res.exec_confirmed);
        try testing.expectEqual(proc.StopReason.exited, res.stop_reason);
        try testing.expect(res.has_partial_stdout_line);
    }

    // 2. Line exceeding max_event_bytes aborts cleanly
    {
        var res = try proc.run(gpa, io, .{
            .argv = &.{ "/bin/sh", "-c", "head -c 2048 /dev/zero | tr '\\0' 'x'; echo; /bin/sleep 30" },
            .on_stdout_line = .{ .context = &dummy, .onLine = NoopCb.onLine },
            .max_event_bytes = 512,
            .interrupt_grace_ms = 200,
        });
        defer res.deinit(gpa);
        try testing.expect(res.exec_confirmed);
        try testing.expectEqual(proc.StopReason.stdout_line_too_long, res.stop_reason);
    }

    // 3. Callback ProtocolError aborts child group cleanly
    {
        var res = try proc.run(gpa, io, .{
            .argv = &.{ "/bin/sh", "-c", "echo bad; /bin/sleep 30" },
            .on_stdout_line = .{ .context = &dummy, .onLine = NoopCb.failProto },
            .interrupt_grace_ms = 200,
        });
        defer res.deinit(gpa);
        try testing.expect(res.exec_confirmed);
        try testing.expectEqual(proc.StopReason.protocol_error, res.stop_reason);
    }

    // 4. Stderr flood retains exact bounded tail
    {
        var res = try proc.run(gpa, io, .{
            .argv = &.{
                "/bin/sh",
                "-c",
                "head -c 20000 /dev/zero | tr '\\0' 'E' >&2; printf 'END_MARKER' >&2",
            },
            .max_diagnostic_bytes = 1024,
        });
        defer res.deinit(gpa);
        try testing.expect(res.exec_confirmed);
        try testing.expectEqual(proc.Term{ .exited = 0 }, res.term);
        try testing.expect(res.stderr_truncated);
        try testing.expectEqual(@as(usize, 1024), res.stderr.len);
        try testing.expect(std.mem.endsWith(u8, res.stderr, "END_MARKER"));
    }
}

test "proc: env isolation, parent PATH resolution, cwd, InvalidArg, and child signal defaults" {
    if (!proc.is_linux) return;

    const io = testing.io;
    const gpa = testing.allocator;

    // 1. Parent PATH resolves `sh`, while child sees its own allowlisted env (including bogus child PATH)
    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    try env_map.put("PATH", "/nonexistent-child-path");
    try env_map.put("CUSTOM_TOKEN", "isolated-42");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_abs = cwd_buf[0..try tmp.dir.realPath(io, &cwd_buf)];

    var res = try proc.run(gpa, io, .{
        .argv = &.{ "sh", "-c", "printf '%s|%s|%s\\n' \"$PATH\" \"$CUSTOM_TOKEN\" \"$PWD\"" },
        .cwd = tmp_abs,
        .environ_map = &env_map,
        .parent_path = "/bin:/usr/bin",
    });
    defer res.deinit(gpa);

    try testing.expect(res.exec_confirmed);
    try testing.expectEqual(proc.Term{ .exited = 0 }, res.term);
    const expected = try std.fmt.allocPrint(gpa, "/nonexistent-child-path|isolated-42|{s}\n", .{tmp_abs});
    defer gpa.free(expected);
    try testing.expectEqualStrings(expected, res.stdout);

    // 2. Nonexistent cwd -> SpawnFailed with stage == .chdir
    var sf: proc.SpawnFailure = undefined;
    try testing.expectError(error.SpawnFailed, proc.run(gpa, io, .{
        .argv = &.{"/bin/true"},
        .cwd = "/nonexistent-wave1b-cwd-xyz",
        .spawn_failure = &sf,
    }));
    try testing.expectEqual(proc.SpawnStage.chdir, sf.stage);
    try testing.expect(sf.isNotFound());

    // 3. InvalidArg on empty argv or embedded NUL
    try testing.expectError(error.InvalidArg, proc.run(gpa, io, .{ .argv = &.{} }));
    try testing.expectError(error.InvalidArg, proc.run(gpa, io, .{ .argv = &.{"/bin/true\x00bad"} }));
    try testing.expectError(error.InvalidArg, proc.run(gpa, io, .{
        .argv = &.{"/bin/true"},
        .cwd = "/tmp\x00bad",
    }));

    // 4. Child has SIGPIPE reset to SIG_DFL (not SIG_IGN) and unblocked signal mask
    {
        var sig_res = try proc.run(gpa, io, .{
            .argv = &.{ "/bin/sh", "-c", "grep -E '^(SigBlk|SigIgn):' /proc/self/status" },
        });
        defer sig_res.deinit(gpa);
        try testing.expect(sig_res.exec_confirmed);
        try testing.expectEqual(proc.Term{ .exited = 0 }, sig_res.term);
        // Bit 12 (0x1000) is SIGPIPE (signal 13). Verify SigBlk and SigIgn do not mask/ignore SIGPIPE.
        var lines = std.mem.tokenizeScalar(u8, sig_res.stdout, '\n');
        var saw_blk = false;
        var saw_ign = false;
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "SigBlk:")) {
                const hex = std.mem.trim(u8, line["SigBlk:".len..], " \t");
                const mask = try std.fmt.parseInt(u64, hex, 16);
                try testing.expectEqual(@as(u64, 0), mask & (@as(u64, 1) << (13 - 1))); // SIGPIPE
                try testing.expectEqual(@as(u64, 0), mask & (@as(u64, 1) << (2 - 1))); // SIGINT
                try testing.expectEqual(@as(u64, 0), mask & (@as(u64, 1) << (15 - 1))); // SIGTERM
                try testing.expectEqual(@as(u64, 0), mask & (@as(u64, 1) << (1 - 1))); // SIGHUP
                saw_blk = true;
            } else if (std.mem.startsWith(u8, line, "SigIgn:")) {
                const hex = std.mem.trim(u8, line["SigIgn:".len..], " \t");
                const mask = try std.fmt.parseInt(u64, hex, 16);
                try testing.expectEqual(@as(u64, 0), mask & (@as(u64, 1) << (13 - 1))); // SIGPIPE != SIG_IGN
                saw_ign = true;
            }
        }
        try testing.expect(saw_blk and saw_ign);
    }
}

test "proc: spawn failure (ENOENT) returns definite SpawnFailed without zombie or FD leak" {
    if (!proc.is_linux) return;

    const linux = std.os.linux;
    const io = testing.io;
    const gpa = testing.allocator;

    const fds_before = try countOpenFds(io);

    // Explicit path ENOENT
    var sf1: proc.SpawnFailure = undefined;
    try testing.expectError(error.SpawnFailed, proc.run(gpa, io, .{
        .argv = &.{"/nonexistent-wave1b-binary-12345"},
        .spawn_failure = &sf1,
    }));
    try testing.expectEqual(proc.SpawnStage.exec, sf1.stage);
    try testing.expect(sf1.isNotFound());

    // PATH search ENOENT
    var sf2: proc.SpawnFailure = undefined;
    try testing.expectError(error.SpawnFailed, proc.run(gpa, io, .{
        .argv = &.{"definitely-no-such-binary-wave1b"},
        .parent_path = "/bin:/usr/bin",
        .spawn_failure = &sf2,
    }));
    try testing.expectEqual(proc.SpawnStage.exec, sf2.stage);
    try testing.expect(sf2.isNotFound());

    // Verify no leaked FDs and no unreaped zombie children
    const fds_after = try countOpenFds(io);
    try testing.expectEqual(fds_before, fds_after);

    var wstatus: i32 = 0;
    const wrc = linux.wait4(-1, &wstatus, linux.W.NOHANG, null);
    try testing.expectEqual(linux.E.CHILD, linux.errno(wrc));
}

test "proc: closed fds 0..2 collision-safe dup2" {
    if (!proc.is_linux) return;

    const linux = std.os.linux;
    const io = testing.io;
    const gpa = testing.allocator;

    // Fork a helper process so we can safely close fds 0, 1, and 2 without disrupting the test runner.
    const fork_rc = linux.fork();
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(fork_rc));

    if (fork_rc == 0) {
        _ = linux.close(0);
        _ = linux.close(1);
        _ = linux.close(2);

        var res = proc.run(gpa, io, .{
            .argv = &.{ "/bin/sh", "-c", "cat; printf 'err-from-closed\\n' >&2" },
            .stdin_data = "hello-closed-stdio\n",
        }) catch linux.exit_group(10);
        defer res.deinit(gpa);

        if (!res.exec_confirmed) linux.exit_group(11);
        if (!res.term.isZeroExit()) linux.exit_group(12);
        if (!std.mem.eql(u8, res.stdout, "hello-closed-stdio\n")) linux.exit_group(13);
        if (!std.mem.eql(u8, res.stderr, "err-from-closed\n")) linux.exit_group(14);
        linux.exit_group(0);
    }

    const helper_pid: linux.pid_t = @intCast(fork_rc);
    var status: i32 = 0;
    while (true) {
        const wrc = linux.wait4(helper_pid, &status, 0, null);
        if (linux.errno(wrc) == .INTR) continue;
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(wrc));
        break;
    }
    const ustatus: u32 = @bitCast(status);
    try testing.expect(linux.W.IFEXITED(ustatus));
    try testing.expectEqual(@as(u8, 0), linux.W.EXITSTATUS(ustatus));
}

test "proc: PR_SET_PDEATHSIG kills child leader when parent is SIGKILLed" {
    if (!proc.is_linux) return;

    const linux = std.os.linux;
    const io = testing.io;
    const gpa = testing.allocator;

    // Pipe for the middle parent to report the grandchild's PID back to us.
    var pid_pipe: [2]linux.fd_t = .{ -1, -1 };
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&pid_pipe, .{ .CLOEXEC = true })));
    defer {
        if (pid_pipe[0] >= 0) _ = linux.close(pid_pipe[0]);
        if (pid_pipe[1] >= 0) _ = linux.close(pid_pipe[1]);
    }

    const fork_rc = linux.fork();
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(fork_rc));

    if (fork_rc == 0) {
        _ = linux.close(pid_pipe[0]);

        const Forwarder = struct {
            fd: linux.fd_t,
            sent: bool = false,

            fn onLine(ctx: *anyopaque, line: []const u8) proc.CallbackError!void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                if (self.sent) return;
                self.sent = true;
                var buf: [32]u8 = undefined;
                if (line.len + 1 <= buf.len) {
                    @memcpy(buf[0..line.len], line);
                    buf[line.len] = '\n';
                    _ = linux.write(self.fd, &buf, line.len + 1);
                }
            }
        };
        var fwd: Forwarder = .{ .fd = pid_pipe[1] };

        // `exec /bin/sleep 60` keeps the same direct-child PID that received PR_SET_PDEATHSIG(SIGTERM).
        _ = proc.run(gpa, io, .{
            .argv = &.{ "/bin/sh", "-c", "echo $$; exec /bin/sleep 60" },
            .on_stdout_line = .{ .context = &fwd, .onLine = Forwarder.onLine },
        }) catch {};
        linux.exit_group(0);
    }

    const mid_pid: linux.pid_t = @intCast(fork_rc);
    _ = linux.close(pid_pipe[1]);
    pid_pipe[1] = -1;

    // Read grandchild PID from pipe.
    var line_buf: [32]u8 = undefined;
    var line_len: usize = 0;
    while (line_len < line_buf.len) {
        const rrc = linux.read(pid_pipe[0], line_buf[line_len..].ptr, line_buf.len - line_len);
        const e = linux.errno(rrc);
        if (e == .INTR) continue;
        try testing.expectEqual(linux.E.SUCCESS, e);
        if (rrc == 0) break;
        line_len += rrc;
        if (std.mem.indexOfScalar(u8, line_buf[0..line_len], '\n') != null) break;
    }

    const trimmed = std.mem.trim(u8, line_buf[0..line_len], " \r\n");
    const grandchild_pid = try std.fmt.parseInt(linux.pid_t, trimmed, 10);
    defer _ = linux.kill(grandchild_pid, .KILL); // Safety net if assertion fails

    // Verify grandchild is alive before killing middle parent.
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.kill(grandchild_pid, @fromBackingInt(0))));

    // Hard-kill middle parent and reap it.
    _ = linux.kill(mid_pid, .KILL);
    var mid_status: i32 = 0;
    while (true) {
        const wrc = linux.wait4(mid_pid, &mid_status, 0, null);
        if (linux.errno(wrc) == .INTR) continue;
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(wrc));
        break;
    }

    // Kernel PR_SET_PDEATHSIG(SIGTERM) must terminate the direct child promptly.
    try testing.expect(waitPidGone(io, grandchild_pid, 2_000));
}

test "proc: wake-pipe cancellation reacts in < 50 ms and drains cleanly" {
    if (!proc.is_linux) return;

    const io = testing.io;
    const gpa = testing.allocator;

    var wake = try proc.WakePipe.init();
    defer wake.deinit();

    const TriggerState = struct {
        io: std.Io,
        handle: proc.CancelHandle,
        triggered_ns: std.atomic.Value(i64) = .init(0),

        fn threadMain(self: *@This()) void {
            self.io.sleep(.fromMilliseconds(25), .awake) catch {};
            const ts = std.Io.Clock.awake.now(self.io);
            self.triggered_ns.store(@intCast(ts.nanoseconds), .release);
            self.handle.trigger();
        }
    };

    var trig: TriggerState = .{ .io = io, .handle = wake.handle() };
    const thr = try std.Thread.spawn(.{}, TriggerState.threadMain, .{&trig});
    defer thr.join();

    var res = try proc.run(gpa, io, .{
        .argv = &.{ "/bin/sleep", "60" },
        .wake_fd = wake.read_fd,
        .timeout_ms = 5_000,
    });
    defer res.deinit(gpa);

    const end_ts = std.Io.Clock.awake.now(io);
    const trig_ns = trig.triggered_ns.load(.acquire);
    try testing.expect(trig_ns > 0);
    const reaction_ms = @divTrunc(@as(i96, end_ts.nanoseconds) - @as(i96, trig_ns), std.time.ns_per_ms);

    try testing.expect(res.exec_confirmed);
    try testing.expectEqual(proc.StopReason.canceled, res.stop_reason);
    try testing.expect(reaction_ms < 50);

    // Reusing the same WakePipe on a subsequent run must NOT spuriously cancel (wake byte was drained).
    var res2 = try proc.run(gpa, io, .{
        .argv = &.{"/bin/true"},
        .wake_fd = wake.read_fd,
    });
    defer res2.deinit(gpa);
    try testing.expect(res2.exec_confirmed);
    try testing.expectEqual(proc.StopReason.exited, res2.stop_reason);
    try testing.expect(res2.term.isZeroExit());
}

test "proc: deadline timeout kills process group cleanly" {
    if (!proc.is_linux) return;

    const io = testing.io;
    const gpa = testing.allocator;

    const start = std.Io.Clock.awake.now(io);
    var res = try proc.run(gpa, io, .{
        .argv = &.{ "/bin/sleep", "60" },
        .timeout_ms = 60,
        .interrupt_grace_ms = 200,
    });
    defer res.deinit(gpa);
    const elapsed = elapsedMs(start, std.Io.Clock.awake.now(io));

    try testing.expect(res.exec_confirmed);
    try testing.expectEqual(proc.StopReason.timeout, res.stop_reason);
    try testing.expect(elapsed >= 50);
    try testing.expect(elapsed < 1_000);
}

test "proc: TERM-ignoring grandchild is killed by unconditional -pgid SIGKILL (no orphan survives)" {
    if (!proc.is_linux) return;

    const linux = std.os.linux;
    const io = testing.io;
    const gpa = testing.allocator;

    // Case A: Leader exits promptly on SIGTERM, while grandchild ignores SIGTERM.
    // Because waitid(WNOWAIT) keeps leader PID/PGID reserved, unconditional kill(-pgid, SIGKILL)
    // still terminates the TERM-ignoring grandchild!
    {
        var wake = try proc.WakePipe.init();
        defer wake.deinit();

        const PidCancel = struct {
            gpid: ?linux.pid_t = null,
            handle: proc.CancelHandle,

            fn onLine(ctx: *anyopaque, line: []const u8) proc.CallbackError!void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                if (self.gpid == null) {
                    const trimmed = std.mem.trim(u8, line, " \r\n");
                    self.gpid = std.fmt.parseInt(linux.pid_t, trimmed, 10) catch null;
                    if (self.gpid != null) {
                        // Cancel as soon as the TERM-ignoring grandchild is running.
                        self.handle.trigger();
                    }
                }
            }
        };

        var state: PidCancel = .{ .handle = wake.handle() };
        var res = try proc.run(gpa, io, .{
            .argv = &.{
                "/bin/sh",
                "-c",
                "trap '' TERM; /bin/sleep 60 & gpid=$!; trap - TERM; echo \"$gpid\"; while kill -0 \"$gpid\" 2>/dev/null; do /bin/sleep 0.05; done",
            },
            .on_stdout_line = .{ .context = &state, .onLine = PidCancel.onLine },
            .wake_fd = wake.read_fd,
            .interrupt_grace_ms = 500,
            .timeout_ms = 5_000,
        });
        defer res.deinit(gpa);

        const gpid = state.gpid orelse return error.TestExpectedEqual;
        defer _ = linux.kill(gpid, .KILL); // Safety net on failure

        try testing.expect(res.exec_confirmed);
        try testing.expectEqual(proc.StopReason.canceled, res.stop_reason);
        // Grandchild must be dead (no orphan survives!).
        try testing.expect(waitPidGone(io, gpid, 1_000));
    }

    // Case B: Both leader AND grandchild ignore SIGTERM -> grace expires -> unconditional SIGKILL kills both.
    {
        const PidCapture = struct {
            gpid: ?linux.pid_t = null,

            fn onLine(ctx: *anyopaque, line: []const u8) proc.CallbackError!void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                if (self.gpid == null) {
                    const trimmed = std.mem.trim(u8, line, " \r\n");
                    self.gpid = std.fmt.parseInt(linux.pid_t, trimmed, 10) catch null;
                }
            }
        };

        var cap: PidCapture = .{};
        const start = std.Io.Clock.awake.now(io);
        var res = try proc.run(gpa, io, .{
            .argv = &.{
                "/bin/sh",
                "-c",
                "trap '' TERM; /bin/sleep 60 & echo $!; wait",
            },
            .on_stdout_line = .{ .context = &cap, .onLine = PidCapture.onLine },
            .timeout_ms = 80,
            .interrupt_grace_ms = 150,
        });
        defer res.deinit(gpa);
        const elapsed = elapsedMs(start, std.Io.Clock.awake.now(io));

        const gpid = cap.gpid orelse return error.TestExpectedEqual;
        defer _ = linux.kill(gpid, .KILL);

        try testing.expect(res.exec_confirmed);
        try testing.expectEqual(proc.StopReason.timeout, res.stop_reason);
        try testing.expectEqual(proc.Term{ .signal = @backingInt(linux.SIG.KILL) }, res.term);
        try testing.expect(elapsed < 1_500);
        try testing.expect(waitPidGone(io, gpid, 1_000));
    }
}

test "proc: retained-pipe descendant hits bounded post-exit drain without spinning CPU" {
    if (!proc.is_linux) return;

    const linux = std.os.linux;
    const io = testing.io;
    const gpa = testing.allocator;

    const PidCapture = struct {
        gpid: ?linux.pid_t = null,

        fn onLine(ctx: *anyopaque, line: []const u8) proc.CallbackError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.gpid == null) {
                const trimmed = std.mem.trim(u8, line, " \r\n");
                self.gpid = std.fmt.parseInt(linux.pid_t, trimmed, 10) catch null;
            }
        }
    };

    var cap: PidCapture = .{};
    const start = std.Io.Clock.awake.now(io);
    const cpu_before = threadCpuMs();

    var res = try proc.run(gpa, io, .{
        .argv = &.{
            "/bin/sh",
            "-c",
            "/bin/sleep 30 & echo $!; exit 0",
        },
        .on_stdout_line = .{ .context = &cap, .onLine = PidCapture.onLine },
        .post_exit_drain_ms = 250,
        .timeout_ms = 5_000,
    });
    defer res.deinit(gpa);

    const elapsed = elapsedMs(start, std.Io.Clock.awake.now(io));
    const cpu_used = threadCpuMs() -| cpu_before;

    const gpid = cap.gpid orelse return error.TestExpectedEqual;
    // Clean up our test's surviving background descendant after assertions.
    defer {
        _ = linux.kill(gpid, .KILL);
        _ = waitPidGone(io, gpid, 1_000);
    }

    try testing.expect(res.exec_confirmed);
    try testing.expectEqual(proc.StopReason.exited, res.stop_reason);
    try testing.expectEqual(proc.Term{ .exited = 0 }, res.term);
    try testing.expect(res.post_exit_drain_timed_out);
    // Bounded to ~250 ms (not hanging for 30 s or 5 s)
    try testing.expect(elapsed >= 200);
    try testing.expect(elapsed < 1_500);
    // Dropping pidfd immediately prevents 100% CPU spin during post-exit drain!
    try testing.expect(res.poll_iterations < 50);
    try testing.expect(cpu_used < 100);
}

test "proc: optional stdin_eof_fd pipe-close triggers cancellation" {
    if (!proc.is_linux) return;

    const linux = std.os.linux;
    const io = testing.io;
    const gpa = testing.allocator;

    var eof_pipe: [2]linux.fd_t = .{ -1, -1 };
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&eof_pipe, .{ .CLOEXEC = true })));
    defer {
        if (eof_pipe[0] >= 0) _ = linux.close(eof_pipe[0]);
        if (eof_pipe[1] >= 0) _ = linux.close(eof_pipe[1]);
    }

    const Closer = struct {
        io: std.Io,
        write_fd: *linux.fd_t,
        closed_ns: std.atomic.Value(i64) = .init(0),

        fn runCloser(self: *@This()) void {
            self.io.sleep(.fromMilliseconds(25), .awake) catch {};
            const ts = std.Io.Clock.awake.now(self.io);
            self.closed_ns.store(@intCast(ts.nanoseconds), .release);
            const fd = self.write_fd.*;
            self.write_fd.* = -1;
            if (fd >= 0) _ = linux.close(fd);
        }
    };

    var closer: Closer = .{ .io = io, .write_fd = &eof_pipe[1] };
    const thr = try std.Thread.spawn(.{}, Closer.runCloser, .{&closer});
    defer thr.join();

    var res = try proc.run(gpa, io, .{
        .argv = &.{ "/bin/sleep", "60" },
        .stdin_eof_fd = eof_pipe[0],
        .timeout_ms = 5_000,
    });
    defer res.deinit(gpa);

    const end_ts = std.Io.Clock.awake.now(io);
    const closed_ns = closer.closed_ns.load(.acquire);
    try testing.expect(closed_ns > 0);
    const reaction_ms = @divTrunc(@as(i96, end_ts.nanoseconds) - @as(i96, closed_ns), std.time.ns_per_ms);

    try testing.expect(res.exec_confirmed);
    try testing.expectEqual(proc.StopReason.stdin_eof, res.stop_reason);
    try testing.expect(reaction_ms < 100);

    // Borrowed stdin_eof_fd must remain open (caller owns it).
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fcntl(eof_pipe[0], linux.F.GETFD, 0)));
}

test "proc: 1,000-spawn /proc/self/fd stability (500 exits + 500 ENOENT)" {
    if (!proc.is_linux) return;

    const io = testing.io;
    const gpa = testing.allocator;

    const fds_before = try countOpenFds(io);

    for (0..500) |_| {
        var res = try proc.run(gpa, io, .{
            .argv = &.{"/bin/true"},
        });
        defer res.deinit(gpa);
        try testing.expect(res.exec_confirmed);
        try testing.expect(res.term.isZeroExit());
    }

    for (0..500) |_| {
        try testing.expectError(error.SpawnFailed, proc.run(gpa, io, .{
            .argv = &.{"/nonexistent-wave1b-1000-loop"},
        }));
    }

    const fds_after = try countOpenFds(io);
    try testing.expectEqual(fds_before, fds_after);
}

test "proc: dispatched flag preserves certainty across post-fork errors vs pre-exec SpawnFailed" {
    if (!proc.is_linux) return;

    const io = testing.io;
    const gpa = testing.allocator;
    const fds_before = try countOpenFds(io);

    // 1. Definite pre-exec SpawnFailed -> dispatched == false.
    {
        var dispatched = true;
        try testing.expectError(error.SpawnFailed, proc.run(gpa, io, .{
            .argv = &.{"/nonexistent-wave3c-dispatch-check"},
            .dispatched = &dispatched,
        }));
        try testing.expect(!dispatched);
    }

    // 2. Post-fork failure before pidfd_open -> dispatched == true, child reaped, no FD leak.
    {
        var dispatched = false;
        const faults: proc.FaultHooks = .{ .fail_after_fork = true };
        try testing.expectError(error.SystemResources, proc.run(gpa, io, .{
            .argv = &.{ "/bin/sh", "-c", "sleep 5" },
            .dispatched = &dispatched,
            .faults = &faults,
            .interrupt_grace_ms = 50,
            .canceled_drain_ms = 20,
        }));
        try testing.expect(dispatched);
    }

    // 3. Post-exec poll error -> dispatched == true, child reaped, no FD leak.
    {
        var dispatched = false;
        const faults: proc.FaultHooks = .{ .fail_poll_after_exec = true };
        try testing.expectError(error.Unexpected, proc.run(gpa, io, .{
            .argv = &.{ "/bin/sh", "-c", "sleep 5" },
            .dispatched = &dispatched,
            .faults = &faults,
            .interrupt_grace_ms = 50,
            .canceled_drain_ms = 20,
        }));
        try testing.expect(dispatched);
    }

    const fds_after = try countOpenFds(io);
    try testing.expectEqual(fds_before, fds_after);
}

test "proc: continuous stdout/stderr flood cannot starve deadlines, wake cancel, or SIGKILL escalation" {
    if (!proc.is_linux) return;

    const io = testing.io;
    const gpa = testing.allocator;
    const fds_before = try countOpenFds(io);

    // 1. Continuous stdout flood + SIGTERM ignored -> timeout + SIGKILL still fires promptly!
    {
        const start = std.Io.Clock.awake.now(io);
        var res = try proc.run(gpa, io, .{
            .argv = &.{ "/bin/sh", "-c", "trap '' TERM; yes 0123456789abcdef0123456789abcdef0123456789abcdef" },
            .timeout_ms = 150,
            .interrupt_grace_ms = 100,
            .canceled_drain_ms = 50,
        });
        defer res.deinit(gpa);
        const elapsed_ms = @divTrunc(std.Io.Clock.awake.now(io).nanoseconds - start.nanoseconds, std.time.ns_per_ms);

        try testing.expect(res.exec_confirmed);
        try testing.expectEqual(proc.StopReason.timeout, res.stop_reason);
        try testing.expect(elapsed_ms < 2000);
    }

    // 2. Continuous stderr flood -> wake pipe cancellation still fires promptly!
    {
        var wp = try proc.WakePipe.init();
        defer wp.deinit();

        const Trigger = struct {
            handle: proc.CancelHandle,
            fn run(self: *@This()) void {
                const linux = std.os.linux;
                const req: linux.timespec = .{ .sec = 0, .nsec = 100 * std.time.ns_per_ms };
                _ = linux.nanosleep(&req, null);
                self.handle.trigger();
            }
        };
        var trig: Trigger = .{ .handle = wp.handle() };
        var thread = try std.Thread.spawn(.{}, Trigger.run, .{&trig});
        defer thread.join();

        const start = std.Io.Clock.awake.now(io);
        var res = try proc.run(gpa, io, .{
            .argv = &.{ "/bin/sh", "-c", "yes 0123456789abcdef0123456789abcdef >&2" },
            .wake_fd = wp.read_fd,
            .timeout_ms = 10_000,
            .interrupt_grace_ms = 100,
            .canceled_drain_ms = 50,
        });
        defer res.deinit(gpa);
        const elapsed_ms = @divTrunc(std.Io.Clock.awake.now(io).nanoseconds - start.nanoseconds, std.time.ns_per_ms);

        try testing.expect(res.exec_confirmed);
        try testing.expectEqual(proc.StopReason.canceled, res.stop_reason);
        try testing.expect(elapsed_ms < 2000);
    }

    const fds_after = try countOpenFds(io);
    try testing.expectEqual(fds_before, fds_after);
}

test "proc: retained-pipe drain deadline with unterminated stdout line sets has_partial_stdout_line" {
    if (!proc.is_linux) return;

    const io = testing.io;
    const gpa = testing.allocator;

    const Counter = struct {
        lines: usize = 0,
        fn onLine(ctx: *anyopaque, _: []const u8) proc.CallbackError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.lines += 1;
        }
    };
    var counter: Counter = .{};

    // Write one complete line + an unterminated trailing fragment, spawn a short sleeper
    // retaining stdout open, and exit 0 so post_exit_drain_ms expires before EOF.
    var res = try proc.run(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", "printf 'complete\\npartial-no-newline'; (sleep 1) &" },
        .on_stdout_line = .{ .context = &counter, .onLine = Counter.onLine },
        .post_exit_drain_ms = 50,
    });
    defer res.deinit(gpa);

    try testing.expect(res.exec_confirmed);
    try testing.expectEqual(proc.StopReason.exited, res.stop_reason);
    try testing.expect(res.term.isZeroExit());
    try testing.expectEqual(@as(usize, 1), counter.lines);
    try testing.expect(res.post_exit_drain_timed_out);
    try testing.expect(res.has_partial_stdout_line);
}
