//! CLI-only POSIX signal watcher (`SIGINT`, `SIGTERM`, `SIGHUP` -> private self-pipe).
//!
//! Never installed by library code (`agent` module). Preserves `std.Io.Threaded`'s
//! `SIGPIPE` and `SIGIO` handlers untouched, and preserves `SIG_IGN` on `SIGHUP`
//! and `SIGINT` (so `nohup` and background `&` shells are respected).
//!
//! Self-pipe contract:
//! - Read end is **blocking** (`O_CLOEXEC` only) so `std.Io.File.readStreaming` blocks
//!   cleanly inside `std.Io.Select` without ever returning `WouldBlock`.
//! - Write end is `O_NONBLOCK | O_CLOEXEC` so the async-signal-safe handler never blocks.
//! - On the first signal: atomically records the triggering signal number, restores
//!   `SIG_DFL` on all installed (non-ignored) handled signals (so any second signal,
//!   including mixed `SIGINT` -> `SIGTERM`, is immediately fatal without clobbering
//!   inherited `SIG_IGN`), and writes 1 byte to the self-pipe.

const std = @import("std");
const builtin = @import("builtin");

const is_linux = builtin.os.tag == .linux;
const fd_t = if (is_linux) std.os.linux.fd_t else i32;

const MASK_INT: u8 = 1 << 0;
const MASK_TERM: u8 = 1 << 1;
const MASK_HUP: u8 = 1 << 2;

var g_wake_write_fd = std.atomic.Value(i32).init(-1);
var g_received_signal = std.atomic.Value(u32).init(0);
var g_installed_mask = std.atomic.Value(u8).init(0);

pub const InstallError = error{
    UnsupportedPlatform,
    SystemResources,
    SigactionFailed,
    Unexpected,
};

