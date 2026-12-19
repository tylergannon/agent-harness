//! CLI-only POSIX signal watcher (`SIGINT`, `SIGTERM`, `SIGHUP` -> private self-pipe).
//!
//! Never installed by library code (`agent` module). Preserves `std.Io.Threaded`'s
//! `SIGPIPE` and `SIGIO` handlers untouched.
//!
//! Self-pipe contract:
//! - Read end is **blocking** (`O_CLOEXEC` only) so `std.Io.File.readStreaming` blocks
//!   cleanly inside `std.Io.Select` without ever returning `WouldBlock`.
//! - Write end is `O_NONBLOCK | O_CLOEXEC` so the async-signal-safe handler never blocks.
//! - On the first signal: atomically records the triggering signal number, restores
//!   `SIG_DFL` on all three signals (so any second signal, including mixed
//!   `SIGINT` -> `SIGTERM`, is immediately fatal), and writes 1 byte to the self-pipe.

const std = @import("std");
const builtin = @import("builtin");

const is_linux = builtin.os.tag == .linux;
const fd_t = if (is_linux) std.os.linux.fd_t else i32;

var g_wake_write_fd = std.atomic.Value(i32).init(-1);
var g_received_signal = std.atomic.Value(u32).init(0);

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
    installed: bool = false,

    const SavedAction = if (is_linux) std.os.linux.Sigaction else void;

    /// Creates a private `O_CLOEXEC` self-pipe (blocking read end, `O_NONBLOCK` write end)
    /// and installs handlers on `SIGINT`, `SIGTERM`, and `SIGHUP` with all three masked in `sa_mask`.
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

        g_received_signal.store(0, .release);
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

        var old_int: linux.Sigaction = undefined;
        var old_term: linux.Sigaction = undefined;
        var old_hup: linux.Sigaction = undefined;

        if (linux.errno(linux.sigaction(.INT, &sa, &old_int)) != .SUCCESS) {
            return error.SigactionFailed;
        }
        errdefer _ = linux.sigaction(.INT, &old_int, null);

        if (linux.errno(linux.sigaction(.TERM, &sa, &old_term)) != .SUCCESS) {
            return error.SigactionFailed;
        }
        errdefer _ = linux.sigaction(.TERM, &old_term, null);

        if (linux.errno(linux.sigaction(.HUP, &sa, &old_hup)) != .SUCCESS) {
            return error.SigactionFailed;
        }

        return .{
            .read_fd = fds[0],
            .write_fd = fds[1],
            .old_int = old_int,
            .old_term = old_term,
            .old_hup = old_hup,
            .installed = true,
        };
    }

    /// Restores original signal dispositions and closes the private self-pipe cleanly.
    pub fn deinit(self: *SignalWatcher) void {
        if (is_linux) {
            const linux = std.os.linux;
            if (self.installed) {
                _ = linux.sigaction(.INT, &self.old_int, null);
                _ = linux.sigaction(.TERM, &self.old_term, null);
                _ = linux.sigaction(.HUP, &self.old_hup, null);
                self.installed = false;
            }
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

fn handleSignal(sig: std.os.linux.SIG) callconv(.c) void {
    if (!is_linux) return;
    const linux = std.os.linux;

    const raw: u32 = @intCast(@backingInt(sig));
    _ = g_received_signal.cmpxchgStrong(0, raw, .acq_rel, .acquire);

    // Restore SIG_DFL on all 3 handled signals while all 3 are masked in sa_mask,
    // so any subsequent signal (including mixed SIGINT -> SIGTERM) terminates immediately.
    const dfl: linux.Sigaction = .{
        .handler = .{ .handler = linux.SIG.DFL },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    _ = linux.sigaction(.INT, &dfl, null);
    _ = linux.sigaction(.TERM, &dfl, null);
    _ = linux.sigaction(.HUP, &dfl, null);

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
