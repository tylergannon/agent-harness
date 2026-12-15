const d = @import("diag.zig");
const Cursor = @This();
input: []const u8,
pos: usize = 0,
diag: ?*d.Diagnostic = null,
path: ?*const d.Frame = null,

pub fn fail(c: Cursor, comptime err: d.WireError, at: usize) d.WireError {
    if (c.diag) |out| d.Frame.report(c.path, out, err, at);
    return err;
}
pub fn push(c: *Cursor, frame: *d.Frame, s: d.Segment) void {
    frame.* = .{ .parent = c.path, .segment = s };
    c.path = frame;
}
pub fn bounded(c: Cursor, start: usize, end: usize) Cursor {
    var copy = c;
    copy.input = c.input[0..end];
    copy.pos = start;
    return copy;
}
pub fn peek(c: Cursor) u8 {
    return if (c.pos < c.input.len) c.input[c.pos] else 0;
}
pub fn ws(c: *Cursor) void {
    while (true) switch (c.peek()) {
        ' ', '\t', '\r', '\n' => c.pos += 1,
        else => return,
    };
}
pub fn take(c: *Cursor, b: u8) bool {
    if (c.peek() != b) return false;
    c.pos += 1;
    return true;
}
pub fn need(c: *Cursor, b: u8) d.WireError!void {
    if (!c.take(b)) return c.fail(error.Syntax, c.pos);
}
pub fn literal(c: *Cursor, comptime word: []const u8) d.WireError!void {
    for (word) |b| try c.need(b);
}
pub fn finish(c: *Cursor) d.WireError!void {
    c.ws();
    if (c.pos != c.input.len) return c.fail(error.TrailingData, c.pos);
}
// Only the initial state permits an immediate close without a preceding value.
pub fn more(c: *Cursor, first: bool, close: u8) d.WireError!bool {
    c.ws();
    if (c.take(close)) return false;
    if (!first) {
        try c.need(',');
        c.ws();
        if (c.peek() == close) return c.fail(error.Syntax, c.pos);
    }
    return true;
}

pub const Trace = struct {
    measures: usize = 0,
    during_fill: usize = 0,
    direct: usize = 0,
    filling: bool = false,
    choosing: usize = 0,
    premature: usize = 0,
    selections: usize = 0,
    key_walks: usize = 0,
    key_comparisons: usize = 0,
    ends: []usize = &.{},
    text_end: usize = 0,
};
// Only test binaries contain the observer. Each test installs its own.
pub const Monitor = if (@import("builtin").is_test) struct {
    pub threadlocal var active: ?*Trace = null;
} else struct {
    pub const active: ?*Trace = null;
};
