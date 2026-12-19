//! CLI-only POSIX signal watcher (`SIGINT`, `SIGTERM`, `SIGHUP` -> private self-pipe).
//!
//! Thin CLI wrapper around `agent.os.SignalTrap`. Never installed by library code
//! (`agent` module). Preserves `std.Io.Threaded`'s `SIGPIPE` and `SIGIO` handlers
//! untouched, and preserves inherited `SIG_IGN` on `SIGHUP` and `SIGINT`.

const std = @import("std");
const os = @import("agent").os;

pub const InstallError = os.SignalTrapError;
pub const SignalWatcher = os.SignalTrap;

// ============================================================================
// Inline unit tests (OS-level sigaction & delivery tests live in tests/os_test.zig)
// ============================================================================

const testing = std.testing;

fn waitWatcherTask(watcher: *const SignalWatcher, io: std.Io) void {
    watcher.wait(io);
}

test "signals: SignalWatcher installs, cancels wait(io) cleanly, and deinits" {
    const io = testing.io;
    var watcher = try SignalWatcher.install();
    defer watcher.deinit();

    try testing.expect(watcher.installedTerm());
    try testing.expectEqual(@as(?u8, null), watcher.receivedSignal());
    try testing.expectEqual(@as(?u8, null), watcher.exitCode());

    var fut = try io.concurrent(waitWatcherTask, .{ &watcher, io });
    try io.sleep(.fromMilliseconds(20), .awake);
    fut.cancel(io);

    try testing.expectEqual(@as(?u8, null), watcher.receivedSignal());
    try testing.expectEqual(@as(?u8, null), watcher.exitCode());
}
