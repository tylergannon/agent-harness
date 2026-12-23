//! A single prompt on stdin, JSONL on stdout, and line diagnostics on stderr.
//! The provider can emit any number of borrowed events per line.
const std = @import("std");
const builtin = @import("builtin");
const agent = @import("root.zig");
const Io = std.Io;
const Child = std.process.Child;
const posix = std.posix;
const poll_interval: Io.Duration = .fromMilliseconds(20);
/// How long a provider gets between SIGTERM and SIGKILL. Claude and Codex kill
/// the command they are running within 40ms of the SIGTERM, which SIGKILL alone
/// would leave running. Codex then waits out its own 2s shutdown.
const kill_grace: Io.Duration = .fromMilliseconds(400);

/// A one-way cancellation signal. Keep this alive until the turn and any
/// callers of trigger have finished.
pub const Cancel = struct {
    state: Wake,

    pub fn init() !Cancel {
        return .{ .state = try .init() };
    }

    pub fn deinit(self: *Cancel) void {
        self.state.deinit();
    }

    /// Safe to call from a POSIX signal handler.
    pub fn trigger(self: *const Cancel) void {
        self.state.trigger();
    }

    pub fn isTriggered(self: *const Cancel) !bool {
        return self.state.triggered();
    }
};

/// Becomes readable once `cancel` is triggered, and stays so. Only for this
/// package's own poll loops. Do not read from it. Not exported by root.zig.
pub fn cancelFd(cancel: *const Cancel) posix.fd_t {
    return cancel.state.pollFd();
}

/// A pipe that makes a poll loop return. Package-internal: `Cancel` and
/// `Steering` are the public handles built on it.
pub const Wake = struct {
    fds: [2]posix.fd_t,

    pub fn init() !Wake {
        return .{ .fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true }) };
    }

    pub fn deinit(self: *Wake) void {
        for (self.fds) |fd| Io.Threaded.closeFd(fd);
        self.* = undefined;
    }

    pub fn trigger(self: *const Wake) void {
        const errno: ?*c_int = if (builtin.link_libc) std.c._errno() else null;
        const saved = if (errno) |value| value.* else 0;
        defer if (errno) |value| {
            value.* = saved;
        };
        while (posix.errno(posix.system.write(self.fds[1], "\x01", 1)) == .INTR) {}
    }

    pub fn triggered(self: *const Wake) !bool {
        var ready = [1]posix.pollfd{.{ .fd = self.fds[0], .events = posix.POLL.IN, .revents = 0 }};
        _ = try posix.poll(&ready, 0);
        return ready[0].revents & posix.POLL.IN != 0;
    }

    pub fn pollFd(self: *const Wake) posix.fd_t {
        return self.fds[0];
    }

    /// Forgets earlier triggers. Look for work after this, not before.
    pub fn drain(self: *const Wake) void {
        var bytes: [64]u8 = undefined;
        while (posix.read(self.fds[0], &bytes)) |n| {
            if (n < bytes.len) return;
        } else |_| {}
    }
};

// Keep the kernel operations for process groups and nonblocking reaping
// together. The stdlib selects the POSIX ABI at comptime.
pub const Posix = struct {
    pub fn reap(child: *Child, flags: u32) !?Child.Term {
        var status: c_int = undefined;
        while (true) {
            const rc = posix.system.waitpid(child.id.?, &status, @intCast(flags));
            switch (posix.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return null;
                    child.id = null;
                    return Io.Threaded.statusToTerm(@bitCast(status));
                },
                .INTR => continue,
                else => |err| return posix.unexpectedErrno(err),
            }
        }
    }

    fn signalGroup(pgid: posix.pid_t, signal: posix.SIG) bool {
        while (true) switch (posix.errno(posix.system.kill(-pgid, signal))) {
            .SUCCESS, .PERM => return true,
            .INTR => continue,
            else => return false,
        };
    }

    pub fn terminate(io: Io, child: *Child, pgid: posix.pid_t) void {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);

        _ = signalGroup(pgid, .TERM);
        const deadline = Io.Clock.Timestamp.fromNow(io, .{ .raw = kill_grace, .clock = .awake });
        while (true) {
            if (child.id != null) _ = reap(child, posix.W.NOHANG) catch break;
            // The leader may exit before other processes in its group.
            const probe: posix.SIG = @fromBackingInt(0);
            if (child.id == null and !signalGroup(pgid, probe)) return;
            const remaining = deadline.durationFromNow(io).raw;
            if (remaining.nanoseconds <= 0) break;
            io.sleep(.{ .nanoseconds = @min(poll_interval.nanoseconds, remaining.nanoseconds) }, .awake) catch unreachable;
        }
        _ = signalGroup(pgid, .KILL);
        if (child.id != null) _ = reap(child, 0) catch {};
    }
};

