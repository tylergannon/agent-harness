const std = @import("std");
const Text = []const u8;

// A value owns its delimiters. The caller owns the next separator.
input: Text,
at: usize = 0,

const Cursor = @This();

pub fn peek(c: *Cursor) !u8 {
    while (c.at < c.input.len) : (c.at += 1) switch (c.input[c.at]) {
        ' ', '\t', '\r', '\n' => {},
        else => |b| return b,
    };
    return error.End;
}

pub fn need(c: *Cursor, b: u8) !void {
    if (try c.peek() != b) return error.Syntax;
    c.at += 1;
}

pub fn more(c: *Cursor, end: u8, first: bool) !bool {
    if (try c.peek() == end) {
        c.at += 1;
        return false;
    }
    if (!first) try c.need(',');
    _ = try c.peek();
    return true;
}

pub fn finish(c: *Cursor) !void {
    _ = c.peek() catch return;
    return error.Trailing;
}

pub fn string(c: *Cursor, dest: []u8) !Text {
    if (try c.peek() != '"') return error.ExpectedString;
    var s = std.json.Scanner.initCompleteInput(std.testing.failing_allocator, c.input[c.at..]);
    defer s.deinit();
    var w = std.Io.Writer.fixed(dest);
    while (true) switch (try s.next()) {
        .partial_string => |b| try w.writeAll(b),
        inline .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4 => |b| try w.writeAll(&b),
        .string => |b| {
            try w.writeAll(b);
            c.at += s.cursor;
            return w.buffered();
        },
        else => return error.ExpectedString,
    };
}

pub fn key(c: *Cursor, buf: []u8) !Text {
    const name = try c.string(buf);
    try c.need(':');
    _ = try c.peek();
    return name;
}

// Structural skips defer validation of the spelling to the selected reader.
pub fn skipQuoted(c: *Cursor) !void {
    try c.need('"');
    while (c.at < c.input.len) {
        const b = c.input[c.at];
        c.at += 1;
        if (b == '"') return;
        if (b == '\\' and c.at < c.input.len) c.at += 1;
    }
    return error.End;
}

pub fn scalar(c: *Cursor) !void {
    const start = c.at;
    while (c.at < c.input.len) : (c.at += 1) switch (c.input[c.at]) {
        ' ', '\t', '\r', '\n', '}', ']', ',' => break,
        '{', '[', '"', ':' => return error.Syntax,
        else => {},
    };
    if (c.at == start) return error.Syntax;
}

pub fn skip(c: *Cursor, depth: usize) anyerror!void {
    switch (try c.peek()) {
        '"' => try c.skipQuoted(),
        '{', '[' => |b| {
            if (depth == 0) return error.Depth;
            c.at += 1;
            var first = true;
            while (try c.more(if (b == '{') '}' else ']', first)) : (first = false) {
                if (b == '{') {
                    try c.skipQuoted();
                    try c.need(':');
                }
                try c.skip(depth - 1);
            }
        },
        else => try c.scalar(),
    }
}

pub fn number(c: *Cursor, comptime T: type) !T {
    switch (try c.peek()) {
        '-', '0'...'9' => {},
        else => return error.ExpectedNumber,
    }
    var s = std.json.Scanner.initCompleteInput(std.testing.failing_allocator, c.input[c.at..]);
    defer s.deinit();
    const bytes = (try s.next()).number;
    const value = if (@typeInfo(T) == .float) blk: {
        const x = try std.fmt.parseFloat(T, bytes);
        if (!std.math.isFinite(x)) return error.Overflow;
        break :blk x;
    } else if (std.mem.eql(u8, bytes, "-0")) @as(T, 0) else try std.fmt.parseInt(T, bytes, 10);
    c.at += s.cursor;
    return value;
}
