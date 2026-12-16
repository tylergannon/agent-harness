//! Keep the real readers reachable for stack reports and disassembly.
const std = @import("std");
const reader = @import("reader.zig");
const types = @import("fixtures").types;
const Calls = reader.Reader(types.Expression, .calls);
const Frames = reader.Reader(types.Expression, .frames);
const Report = reader.Reader(types.Report, .frames);

export fn frameBytes() usize {
    return @sizeOf(Frames.Frame);
}

export fn calls(a: *std.mem.Allocator, json: *const []const u8, plan: *reader.Facts, trace: *reader.Trace, out: *types.Expression) bool {
    out.* = Calls.decode(a.*, json.*, plan, .{ .depth = 64 }, trace) catch return false;
    return true;
}

export fn frames(a: *std.mem.Allocator, json: *const []const u8, plan: *reader.Facts, trace: *reader.Trace, out: *types.Expression, stack: *[]Frames.Frame) bool {
    out.* = Frames.decode(a.*, json.*, plan, .{ .depth = stack.len, .frames = stack.* }, trace) catch return false;
    return true;
}

export fn acyclic(a: *std.mem.Allocator, json: *const []const u8, plan: *reader.Facts, trace: *reader.Trace, out: *types.Report) bool {
    out.* = Report.decode(a.*, json.*, plan, {}, trace) catch return false;
    return true;
}