pub fn run(
    io: Io,
    gpa: std.mem.Allocator,
    options: std.process.SpawnOptions,
    turn: agent.Turn,
    stream: anytype,
    sink: anytype,
) !Child.Term {
    return runWithOptions(io, gpa, options, .{}, turn, stream, sink);
}

pub const RunOptions = struct { send_stdin: bool = true };

pub fn runWithOptions(
    io: Io,
    gpa: std.mem.Allocator,
    options: std.process.SpawnOptions,
    run_options: RunOptions,
    turn: agent.Turn,
    stream: anytype,
    sink: anytype,
) !Child.Term {
    try checkCancelled(turn.cancel);
    var spawn = options;
    spawn.stdin = if (run_options.send_stdin) .pipe else .ignore;
    spawn.stdout = .pipe;
    spawn.stderr = .pipe;
    spawn.pgid = 0;
    var child = try spawnProvider(io, gpa, spawn, sink);
    const pgid = child.id.?;
    var finished = false;
    defer cleanup(io, &child, if (finished) null else pgid);

    var storage: Io.File.MultiReader.Buffer(2) = undefined;
    var pipes: Io.File.MultiReader = undefined;
    pipes.init(gpa, io, storage.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer pipes.deinit();
    const out = pipes.reader(0);
    const err = pipes.reader(1);
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var writes: Io.Group = .init;
    var written: Io.File.Writer.Error!void = undefined;
    if (run_options.send_stdin) {
        try writes.concurrent(io, writePrompt, .{ io, child.stdin.?, turn.prompt, &written });
        child.stdin = null; // The writer owns this handle from here on.
    }
    defer if (run_options.send_stdin) writes.cancel(io);

    var idle = idleDeadline(io, turn.idle_timeout);
    while (true) {
        try checkCancelled(turn.cancel);
        const tool_open = @hasDecl(@TypeOf(stream.*), "hasPendingTools") and stream.hasPendingTools();
        if (tool_open) idle = idleDeadline(io, turn.idle_timeout);
        const active_idle = if (tool_open) null else idle;
        // Keep the cancellation byte in the pipe so subsequent turns can
        // observe it too. Bound each fill when a cancellation handle is present.
        const timeout = if (turn.cancel != null) pollingDeadline(io, active_idle) else active_idle;
        const buffered = out.bufferedLen() + err.bufferedLen();
        pipes.fill(4096, if (timeout) |d| .{ .deadline = d } else .none) catch |e| switch (e) {
            error.EndOfStream => break,
            error.Timeout => {
                try checkCancelled(turn.cancel);
                if (!tool_open) if (idle) |d| if (d.durationFromNow(io).raw.nanoseconds <= 0) return error.IdleTimeout;
                continue;
            },
            else => return e,
        };
        try checkCancelled(turn.cancel);
        try pipes.checkAnyError();
        if (out.bufferedLen() + err.bufferedLen() != buffered) idle = idleDeadline(io, turn.idle_timeout);
        while (std.mem.findScalar(u8, err.buffered(), '\n')) |end| {
            try emitDiagnostic(&scratch, err.buffered()[0..end], sink);
            err.toss(end + 1);
        }
        while (std.mem.findScalar(u8, out.buffered(), '\n')) |end| {
            try stream.onLine(gpa, scratch.allocator(), out.buffered()[0..end], sink);
            _ = scratch.reset(.{ .retain_with_limit = 64 * 1024 });
            out.toss(end + 1);
            if (@hasDecl(@TypeOf(stream.*), "isComplete") and stream.isComplete()) return .{ .exited = 0 };
        }
    }
    try pipes.checkAnyError();
    if (err.bufferedLen() > 0) try emitDiagnostic(&scratch, err.buffered(), sink);
    if (out.bufferedLen() != 0) return error.IncompleteTurn;

    const term = try waitForExit(io, &child, idle, turn.cancel);
    if (run_options.send_stdin) {
        // A descendant may still hold the stdin read end after the provider exits.
        writes.cancel(io);
    }
    try io.checkCancel();
    if (run_options.send_stdin) written catch |e| switch (e) {
        error.Canceled => {}, // Joining can interrupt a pending write.
        else => return e,
    };
    finished = true;
    return term;
}

/// Starts a provider, or reports why it could not start.
pub fn spawnProvider(io: Io, gpa: std.mem.Allocator, options: std.process.SpawnOptions, sink: anytype) !Child {
    return std.process.spawn(io, options) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        // No child received stdin. Preserve the OS diagnostic and distinguish
        // this from the same I/O errors after delivery has begun.
        const message = try std.fmt.allocPrint(gpa, "Could not start {s} ({s}). Check that the provider CLI is installed and available on PATH.", .{ options.argv[0], @errorName(err) });
        defer gpa.free(message);
        try sink.onEvent(agent.Event{ .diagnostic = .{ .message = message, .failure = true } });
        return error.ProviderLaunchFailed;
    };
}