pub const SignalWatcher = struct {
    read_fd: fd_t = -1,
    write_fd: fd_t = -1,
    old_int: SavedAction = undefined,
    old_term: SavedAction = undefined,
    old_hup: SavedAction = undefined,
    installed_int: bool = false,
    installed_term: bool = false,
    installed_hup: bool = false,

    const SavedAction = if (is_linux) std.os.linux.Sigaction else void;

    /// Creates a private `O_CLOEXEC` self-pipe (blocking read end, `O_NONBLOCK` write end)
    /// and installs handlers on `SIGINT`, `SIGTERM`, and `SIGHUP` with all three masked in `sa_mask`.
    /// Preserves inherited `SIG_IGN` dispositions on `SIGINT` and `SIGHUP`.
    pub fn install() InstallError!SignalWatcher {
        if (!is_linux) return error.UnsupportedPlatform;

        const linux = std.os.linux;
        var fds: [2]linux.fd_t = .{ -1, -1 };
        const pipe_rc = linux.pipe2(&fds, .{ .CLOEXEC = true });
        switch (linux.errno(pipe_rc)) {
            .SUCCESS => {},
            .MFILE, .NFILE, .NOMEM => return error.SystemResources,
            else => return error.Unexpected,
        }
        errdefer {
            _ = linux.close(fds[0]);
            _ = linux.close(fds[1]);
        }

        // Set O_NONBLOCK ONLY on the write end; keep the read end blocking for File.readStreaming!
        const get_rc = linux.fcntl(fds[1], linux.F.GETFL, 0);
        if (linux.errno(get_rc) != .SUCCESS) return error.Unexpected;
        const nonblock_bit: usize = 1 << @bitOffsetOf(linux.O, "NONBLOCK");
        if (linux.errno(linux.fcntl(fds[1], linux.F.SETFL, get_rc | nonblock_bit)) != .SUCCESS) {
            return error.Unexpected;
        }

        // Probe existing dispositions for SIGINT and SIGHUP BEFORE modifying anything so
        // inherited SIG_IGN (e.g. `nohup` or background `&` shells) is never transiently overridden.
        var old_int: linux.Sigaction = undefined;
        var old_term: linux.Sigaction = undefined;
        var old_hup: linux.Sigaction = undefined;

        if (linux.errno(linux.sigaction(.INT, null, &old_int)) != .SUCCESS) {
            return error.SigactionFailed;
        }
        if (linux.errno(linux.sigaction(.HUP, null, &old_hup)) != .SUCCESS) {
            return error.SigactionFailed;
        }

        const want_int = !isIgnored(old_int);
        const want_hup = !isIgnored(old_hup);

        var mask_bits: u8 = MASK_TERM;
        if (want_int) mask_bits |= MASK_INT;
        if (want_hup) mask_bits |= MASK_HUP;

        g_received_signal.store(0, .release);
        g_installed_mask.store(mask_bits, .release);
        errdefer g_installed_mask.store(0, .release);
        g_wake_write_fd.store(fds[1], .release);
        errdefer g_wake_write_fd.store(-1, .release);

        var mask = linux.sigemptyset();
        linux.sigaddset(&mask, .INT);
        linux.sigaddset(&mask, .TERM);
        linux.sigaddset(&mask, .HUP);

        const sa: linux.Sigaction = .{
            .handler = .{ .handler = handleSignal },
            .mask = mask,
            .flags = 0,
        };

        var installed_int = false;
        if (want_int) {
            if (linux.errno(linux.sigaction(.INT, &sa, &old_int)) != .SUCCESS) {
                return error.SigactionFailed;
            }
            if (isIgnored(old_int)) {
                _ = linux.sigaction(.INT, &old_int, null);
                _ = g_installed_mask.fetchAnd(~MASK_INT, .acq_rel);
            } else {
                installed_int = true;
            }
        }
        errdefer if (installed_int) {
            _ = linux.sigaction(.INT, &old_int, null);
        };

        if (linux.errno(linux.sigaction(.TERM, &sa, &old_term)) != .SUCCESS) {
            return error.SigactionFailed;
        }
        const installed_term = true;
        errdefer if (installed_term) {
            _ = linux.sigaction(.TERM, &old_term, null);
        };

        var installed_hup = false;
        if (want_hup) {
            if (linux.errno(linux.sigaction(.HUP, &sa, &old_hup)) != .SUCCESS) {
                return error.SigactionFailed;
            }
            if (isIgnored(old_hup)) {
                _ = linux.sigaction(.HUP, &old_hup, null);
                _ = g_installed_mask.fetchAnd(~MASK_HUP, .acq_rel);
            } else {
                installed_hup = true;
            }
        }

        return .{
            .read_fd = fds[0],
            .write_fd = fds[1],
            .old_int = old_int,
            .old_term = old_term,
            .old_hup = old_hup,
            .installed_int = installed_int,
            .installed_term = installed_term,
            .installed_hup = installed_hup,
        };
    }

    /// Restores exact original signal dispositions and closes the private self-pipe cleanly.
    pub fn deinit(self: *SignalWatcher) void {
        if (is_linux) {
            const linux = std.os.linux;
            if (self.installed_int) {
                _ = linux.sigaction(.INT, &self.old_int, null);
                self.installed_int = false;
            }
            if (self.installed_term) {
                _ = linux.sigaction(.TERM, &self.old_term, null);
                self.installed_term = false;
            }
            if (self.installed_hup) {
                _ = linux.sigaction(.HUP, &self.old_hup, null);
                self.installed_hup = false;
            }
            g_installed_mask.store(0, .release);
            g_wake_write_fd.store(-1, .release);
            if (self.read_fd >= 0) {
                _ = linux.close(self.read_fd);
                self.read_fd = -1;
            }
            if (self.write_fd >= 0) {
                _ = linux.close(self.write_fd);
                self.write_fd = -1;
            }
        }
    }

    /// Blocks cooperatively on the private self-pipe until a handled signal arrives or
    /// the current `std.Io` task is canceled. Intended for use inside `std.Io.Select`.
    pub fn wait(self: *const SignalWatcher, io: std.Io) void {
        if (!is_linux or self.read_fd < 0) return;
        if (self.receivedSignal() != null) return;
        const f: std.Io.File = .{
            .handle = self.read_fd,
            .flags = .{ .nonblocking = false },
        };
        var buf: [16]u8 = undefined;
        _ = f.readStreaming(io, &.{&buf}) catch return;
    }

    /// Returns the first triggering signal number (`1`=SIGHUP, `2`=SIGINT, `15`=SIGTERM), or `null`.
    pub fn receivedSignal(self: *const SignalWatcher) ?u8 {
        _ = self;
        const raw = g_received_signal.load(.acquire);
        if (raw == 0 or raw > 127) return null;
        return @intCast(raw);
    }

    /// Returns POSIX signal exit code (`128 + sig`: `129`, `130`, `143`), or `null` if unsignaled.
    pub fn exitCode(self: *const SignalWatcher) ?u8 {
        const sig = self.receivedSignal() orelse return null;
        return 128 + sig;
    }
};

fn isIgnored(act: std.os.linux.Sigaction) bool {
    const linux = std.os.linux;
    return (act.flags & linux.SA.SIGINFO) == 0 and act.handler.handler == linux.SIG.IGN;
}

