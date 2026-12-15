//! Pair reservation, checked UTF-8 delivery and boundary-only binding.
//! The production emit kernel assumes measured capacity. Here it is unknown.
const std = @import("std");
const Cursor = @import("../../src/cursor.zig");
const s = @import("workspace.zig");
const t = std.testing;
pub const Error = @import("layout.zig").Error || @import("../../src/diag.zig").WireError;

fn unit(c: *Cursor) Error!u16 {
    var v: u16 = 0;
    for (0..4) |_| {
        const n = std.fmt.charToDigit(c.peek(), 16) catch return error.InvalidText;
        c.pos += 1;
        v = (v << 4) | n;
    }
    return v;
}
fn escaped(c: *Cursor, buf: *[4]u8) Error![]const u8 {
    if (c.pos == c.input.len) return error.InvalidText;
    const b = c.input[c.pos];
    c.pos += 1;
    buf[0] = switch (b) {
        '"', '/', '\\' => b,
        'b' => 8,
        'f' => 12,
        'n' => 10,
        'r' => 13,
        't' => 9,
        'u' => {
            const high = try unit(c);
            const cp: u21 = if (std.unicode.utf16IsHighSurrogate(high)) blk: {
                if (!c.take('\\') or !c.take('u')) return error.InvalidText;
                break :blk std.unicode.utf16DecodeSurrogatePair(&.{ high, try unit(c) }) catch return error.InvalidText;
            } else high;
            return buf[0 .. std.unicode.utf8Encode(cp, buf) catch return error.InvalidText];
        },
        else => return error.InvalidText,
    };
    return buf[0..1];
}

pub const Sink = struct {
    tail: []u8,
    used: usize = 0,
    visits: usize = 0,
    copied: usize = 0,
    unescaped: usize = 0,
    fn write(self: *Sink, bytes: []const u8, escape: bool) Error!void {
        if (bytes.len > self.tail.len - self.used) return error.DestinationFull;
        @memcpy(self.tail[self.used..][0..bytes.len], bytes);
        self.used += bytes.len;
        if (escape) self.unescaped += bytes.len else self.copied += bytes.len;
    }
    pub fn capture(self: *Sink, c: *Cursor, work: *s.Work) Error!void {
        try work.ensure(work.widths.pair());
        const start = c.pos;
        const old = self.used;
        try c.need('"');
        self.visits += 1;
        while (!c.take('"')) {
            if (c.take('\\')) {
                var buf: [4]u8 = undefined;
                try self.write(try escaped(c, &buf), true);
                continue;
            }
            const first = c.pos;
            while (c.pos < c.input.len) switch (c.peek()) {
                0...31 => return error.InvalidText,
                '"', '\\' => break,
                else => c.pos += 1,
            };
            if (c.pos == c.input.len) return error.InvalidText;
            const run = c.input[first..c.pos];
            if (!std.unicode.utf8ValidateSlice(run)) return error.InvalidText;
            try self.write(run, false);
        }
        try work.pair(c.pos - start, self.used - old);
    }
};
pub const Frozen = struct {
    // The backing belongs to the caller and may ultimately supply []u8 fields.
    // Construction only slices it. No emit or copy method is available here.
    pool: []u8,
    pos: usize = 0,
    pair_slot: ?usize = null,
    pub fn bind(self: *Frozen, c: *Cursor, r: *s.Reader, w: s.Widths) Error![]u8 {
        const q = try r.take(w.quoted);
        self.pair_slot = r.last;
        const d = try r.take(w.decoded);
        if (self.pair_slot.? + w.quoted.size() != r.last.?) return error.Invariant;
        if (c.peek() != '"' or q < 2 or q > c.input.len - c.pos or d > q - 2 or c.input[c.pos + q - 1] != '"') return error.Invariant;
        if (self.pos > self.pool.len or d > self.pool.len - self.pos) return error.Invariant;
        const slice = self.pool[self.pos..][0..d];
        c.pos += q;
        self.pos += d;
        return slice;
    }
};

