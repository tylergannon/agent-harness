const Cursor = @import("cursor.zig");
const E = @import("diag.zig").WireError;
// Extent only. Validation belongs to the selected reader.
pub fn findEnd(c: *Cursor) E!void {
    try c.need('"');
    while (c.pos < c.input.len) {
        if (c.take('"')) return;
        if (c.take('\\') and c.pos == c.input.len) break;
        c.pos += 1;
    }
    return c.fail(error.InvalidText, c.pos);
}

const std = @import("std");

fn hex(c: *Cursor) E!u21 {
    var result: u21 = 0;
    for (0..4) |_| {
        const digit: u21 = switch (c.peek()) {
            '0'...'9' => |b| b - '0',
            'a'...'f' => |b| b - 'a' + 10,
            'A'...'F' => |b| b - 'A' + 10,
            else => return c.fail(error.InvalidText, c.pos),
        };
        result = result * 16 + digit;
        c.pos += 1;
    }
    return result;
}
fn escape(c: *Cursor, buf: *[4]u8) E!usize {
    const start = c.pos;
    c.pos += 1;
    const b = c.peek();
    if (b == 0) return c.fail(error.InvalidText, c.pos);
    c.pos += 1;
    buf[0] = switch (b) {
        '"', '\\', '/' => b,
        'b' => 8,
        'f' => 12,
        'r' => 13,
        't' => 9,
        'n' => 10,
        'u' => {
            var cp = try hex(c);
            if (cp >= 0xd800 and cp <= 0xdbff) {
                if (!c.take('\\') or !c.take('u')) return c.fail(error.InvalidText, start);
                const low = try hex(c);
                if (low < 0xdc00 or low > 0xdfff) return c.fail(error.InvalidText, start);
                cp = 0x10000 + ((cp - 0xd800) << 10) + (low - 0xdc00);
            }
            return std.unicode.utf8Encode(cp, buf) catch return c.fail(error.InvalidText, start);
        },
        else => return c.fail(error.InvalidText, c.pos - 1),
    };
    return 1;
}

const Job = enum { measure, emit, compare };
fn walk(comptime job: Job, c: *Cursor, dest: anytype) E!usize {
    try c.need('"');
    var n: usize = 0;
    var equal = true;
    while (!c.take('"')) {
        const start = c.pos;
        var buf: [4]u8 = undefined;
        const bytes: []const u8 = switch (c.peek()) {
            0...31 => return c.fail(error.InvalidText, start),
            '\\' => buf[0..try escape(c, &buf)],
            else => |b| blk: {
                if (b < 128) {
                    c.pos += 1;
                    while (c.pos < c.input.len) switch (c.peek()) {
                        0...31, '"', '\\', 128...255 => break,
                        else => c.pos += 1,
                    };
                } else {
                    const len = std.unicode.utf8ByteSequenceLength(b) catch return c.fail(error.InvalidText, start);
                    if (c.input.len - start < len) return c.fail(error.InvalidText, start);
                    c.pos += len;
                    _ = std.unicode.utf8Decode(c.input[start..c.pos]) catch return c.fail(error.InvalidText, start);
                }
                break :blk c.input[start..c.pos];
            },
        };
        const end = n + bytes.len;
        switch (job) {
            .measure => {},
            .compare => equal = equal and end <= dest.len and std.mem.eql(u8, bytes, dest[n..end]),
            .emit => {
                if (end > dest.len) @panic("measured text exhausted");
                @memcpy(dest[n..end], bytes);
            },
        }
        n = end;
    }
    return if (job == .compare) @intFromBool(equal and n == dest.len) else n;
}
pub fn measure(c: *Cursor) E!usize {
    return walk(.measure, c, {});
}
pub fn emit(c: *Cursor, dest: []u8) E!usize {
    return walk(.emit, c, dest);
}
pub fn matches(c: *Cursor, name: []const u8) E!bool {
    return try walk(.compare, c, name) != 0;
}

/// Validate a JSON object key in a single walk.
/// Returns a borrowed slice into `c.input` when unescaped, or a slice into `scratch`
/// when escaped. Returns `null` if the decoded key exceeds `scratch.len` after
/// validating the entire string through its closing quote.
pub fn readKey(c: *Cursor, scratch: []u8) E!?[]const u8 {
    if (Cursor.Monitor.active) |trace| trace.key_walks += 1;
    try c.need('"');
    const body_start = c.pos;
    var has_escape = false;
    var overflow = false;
    var n: usize = 0;
    while (!c.take('"')) {
        const start = c.pos;
        var esc_buf: [4]u8 = undefined;
        const bytes: []const u8 = switch (c.peek()) {
            0...31 => return c.fail(error.InvalidText, start),
            '\\' => blk: {
                if (!has_escape) {
                    if (n <= scratch.len) {
                        @memcpy(scratch[0..n], c.input[body_start..start]);
                    } else {
                        overflow = true;
                    }
                    has_escape = true;
                }
                break :blk esc_buf[0..try escape(c, &esc_buf)];
            },
            else => |b| blk: {
                if (b < 128) {
                    c.pos += 1;
                    while (c.pos < c.input.len) switch (c.peek()) {
                        0...31, '"', '\\', 128...255 => break,
                        else => c.pos += 1,
                    };
                } else {
                    const len = std.unicode.utf8ByteSequenceLength(b) catch return c.fail(error.InvalidText, start);
                    if (c.input.len - start < len) return c.fail(error.InvalidText, start);
                    c.pos += len;
                    _ = std.unicode.utf8Decode(c.input[start..c.pos]) catch return c.fail(error.InvalidText, start);
                }
                break :blk c.input[start..c.pos];
            },
        };
        const end = n + bytes.len;
        if (has_escape and !overflow) {
            if (end <= scratch.len) {
                @memcpy(scratch[n..end], bytes);
            } else {
                overflow = true;
            }
        }
        n = end;
    }
    if (overflow or n > scratch.len) return null;
    return if (has_escape) scratch[0..n] else c.input[body_start .. body_start + n];
}
