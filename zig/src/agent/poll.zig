//! Package-internal deadlines, cancellation checks, and polled POSIX descriptor I/O.
const std = @import("std");
const process = @import("process.zig");
const Io = std.Io;
const Child = std.process.Child;
const Cancel = process.Cancel;
const posix = std.posix;

pub const Deadline = Io.Clock.Timestamp;

pub fn within(io: Io, duration: Io.Duration) Deadline {
    return .fromNow(io, .{ .clock = .awake, .raw = duration });
}

pub fn makeDeadline(io: Io, timeout: ?Io.Duration) ?Deadline {
    return if (timeout) |duration| within(io, duration) else null;
}

pub fn expired(io: Io, end: Deadline) bool {
    return end.durationFromNow(io).raw.nanoseconds <= 0;
}

pub fn earlier(a: Deadline, b: Deadline) Deadline {
    return if (b.compare(.lt, a)) b else a;
}

pub fn checkDeadline(io: Io, deadline: ?Deadline) !void {
    if (deadline) |end| if (expired(io, end)) return error.Timeout;
}

pub fn checkCancelled(cancel: ?*const Cancel) !void {
    if (cancel) |handle| if (try handle.isTriggered()) return error.Cancelled;
}

pub fn remainingMillis(end: Deadline, io: Io) i32 {
    const ns = end.durationFromNow(io).raw.nanoseconds;
    if (ns <= 0) return 0;
    const ms = 1 + @divTrunc(ns - 1, std.time.ns_per_ms);
    return @intCast(@min(ms, std.math.maxInt(i32)));
}

/// Polled descriptor I/O and process reaping with deadlines and cancellation.
pub const Posix = struct {
    pub fn setNonblocking(fd: posix.fd_t) !void {
        const bits = try fcntl(fd, posix.F.GETFL, 0);
        var flags: posix.O = @bitCast(@as(u32, @intCast(bits)));
        flags.NONBLOCK = true;
        _ = try fcntl(fd, posix.F.SETFL, @as(u32, @bitCast(flags)));
    }

    fn fcntl(fd: posix.fd_t, command: i32, arg: u32) !usize {
        while (true) {
            const rc = posix.system.fcntl(fd, command, arg);
            switch (posix.errno(rc)) {
                .SUCCESS => return @intCast(rc),
                .INTR => continue,
                else => |err| return posix.unexpectedErrno(err),
            }
        }
    }

    pub fn killCommand(pid: posix.pid_t) void {
        while (posix.errno(posix.system.kill(pid, .KILL)) == .INTR) {}
    }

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

    pub fn waitReady(fd: posix.fd_t, io: Io, events: i16, deadline: ?Deadline, cancel: ?*const Cancel) !void {
        var fds: [2]posix.pollfd = .{
            .{ .fd = fd, .events = events, .revents = 0 },
            .{ .fd = if (cancel) |handle| process.cancelFd(handle) else -1, .events = posix.POLL.IN, .revents = 0 },
        };
        const monitored = fds[0..@as(usize, if (cancel == null) 1 else 2)];
        while (true) {
            try checkCancelled(cancel);
            const ms: i32 = if (deadline) |end| remainingMillis(end, io) else -1;
            const ready = try posix.poll(monitored, ms);
            if (fds[1].revents & posix.POLL.IN != 0) return error.Cancelled;
            try checkCancelled(cancel);
            try checkDeadline(io, deadline);
            if (ready == 0) continue;

            const revents = fds[0].revents;
            if (revents & posix.POLL.NVAL != 0) return error.InvalidSocket;
            if (revents & events != 0) return;
            // A final read can still deliver bytes or EOF after hangup.
            if (events == posix.POLL.IN and revents & posix.POLL.HUP != 0) return;
            if (revents & posix.POLL.ERR != 0) return error.SocketError;
            if (revents & posix.POLL.HUP != 0) return error.Closed;
        }
    }

    pub fn read(fd: posix.fd_t, io: Io, bytes: []u8, deadline: ?Deadline, cancel: ?*const Cancel) !usize {
        while (true) {
            try waitReady(fd, io, posix.POLL.IN, deadline, cancel);
            return posix.read(fd, bytes) catch |err| switch (err) {
                error.WouldBlock => continue,
                else => return err,
            };
        }
    }

    pub fn writeAll(fd: posix.fd_t, io: Io, bytes: []const u8, deadline: ?Deadline, cancel: ?*const Cancel) !void {
        var remaining = bytes;
        while (remaining.len > 0) {
            try waitReady(fd, io, posix.POLL.OUT, deadline, cancel);
            const iovec: [1]posix.iovec_const = .{.{ .base = remaining.ptr, .len = remaining.len }};
            const message: posix.msghdr_const = .{
                .name = null,
                .namelen = 0,
                .iov = &iovec,
                .iovlen = iovec.len,
                .control = null,
                .controllen = 0,
                .flags = 0,
            };
            const rc = posix.system.sendmsg(fd, &message, posix.MSG.NOSIGNAL);
            switch (posix.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return error.Closed;
                    remaining = remaining[@intCast(rc)..];
                },
                .INTR, .AGAIN => continue,
                .PIPE, .CONNRESET, .NOTCONN => return error.Closed,
                else => |err| return posix.unexpectedErrno(err),
            }
        }
    }
};
