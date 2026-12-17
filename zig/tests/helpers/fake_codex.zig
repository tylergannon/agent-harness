//! Self-contained Zig fake `codex` test helper executable (Wave 1C).
const std = @import("std");

pub fn main(init: std.process.Init) u8 {
    var buf: [256]u8 = undefined;
    var w = std.Io.File.stdout().writer(init.io, &buf);
    w.interface.writeAll("{\"type\":\"stub\"}\n") catch return 1;
    w.interface.flush() catch return 1;
    return 0;
}