test "independent spellings, no body access on bind, empty and repeated intervals" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "\"\"", "" },                                              .{ "\"ab\"", "ab" }, .{ "\"a\\u0062\"", "ab" }, .{ "\"\\u0000\"", "\x00" },
        .{ "\"é\"", "é" },
        .{ "\"\\uD83D\\uDE00\"", "😀" },
        .{ "\"\\b\\f\\n\\r\\t\\/\\\"\\\\\"", "\x08\x0c\n\r\t/\"\\" },
    };
    var space: [256]u8 = undefined;
    var scratch: [128]u8 = undefined;
    var work = s.Work.fixed(&scratch, .{});
    var sink: Sink = .{ .tail = &space };
    for (cases) |pair| {
        var c: Cursor = .{ .input = pair[0] };
        try sink.capture(&c, &work);
        try c.finish();
    }
    var frozen: Frozen = .{ .pool = space[0..sink.used] };
    var r: s.Reader = .{ .bytes = try work.seal() };
    var offset: usize = 0;
    for (cases) |pair| {
        // Deliberately unreadable bodies discriminate jumping from scanning.
        var token: [32]u8 = @splat(0xff);
        token[0] = '"';
        token[pair[0].len - 1] = '"';
        var c: Cursor = .{ .input = token[0..pair[0].len] };
        const value = try frozen.bind(&c, &r, .{});
        try c.finish();
        try t.expectEqualStrings(pair[1], value);
        try t.expectEqual(@intFromPtr(space[offset..].ptr), @intFromPtr(value.ptr));
        offset += pair[1].len;
    }
    try t.expectEqual(cases.len, sink.visits);
    try t.expectEqual(offset, sink.copied + sink.unescaped);
    try t.expectEqual(offset, frozen.pos);
}
test "reject malformed escapes, truncated raw scalars, raw controls and overlong UTF-8" {
    var buf: [64]u8 = undefined;
    var dst: [32]u8 = undefined;
    for ([_][]const u8{ "\"\\", "\"\\udfff\"", "\"\\ud800\\u0000\"", "\"\\ud800\"", "\"\\u0g00\"", "\"\xc0\x80\"", "\"\xf0\x9f\"", "\"\xed\xa0\x80\"", "\"\x00\"", "\"x", "\"\\x\"" }) |wire| {
        var w = s.Work.fixed(&buf, .{});
        var sink: Sink = .{ .tail = &dst };
        var c: Cursor = .{ .input = wire };
        try t.expectError(error.InvalidText, sink.capture(&c, &w));
        try t.expectEqual(0, w.left);
    }
}
test "short pair preflight, short destination and invalid binding bounds" {
    var buf: [16]u8 = undefined;
    var dst: [2]u8 = @splat(0xcc);
    var sink: Sink = .{ .tail = dst[0..1] };
    var c: Cursor = .{ .input = "\"ab\"" };
    var w = s.Work.fixed(buf[0..15], .{});
    try t.expectError(error.PlanFull, sink.capture(&c, &w));
    try t.expectEqual(0, c.pos);
    w = s.Work.fixed(&buf, .{});
    try t.expectError(error.DestinationFull, sink.capture(&c, &w));
    try t.expectEqual(0xcc, dst[1]);
    for ([_][2]usize{ .{ 1, 0 }, .{ 3, 1 }, .{ 4, 3 }, .{ 5, 2 }, .{ 4, 2 } }) |v| {
        try w.reset();
        try w.pair(v[0], v[1]);
        var r: s.Reader = .{ .bytes = try w.seal() };
        var f: Frozen = .{ .pool = dst[0..1] };
        c.pos = 0;
        try t.expectError(error.Invariant, f.bind(&c, &r, .{}));
    }
}
test "200 x 100 bytes with independently bounded decoded width" {
    const token = "\"" ++ @as([100]u8, @splat('a')) ++ "\"";
    var buf: [3200]u8 = undefined;
    var dst: [20000]u8 = undefined;
    for ([_]s.Widths{ .{}, .{ .quoted = .short, .decoded = .short }, .{ .quoted = .short, .decoded = .byte } }, [_]usize{ 3200, 800, 600 }) |widths, expected| {
        var w = s.Work.fixed(&buf, widths);
        var sink: Sink = .{ .tail = &dst };
        for (0..200) |_| {
            var c: Cursor = .{ .input = token };
            try sink.capture(&c, &w);
        }
        try t.expectEqual(20000, sink.copied);
        try t.expectEqual(expected, (try w.seal()).len);
    }
    try t.expectEqual(3200, 200 * @sizeOf([]const u8));
}
