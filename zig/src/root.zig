//! Agent Harness for Zig.
const std = @import("std");
const facts = @import("facts.zig");
const layout = @import("region.zig");
const node = @import("node.zig");
const key = @import("key.zig");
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
                if (facts.Shape(T).kind == .tagged) {
                    const F = facts.Shape(T);
                    var first = c;
                    first.ws();
                    try first.need('{');
                    first.ws();
                    const early = blk: {
                        if (Cursor.Monitor.active) |trace| trace.choosing += 1;
                        defer if (Cursor.Monitor.active) |trace| {
                            trace.choosing -= 1;
                        };
                        break :blk first.peek() == '"' and try key.match(&first, F.tag);
                    };
                    if (early) {
                        const index = blk: {
                            if (Cursor.Monitor.active) |trace| trace.choosing += 1;
                            defer if (Cursor.Monitor.active) |trace| {
                                trace.choosing -= 1;
                            };
                            try key.colon(&first);
                            break :blk try node.select(T, &first);
                        };
                        if (Cursor.Monitor.active) |trace| trace.selections += 1;
                        inline for (F.fields, 0..) |f, i| {
                            if (i == index) {
                                result = @unionInit(T, f.name, undefined);
                                if (facts.Shape(f.T).mode == .place_now) {
                                    try node.record(f.T, .decode, &first, {}, &@field(result, f.name), F.tag, true);
                                    try first.finish();
                                    return result;
                                } else {
                                    const resume_pos = first.pos;
                                    const plan = try layout.measureContinuation(f.T, &first, F.tag);
                                    const storage: []u8 = if (plan.total == 0) &.{} else try region.alignedAlloc(u8, .fromByteUnits(layout.Plan(f.T).alignment), plan.total);
                                    first.pos = resume_pos;
                                    try layout.constructContinuation(T, f.T, &first, &plan, storage, &@field(result, f.name), F.tag);
                                    return result;
                                }
                            }
                        }
                        unreachable;
                    }
                }
                const plan = try layout.measure(T, &c);
                const storage: []u8 = if (plan.total == 0) &.{} else try region.alignedAlloc(u8, .fromByteUnits(layout.Plan(T).alignment), plan.total);
                c.pos = 0;
                try layout.construct(T, &c, &plan, storage, &result);
            }
            return result;
        }
    };
}
