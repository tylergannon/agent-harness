//! CLI-only POSIX signal bridge (`SIGINT`, `SIGTERM`, `SIGHUP` -> `WakePipe`).
//!
//! Never installed by library code (`agent` module). Preserves `std.Io.Threaded`'s
//! `SIGPIPE` and `SIGIO` handlers untouched.
//!
//! Signal semantics (Sprint 0019 §3.7):
//! - Masks all three handled signals (`SIGINT`, `SIGTERM`, `SIGHUP`) in `sa_mask`
//!   during handler invocation so a concurrent second distinct signal cannot race
//!   before dispositions are restored.
//! - On the first signal: atomically records the triggering signal number, restores
//!   `SIG_DFL` on all three signals (so any second signal, including mixed
//!   `SIGINT` -> `SIGTERM`, is immediately fatal), and writes 1 nonblocking byte
//!   to `WakePipe` (`CancelHandle`) so the active `poll()` loop cancels cooperatively.
//! - Restores the original signal dispositions and closes the wake pipe cleanly
//!   on `deinit()`.

const std = @import("std");
const builtin = @import("builtin");
const agent = @import("agent");

const is_linux = builtin.os.tag == .linux;

var g_wake_write_fd = std.atomic.Value(i32).init(-1);
var g_received_signal = std.atomic.Value(u32).init(0);

pub const InstallError = agent.WakePipe.InitError || error{
    SigactionFailed,
};

pub const SignalBridge = struct {
    wake_pipe: agent.WakePipe,
    old_int: SavedAction = undefined,
    old_term: SavedAction = undefined,
    old_hup: SavedAction = undefined,
    installed: bool = false,

    const SavedAction = if (is_linux) std.os.linux.Sigaction else void;

    /// Creates a nonblocking `O_CLOEXEC` wake pipe and installs handlers on
    /// `SIGINT`, `SIGTERM`, and `SIGHUP` with all three masked in `sa_mask`.
    pub fn install() InstallError!SignalBridge {
        if (!is_linux) return error.UnsupportedPlatform;

        const linux = std.os.linux;
        var pipe = try agent.WakePipe.init();
        errdefer pipe.deinit();

        g_received_signal.store(0, .release);
        g_wake_write_fd.store(pipe.write_fd, .release);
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
            .wake_pipe = pipe,
            .old_int = old_int,
            .old_term = old_term,
            .old_hup = old_hup,
            .installed = true,
        };
    }

    /// Restores original signal dispositions and closes the wake pipe cleanly.
    pub fn deinit(self: *SignalBridge) void {
        if (is_linux and self.installed) {
            const linux = std.os.linux;
            _ = linux.sigaction(.INT, &self.old_int, null);
            _ = linux.sigaction(.TERM, &self.old_term, null);
            _ = linux.sigaction(.HUP, &self.old_hup, null);
            self.installed = false;
        }
        g_wake_write_fd.store(-1, .release);
        self.wake_pipe.deinit();
    }

    pub fn wakeFd(self: *const SignalBridge) agent.proc.fd_t {
        return self.wake_pipe.read_fd;
    }

    pub fn cancelHandle(self: *const SignalBridge) agent.CancelHandle {
        return self.wake_pipe.handle();
    }

    /// Returns the first triggering signal number (`1`=SIGHUP, `2`=SIGINT, `15`=SIGTERM), or `null`.
    pub fn receivedSignal(self: *const SignalBridge) ?u8 {
        _ = self;
        const raw = g_received_signal.load(.acquire);
        if (raw == 0 or raw > 127) return null;
        return @intCast(raw);
    }

    /// Returns POSIX signal exit code (`128 + sig`: `129`, `130`, `143`), or `null` if unsignaled.
    pub fn exitCode(self: *const SignalBridge) ?u8 {
        const sig = self.receivedSignal() orelse return null;
        return 128 + sig;
    }
};

fn handleSignal(sig: std.os.linux.SIG) callconv(.c) void {
    if (!is_linux) return;
    const linux = std.os.linux;

    const raw: u32 = @intCast(@intFromEnum(sig));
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
        agent.WakePipe.triggerFd(wfd);
    }
}
