//! Agent Harness for Zig.
const std = @import("std");
const facts = @import("facts.zig");
const layout = @import("region.zig");
const node = @import("node.zig");
const Cursor = @import("cursor.zig");
const d = @import("diag.zig");
pub const Diagnostic = d.Diagnostic;
pub const Segment = d.Segment;
pub const Reason = d.Reason;
const encoder = @import("encode.zig");
pub const EncodeError = encoder.Error;
pub const DecodeError = d.WireError || error{OutOfMemory};

pub fn Codec(comptime T: type) type {
    facts.validate(T);
    return struct {
        pub fn encode(w: *std.Io.Writer, value: T) EncodeError!void {
            return encoder.write(T, w, &value);
        }
        pub fn writeSchema(w: *std.Io.Writer) std.Io.Writer.Error!void {
            return @import("schema.zig").write(T, w);
        }
        pub fn decode(region: std.mem.Allocator, input: []const u8, diag: ?*Diagnostic) DecodeError!T {
            var c: Cursor = .{ .input = input, .diag = diag };
            var result: T = undefined;
            if (facts.Shape(T).mode == .place_now) {
                try node.read(T, .decode, &c, {}, 0, &result);
                try c.finish();
            } else {
                const plan = try layout.measure(T, &c);
                const storage: []u8 = if (plan.total == 0) &.{} else try region.alignedAlloc(u8, .fromByteUnits(layout.Plan(T).alignment), plan.total);
                c.pos = 0;
                layout.construct(T, &c, &plan, storage, &result);
            }
            return result;
        }
    };
}