fn writePrompt(io: Io, stdin: Io.File, prompt: []const u8, result: *Io.File.Writer.Error!void) void {
    defer stdin.close(io);
    result.* = stdin.writeStreamingAll(io, prompt) catch |err| switch (err) {
        error.BrokenPipe => {},
        else => err,
    };
}

pub fn cleanup(io: Io, child: *Child, failed_group: ?posix.pid_t) void {
    if (failed_group) |pgid| Posix.terminate(io, child, pgid);
    for ([_]*?Io.File{ &child.stdin, &child.stdout, &child.stderr }) |pipe| {
        if (pipe.*) |file| file.close(io);
        pipe.* = null;
    }
}

pub fn checkCancelled(cancel: ?*const Cancel) !void {
    if (cancel) |handle| if (try handle.isTriggered()) return error.Cancelled;
}

pub fn idleDeadline(io: Io, timeout: ?Io.Duration) ?Io.Clock.Timestamp {
    return if (timeout) |d| .fromNow(io, .{ .raw = d, .clock = .awake }) else null;
}

fn pollingDeadline(io: Io, idle: ?Io.Clock.Timestamp) Io.Clock.Timestamp {
    const next = Io.Clock.Timestamp.fromNow(io, .{ .raw = poll_interval, .clock = .awake });
    if (idle) |d| if (d.raw.nanoseconds < next.raw.nanoseconds) return d;
    return next;
}

pub fn waitForExit(io: Io, child: *Child, idle: ?Io.Clock.Timestamp, cancel: ?*const Cancel) !Child.Term {
    while (true) {
        try checkCancelled(cancel);
        try io.checkCancel();
        if (try Posix.reap(child, posix.W.NOHANG)) |term| return term;
        if (idle) |d| if (d.durationFromNow(io).raw.nanoseconds <= 0) return error.IdleTimeout;
        try pollingDeadline(io, idle).wait(io);
    }
}

pub fn emitDiagnostic(scratch: *std.heap.ArenaAllocator, raw: []const u8, sink: anytype) !void {
    const message = try sanitizeUtf8(scratch.allocator(), raw);
    try sink.onEvent(agent.Event{ .diagnostic = .{ .message = message } });
    _ = scratch.reset(.{ .retain_with_limit = 64 * 1024 });
}

/// Borrows valid input. Otherwise allocates a replacement string in scratch,
/// substituting U+FFFD for each maximal invalid UTF-8 subpart.
pub fn sanitizeUtf8(scratch: std.mem.Allocator, raw: []const u8) ![]const u8 {
    if (std.unicode.utf8ValidateSlice(raw)) return raw;
    var result: std.ArrayList(u8) = .empty;
    var rest = raw;
    while (rest.len > 0) {
        const lead = rest[0];
        const width = switch (lead) {
            0x00...0x7f, 0xc2...0xf4 => std.unicode.utf8ByteSequenceLength(lead) catch unreachable,
            else => 0,
        };
        var prefix: usize = 1;
        while (prefix < width and prefix < rest.len) : (prefix += 1) {
            const low: u8 = if (prefix == 1 and lead == 0xe0) 0xa0 else if (prefix == 1 and lead == 0xf0) 0x90 else 0x80;
            const high: u8 = if (prefix == 1 and lead == 0xed) 0x9f else if (prefix == 1 and lead == 0xf4) 0x8f else 0xbf;
            if (rest[prefix] < low or rest[prefix] > high) break;
        }
        const bytes = if (prefix == width) rest[0..prefix] else &std.unicode.replacement_character_utf8;
        try result.appendSlice(scratch, bytes);
        rest = rest[prefix..];
    }
    return result.items;
}

test "stderr sanitizer borrows valid input without allocating" {
    for ([_][]const u8{ "", "ascii\x00", "¢ € 💡 �" }) |raw| {
        const sanitized = try sanitizeUtf8(std.testing.failing_allocator, raw);
        try std.testing.expectEqual(raw.ptr, sanitized.ptr);
        try std.testing.expectEqualStrings(raw, sanitized);
    }
}

