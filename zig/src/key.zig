const std = @import("std");
const Cursor = @import("cursor.zig");
const text = @import("text.zig");
const Shape = @import("facts.zig").Shape;
const E = @import("diag.zig").WireError;
pub fn colon(c: *Cursor) E!void {
    c.ws();
    try c.need(':');
    c.ws();
}

// Checkpoint on every miss. No key length bound or decoded key buffer.
pub fn match(c: *Cursor, name: []const u8) E!bool {
    var copy = c.*;
    if (!try text.matches(&copy, name)) return false;
    c.pos = copy.pos;
    return true;
}
pub fn Members(comptime T: type, comptime tag: ?[]const u8) type {
    const F = Shape(T);
    const count = F.fields.len;
    const Mask = @Int(.unsigned, count + @intFromBool(tag != null));
    const max_key_len: usize = blk: {
        @setEvalBranchQuota(1000 + 10 * count);
        var m: usize = if (tag) |name| name.len else 0;
        for (F.fields) |f| m = @max(m, f.name.len);
        break :blk m;
    };
    return struct {
        const Self = @This();
        seen: Mask = 0,
        prediction: usize = 0,
        fn identify(self: Self, c: *Cursor) E!usize {
            @setEvalBranchQuota(1000 + 32 * count);
            if (count > 0) {
                switch (self.prediction) {
                    inline 0...(count - 1) => |i| {
                        const tok = F.fields[i].token;
                        if (std.mem.startsWith(u8, c.input[c.pos..], tok)) {
                            c.pos += tok.len;
                            c.ws();
                            return i;
                        }
                    },
                    else => {},
                }
            }
            const start = c.pos;
            var scratch: [max_key_len]u8 = undefined;
            const decoded = (try text.readKey(c, &scratch)) orelse return c.fail(error.UnknownKey, start);
            if (tag) |name| {
                if (Cursor.Monitor.active) |trace| trace.key_comparisons += 1;
                if (decoded.len == name.len and std.mem.eql(u8, decoded, name)) {
                    try colon(c);
                    return count;
                }
            }
            inline for (F.fields, 0..) |f, i| {
                if (Cursor.Monitor.active) |trace| trace.key_comparisons += 1;
                if (decoded.len == f.name.len and std.mem.eql(u8, decoded, f.name)) {
                    try colon(c);
                    return i;
                }
            }
            return c.fail(error.UnknownKey, start);
        }
        pub fn mark(self: *Self, c: *Cursor, id: usize, at: usize) E!void {
            if (@bitSizeOf(Mask) == 0) unreachable;
            const bit = @as(Mask, 1) << @intCast(id);
            if (self.seen & bit != 0) return c.fail(error.DuplicateKey, at);
            self.seen |= bit;
            self.prediction = if (id == count) 0 else id + 1;
        }
        pub fn next(self: *Self, c: *Cursor) E!usize {
            const start = c.pos;
            const id = try self.identify(c);
            try self.mark(c, id, start);
            return id;
        }
        pub fn finish(self: Self, c: *Cursor) E!void {
            const required: Mask = F.required | (if (tag != null) @as(Mask, 1) << count else 0);
            if (self.seen & required != required) return c.fail(error.MissingKey, c.pos - 1);
        }
    };
}
