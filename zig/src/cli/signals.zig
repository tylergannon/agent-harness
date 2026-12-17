//! CLI-only POSIX signal bridge (SIGINT/SIGTERM/SIGHUP -> wake pipe) (Wave 3B).
const std = @import("std");

pub const SignalBridge = struct {
    wake_read_fd: std.posix.fd_t = -1,
    wake_write_fd: std.posix.fd_t = -1,
};
