const Cursor = @import("cursor.zig");
const E = @import("diag.zig").WireError;
const text = @import("text.zig");

pub fn value(comptime depth: usize, c: *Cursor) E!void {
    var closes: [depth]u8 = undefined;
    var top: usize = 0;
    const start = c.pos;
    while (c.pos < c.input.len) {
        switch (c.peek()) {
            '"' => try text.findEnd(c),
            '{', '[' => |b| {
                if (top == depth) return c.fail(error.DepthExceeded, c.pos);
                if (depth != 0) closes[top] = if (b == '{') '}' else ']';
                top += 1;
                c.pos += 1;
            },
            '}', ']' => |b| {
                if (depth == 0 or top == 0 or closes[top - 1] != b) return c.fail(error.Syntax, c.pos);
                top -= 1;
                c.pos += 1;
            },
            else => {
                if (top == 0) {
                    while (c.pos < c.input.len) switch (c.peek()) {
                        ' ', '\t', '\r', '\n', ',', ']', '}', '[', '{', '"' => break,
                        else => c.pos += 1,
                    };
                    if (c.pos == start) return c.fail(error.Syntax, start);
                    return;
                }
                c.pos += 1;
            },
        }
        if (top == 0) return;
    }
    return c.fail(error.Syntax, c.pos);
}
