//! CLI argument declarations and parsing (Wave 3B).
//! Wave 0 gate verifies `zig-clap` 0.13.0 compiles on Zig 0.17.1.
const std = @import("std");
const clap = @import("clap");

pub const params = clap.parseParamsComptime(
    \\-h, --help                 Display this help and exit.
    \\-v, --version              Display version and exit.
    \\<str>...
    \\
);

pub const ParseResult = clap.Result(clap.Help, &params, clap.parsers.default);

pub fn parse(gpa: std.mem.Allocator, args: std.process.Args, diag: *clap.Diagnostic) !ParseResult {
    return clap.parse(clap.Help, &params, clap.parsers.default, args, .{
        .diagnostic = diag,
        .allocator = gpa,
    });
}
