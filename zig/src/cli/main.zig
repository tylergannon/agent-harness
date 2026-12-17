//! Single-process `agent` CLI entrypoint (Wave 3B).
const std = @import("std");
const clap = @import("clap");
const agent = @import("agent");
const codec = @import("codec");
const args_mod = @import("args.zig");
const signals = @import("signals.zig");
const rex = @import("rex.zig");

pub const version_string = "agent 0.1.0-dev (zig)";

pub fn main(init: std.process.Init) u8 {
    _ = agent;
    _ = codec;
    _ = signals;
    _ = rex;

    var diag: clap.Diagnostic = .{};
    var res = args_mod.parse(init.gpa, init.minimal.args, &diag) catch |err| {
        diag.reportToFile(init.io, .stderr(), err) catch {};
        return 2;
    };
    defer res.deinit();

    if (res.args.version != 0) {
        var buf: [256]u8 = undefined;
        var w = std.Io.File.stdout().writer(init.io, &buf);
        w.interface.writeAll(version_string ++ "\n") catch return 1;
        w.interface.flush() catch return 1;
        return 0;
    }

    if (res.args.help != 0) {
        var buf: [512]u8 = undefined;
        var w = std.Io.File.stdout().writer(init.io, &buf);
        w.interface.writeAll("Usage: agent [options] <prompt>\n") catch return 1;
        w.interface.flush() catch return 1;
        return 0;
    }

    var buf: [256]u8 = undefined;
    var w = std.Io.File.stderr().writer(init.io, &buf);
    w.interface.writeAll("agent CLI stub (Wave 0)\n") catch {};
    w.interface.flush() catch {};
    return 2;
}