fn handleSignal(sig: std.os.linux.SIG) callconv(.c) void {
    if (!is_linux) return;
    const linux = std.os.linux;

    const raw: u32 = @intCast(@backingInt(sig));
    _ = g_received_signal.cmpxchgStrong(0, raw, .acq_rel, .acquire);

    // Restore SIG_DFL ONLY on the signals we actually installed (preserving any inherited
    // SIG_IGN on SIGHUP/SIGINT) while all 3 are masked in sa_mask, so any subsequent handled
    // signal (including mixed SIGINT -> SIGTERM) terminates immediately.
    const installed = g_installed_mask.load(.acquire);
    const dfl: linux.Sigaction = .{
        .handler = .{ .handler = linux.SIG.DFL },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    if ((installed & MASK_INT) != 0) _ = linux.sigaction(.INT, &dfl, null);
    if ((installed & MASK_TERM) != 0) _ = linux.sigaction(.TERM, &dfl, null);
    if ((installed & MASK_HUP) != 0) _ = linux.sigaction(.HUP, &dfl, null);

    const wfd = g_wake_write_fd.load(.acquire);
    if (wfd >= 0) {
        const byte: [1]u8 = .{1};
        while (true) {
            const rc = linux.write(wfd, &byte, 1);
            switch (linux.errno(rc)) {
                .INTR => continue,
                else => return,
            }
        }
    }
}

// ============================================================================
// Inline unit tests
// ============================================================================

const testing = std.testing;

fn dummyTestHandler(_: std.os.linux.SIG) callconv(.c) void {}

fn queryAction(sig: std.os.linux.SIG) !std.os.linux.Sigaction {
    const linux = std.os.linux;
    var act: linux.Sigaction = undefined;
    if (linux.errno(linux.sigaction(sig, null, &act)) != .SUCCESS) {
        return error.SigactionFailed;
    }
    return act;
}

test "signals: install and deinit restore exact previous Sigaction structs" {
    if (!is_linux) return;
    const linux = std.os.linux;

    const orig_int = try queryAction(.INT);
    const orig_term = try queryAction(.TERM);
    const orig_hup = try queryAction(.HUP);
    defer {
        _ = linux.sigaction(.INT, &orig_int, null);
        _ = linux.sigaction(.TERM, &orig_term, null);
        _ = linux.sigaction(.HUP, &orig_hup, null);
    }

    var custom_mask = linux.sigemptyset();
    linux.sigaddset(&custom_mask, .USR1);
    const custom_sa: linux.Sigaction = .{
        .handler = .{ .handler = dummyTestHandler },
        .mask = custom_mask,
        .flags = linux.SA.RESTART,
    };
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.INT, &custom_sa, null)));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.TERM, &custom_sa, null)));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.HUP, &custom_sa, null)));

    // Capture kernel-normalized Sigaction (includes arch SA.RESTORER bit) before install.
    const before_int = try queryAction(.INT);
    const before_term = try queryAction(.TERM);
    const before_hup = try queryAction(.HUP);

    var watcher = try SignalWatcher.install();
    try testing.expect(watcher.installed_int);
    try testing.expect(watcher.installed_term);
    try testing.expect(watcher.installed_hup);

    // While installed, all three point to handleSignal.
    try testing.expectEqual(@as(?linux.Sigaction.handler_fn, handleSignal), (try queryAction(.INT)).handler.handler);
    try testing.expectEqual(@as(?linux.Sigaction.handler_fn, handleSignal), (try queryAction(.TERM)).handler.handler);
    try testing.expectEqual(@as(?linux.Sigaction.handler_fn, handleSignal), (try queryAction(.HUP)).handler.handler);

    watcher.deinit();
    try testing.expect(!watcher.installed_int);
    try testing.expect(!watcher.installed_term);
    try testing.expect(!watcher.installed_hup);
    try testing.expectEqual(@as(fd_t, -1), watcher.read_fd);
    try testing.expectEqual(@as(fd_t, -1), watcher.write_fd);

    // Exact previous handler, flags, and mask must be restored on all three signals.
    const after_int = try queryAction(.INT);
    const after_term = try queryAction(.TERM);
    const after_hup = try queryAction(.HUP);

    try testing.expectEqual(before_int.handler.handler, after_int.handler.handler);
    try testing.expectEqual(before_int.flags, after_int.flags);
    try testing.expectEqual(before_int.mask, after_int.mask);

    try testing.expectEqual(before_term.handler.handler, after_term.handler.handler);
    try testing.expectEqual(before_term.flags, after_term.flags);
    try testing.expectEqual(before_term.mask, after_term.mask);

    try testing.expectEqual(before_hup.handler.handler, after_hup.handler.handler);
    try testing.expectEqual(before_hup.flags, after_hup.flags);
    try testing.expectEqual(before_hup.mask, after_hup.mask);
}

