//! Consume each structural mask immediately. Only string state and the
//! stack of expected closing delimiters survive into the next block.
const b = @import("common.zig");
const ref = @import("scalar.zig");
const t = @import("std").testing;

const Strings = struct {
    escapes: b.Escapes = .{},
    inside: bool = false,

    fn quoted(self: *Strings, bytes: b.Bytes) b.Mask {
        // Inclusive prefix XOR toggles at every unescaped quote.
        var bits = self.escapes.quotes(bytes);
        inline for (.{ 1, 2, 4, 8 }) |shift| bits ^= bits << shift;
        if (self.inside) bits = ~bits;
        self.inside = bits >> 15 != 0;
        return bits;
    }
};

fn count(src: []const u8) !b.Array {
    if (src.len == 0) return error.Incomplete;
    if (src[0] != '[') return error.ExpectedArray;
    const first = b.skipSpace(src, 1);
    if (first == src.len) return error.Incomplete;
    if (src[first] == ']') return .{ .count = 0, .end = first + 1 };

    var strings: Strings = .{};
    var close: [64]u8 = undefined;
    close[0] = ']';
    var depth: usize = 1;
    var n: usize = 1;
    var i: usize = 1;
    while (i < src.len) {
        const block = b.load(src[i..]);
        const brackets = b.eq(block, '[') | b.eq(block, ']') | b.eq(block, '{') | b.eq(block, '}');
        var events = (brackets | b.eq(block, ',')) & ~strings.quoted(block);
        while (events != 0) : (events &= events - 1) {
            const pos = i + @ctz(events);
            switch (src[pos]) {
                ',' => if (depth == 1) {
                    n += 1;
                },
                '[', '{' => |c| {
                    if (depth == close.len) return error.DepthExceeded;
                    close[depth] = if (c == '[') ']' else '}';
                    depth += 1;
                },
                ']', '}' => |c| {
                    depth -= 1;
                    if (close[depth] != c) return error.MismatchedClose;
                    if (depth == 0) return .{ .count = n, .end = pos + 1 };
                },
                else => unreachable,
            }
        }
        i += @min(src.len - i, b.width);
    }
    return error.Incomplete;
}

test "ignore delimiters in strings, arrays, object keys and values" {
    try ref.checkArray(count, "\r \n", 0);
    try ref.checkArray(count, "\"a,b\", [1,2], \"]\"", 3);
    try ref.checkArray(count,
        \\{"a,[}":"],\"", "b":[{},[1,2],false]}, [], "", null, true
    , 5);
    try ref.checkArray(count,
        \\"\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\\",[{]}","\\\\",["\u005d",42],{}
    , 4);
}

test "delimiters must pair and the stack includes the root" {
    try t.expectError(error.MismatchedClose, count("[{\"key\":[1,2]} }"));
    try t.expectError(error.MismatchedClose, count("[{]"));
    try t.expectError(error.Incomplete, count("[\"still in string ]"));
    const full = @as([64]u8, @splat('[')) ++ @as([64]u8, @splat(']'));
    try ref.checkArray(count, full[1 .. full.len - 1], 1);
    try t.expectError(error.DepthExceeded, count("[" ++ full ++ "]"));
}
