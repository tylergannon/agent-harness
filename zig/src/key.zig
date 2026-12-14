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
    return struct {
        const Self = @This();
        seen: Mask = 0,
        prediction: usize = 0,
        fn identify(self: Self, c: *Cursor) E!usize {
            inline for (F.fields, 0..) |f, i| {
                if (self.prediction == i and std.mem.startsWith(u8, c.input[c.pos..], f.token)) {
                    c.pos += f.token.len;
                    c.ws();
                    return i;
                }
            }
            if (tag) |name| if (try match(c, name)) {
                try colon(c);
                return count;
            };
            inline for (F.fields, 0..) |f, i| {
                if (try match(c, f.name)) {
                    try colon(c);
                    return i;
                }
            }
            if (c.peek() != '"') return c.fail(error.Syntax, c.pos);
            if (count == 0 and tag == null) {
                var copy = c.*;
                _ = try text.measure(&copy);
            }
            return c.fail(error.UnknownKey, c.pos);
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