test "signals: preserves SIG_IGN on SIGHUP and SIGINT across install, signal delivery, and deinit" {
    if (!is_linux) return;
    const linux = std.os.linux;

    const orig_int = try queryAction(.INT);
    const orig_term = try queryAction(.TERM);
    const orig_hup = try queryAction(.HUP);
    defer {
        _ = linux.sigaction(.INT, &orig_int, null);
        _ = linux.sigaction(.TERM, &orig_term, null);
        _ = linux.sigaction(.HUP, &orig_hup, null);
    }

    const ign: linux.Sigaction = .{
        .handler = .{ .handler = linux.SIG.IGN },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    const dfl: linux.Sigaction = .{
        .handler = .{ .handler = linux.SIG.DFL },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.INT, &ign, null)));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.HUP, &ign, null)));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.TERM, &dfl, null)));

    var watcher = try SignalWatcher.install();
    defer watcher.deinit();

    // SIGINT and SIGHUP must NOT be overridden; SIGTERM IS installed.
    try testing.expect(!watcher.installed_int);
    try testing.expect(!watcher.installed_hup);
    try testing.expect(watcher.installed_term);
    try testing.expect(isIgnored(try queryAction(.INT)));
    try testing.expect(isIgnored(try queryAction(.HUP)));
    try testing.expectEqual(@as(?linux.Sigaction.handler_fn, handleSignal), (try queryAction(.TERM)).handler.handler);

    // Raising ignored SIGHUP and SIGINT must NOT wake or record a signal.
    const pid = linux.getpid();
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.kill(pid, .HUP)));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.kill(pid, .INT)));
    try testing.expectEqual(@as(?u8, null), watcher.receivedSignal());
    try testing.expectEqual(@as(?u8, null), watcher.exitCode());

    // Delivering SIGTERM triggers handleSignal, which restores SIG_DFL on SIGTERM
    // while keeping SIG_IGN intact on SIGHUP and SIGINT!
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.kill(pid, .TERM)));
    try testing.expectEqual(@as(?u8, @intCast(@backingInt(linux.SIG.TERM))), watcher.receivedSignal());
    try testing.expectEqual(@as(?u8, 143), watcher.exitCode());

    try testing.expect(isIgnored(try queryAction(.INT)));
    try testing.expect(isIgnored(try queryAction(.HUP)));
    try testing.expectEqual(@as(?linux.Sigaction.handler_fn, linux.SIG.DFL), (try queryAction(.TERM)).handler.handler);

    watcher.deinit();
    try testing.expect(isIgnored(try queryAction(.INT)));
    try testing.expect(isIgnored(try queryAction(.HUP)));
    try testing.expectEqual(@as(?linux.Sigaction.handler_fn, linux.SIG.DFL), (try queryAction(.TERM)).handler.handler);
}

fn waitWatcherTask(watcher: *const SignalWatcher, io: std.Io) void {
    watcher.wait(io);
}

test "signals: self-pipe wakes concurrent wait(io) on signal delivery and cancels cleanly when unsignaled" {
    if (!is_linux) return;
    const linux = std.os.linux;
    const io = testing.io;

    const orig_int = try queryAction(.INT);
    const orig_term = try queryAction(.TERM);
    const orig_hup = try queryAction(.HUP);
    defer {
        _ = linux.sigaction(.INT, &orig_int, null);
        _ = linux.sigaction(.TERM, &orig_term, null);
        _ = linux.sigaction(.HUP, &orig_hup, null);
    }

    const dfl: linux.Sigaction = .{
        .handler = .{ .handler = linux.SIG.DFL },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.INT, &dfl, null)));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.TERM, &dfl, null)));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.HUP, &dfl, null)));

    // 1. Cooperative cancellation of wait(io) when no signal arrives.
    {
        var watcher = try SignalWatcher.install();
        defer watcher.deinit();

        var fut = try io.concurrent(waitWatcherTask, .{ &watcher, io });
        try io.sleep(.fromMilliseconds(20), .awake);
        fut.cancel(io);
        try testing.expectEqual(@as(?u8, null), watcher.receivedSignal());
        try testing.expectEqual(@as(?u8, null), watcher.exitCode());
    }

    // 2. Real signal delivery wakes concurrent wait(io) via self-pipe and records exit code.
    {
        var watcher = try SignalWatcher.install();
        defer watcher.deinit();

        var fut = try io.concurrent(waitWatcherTask, .{ &watcher, io });
        try io.sleep(.fromMilliseconds(20), .awake);

        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.kill(linux.getpid(), .TERM)));
        fut.await(io);

        try testing.expectEqual(@as(?u8, @intCast(@backingInt(linux.SIG.TERM))), watcher.receivedSignal());
        try testing.expectEqual(@as(?u8, 143), watcher.exitCode());
    }
}