test "stderr sanitizer replaces invalid UTF-8 subparts" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const cases = [_]struct { raw: []const u8, expected: []const u8 }{
        .{ .raw = "a\xffb\x80¢", .expected = "a�b�¢" },
        .{ .raw = "\xc2", .expected = "�" },
        .{ .raw = "\xe2\x82!", .expected = "�!" },
        .{ .raw = "\xf0\x9f\x92", .expected = "�" },
        .{ .raw = "\xf0\x9f€", .expected = "�€" },
        .{ .raw = "\xc0\xaf\xe0\x80\xaf", .expected = "�����" },
        .{ .raw = "\xed\xa0\x80", .expected = "���" },
        .{ .raw = "\xf4\x90\x80\x80\xf5", .expected = "�����" },
        .{ .raw = "\xf4\x8f\xbf\xbf\x81\x00", .expected = "\xf4\x8f\xbf\xbf�\x00" },
    };
    for (cases) |case| {
        const sanitized = try sanitizeUtf8(scratch.allocator(), case.raw);
        try std.testing.expect(std.unicode.utf8ValidateSlice(sanitized));
        try std.testing.expectEqualStrings(case.expected, sanitized);
    }
}

test "Cancel.isTriggered stays set after trigger" {
    var cancel = try Cancel.init();
    defer cancel.deinit();
    try std.testing.expect(!try cancel.isTriggered());
    cancel.trigger();
    try std.testing.expect(try cancel.isTriggered());
    try std.testing.expect(try cancel.isTriggered());
}

test "a drained Wake can be triggered again" {
    var wake = try Wake.init();
    defer wake.deinit();
    for (0..100) |_| wake.trigger();
    try std.testing.expect(try wake.triggered());
    wake.drain();
    try std.testing.expect(!try wake.triggered());
    wake.trigger();
    try std.testing.expect(try wake.triggered());
}

test "runWithOptions stops a lingering child after its terminal line with stdin ignored" {
    const Stream = struct {
        complete: bool = false,

        pub fn onLine(self: *@This(), _: std.mem.Allocator, _: std.mem.Allocator, line: []const u8, sink: anytype) !void {
            try std.testing.expectEqualStrings("done", line);
            self.complete = true;
            try sink.onEvent(.{ .diagnostic = .{ .message = line } });
        }

        pub fn isComplete(self: *const @This()) bool {
            return self.complete;
        }
    };
    const Sink = struct {
        reject: bool,

        pub fn onEvent(self: @This(), _: agent.Event) !void {
            if (self.reject) return error.ObserverStopped;
        }
    };
    const io = std.testing.io;
    const options: std.process.SpawnOptions = .{ .argv = &.{
        "/bin/sh", "-c", "if IFS= read -r line; then exit 42; fi; printf 'done\\n'; exec /bin/sleep 30",
    } };
    const turn: agent.Turn = .{ .prompt = "must not be delivered\n", .access = .full, .idle_timeout = .fromSeconds(5) };
    for ([_]bool{ false, true }) |reject| {
        const start = Io.Clock.awake.now(io);
        var stream: Stream = .{};
        const term = runWithOptions(io, std.testing.allocator, options, .{ .send_stdin = false }, turn, &stream, Sink{ .reject = reject });
        if (reject) {
            try std.testing.expectError(error.ObserverStopped, term);
        } else {
            try std.testing.expectEqual(Child.Term{ .exited = 0 }, try term);
        }
        try std.testing.expect(stream.isComplete());
        try std.testing.expect(start.durationTo(Io.Clock.awake.now(io)).nanoseconds < Io.Duration.fromSeconds(4).nanoseconds);
    }
}

test "runWithOptions suppresses idle timeout while stream reports pending tools" {
    const Stream = struct {
        open_tools: usize = 0,
        complete: bool = false,

        pub fn onLine(self: *@This(), _: std.mem.Allocator, _: std.mem.Allocator, line: []const u8, _: anytype) !void {
            if (std.mem.eql(u8, line, "start")) self.open_tools += 1;
            if (std.mem.eql(u8, line, "end")) self.open_tools -|= 1;
            if (std.mem.eql(u8, line, "done")) self.complete = true;
        }

        pub fn hasPendingTools(self: *const @This()) bool {
            return self.open_tools > 0;
        }

        pub fn isComplete(self: *const @This()) bool {
            return self.complete;
        }
    };
    const Sink = struct {
        pub fn onEvent(_: @This(), _: agent.Event) !void {}
    };
    const io = std.testing.io;
    var stream: Stream = .{};
    const term = try runWithOptions(io, std.testing.allocator, .{
        .argv = &.{ "/bin/sh", "-c", "printf 'start\\n'; sleep 1; printf 'end\\ndone\\n'" },
    }, .{ .send_stdin = false }, .{ .prompt = "", .access = .full, .idle_timeout = .fromMilliseconds(300) }, &stream, Sink{});
    try std.testing.expectEqual(Child.Term{ .exited = 0 }, term);
    try std.testing.expect(stream.isComplete());
    try std.testing.expect(!stream.hasPendingTools());
}
