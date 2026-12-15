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
pub const DecodeError = d.WireError || error{ OutOfMemory, SizeOverflow };

/// Generate the reader, encoder and schema for a closed, finite answer type.
pub fn Codec(comptime T: type) type {
    facts.validate(T);
    return struct {
        /// Emit one value. The caller owns flushing and any partial prefix.
        pub fn encode(w: *std.Io.Writer, value: T) EncodeError!void {
            return encoder.write(T, w, &value);
        }

        /// Project the same wire rules into a closed JSON Schema.
        pub fn writeSchema(w: *std.Io.Writer) std.Io.Writer.Error!void {
            return @import("schema.zig").write(T, w);
        }

        /// Decode one complete immutable answer. Retained slices live until
        /// the region is reset. Only wire errors write the optional diagnostic.
        pub fn decode(region: std.mem.Allocator, input: []const u8, diag: ?*Diagnostic) DecodeError!T {
            var c: Cursor = .{ .input = input, .diag = diag };
            var result: T = undefined;
            if (facts.Shape(T).mode == .place_now) {
                try node.read(T, .decode, &c, {}, &result);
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
