//! Custom byte cursor with unpadded 16-byte SIMD scanners, string delivery,
//! name decoding, plain-key matching, and prefix-XOR structural scanning.
const std = @import("std");
const u = std.unicode;
const diag = @import("diag.zig");

const WireError = diag.WireError;
const DecodeError = diag.DecodeError;

pub const width = 16;
pub const Bytes = @Vector(width, u8);
pub const Mask = u16;

pub fn load(src: []const u8) Bytes {
    if (src.len >= width) return src[0..width].*;
    var last: [width]u8 = @splat(' ');
    @memcpy(last[0..src.len], src);
    return last;
}

pub fn mask(bits: @Vector(width, bool)) Mask {
    const lane_zero: @Vector(width, bool) = @bitCast(@as(Mask, 1));
    return if (lane_zero[0]) @bitCast(bits) else @bitReverse(@as(Mask, @bitCast(bits)));
}

pub fn eq(bytes: Bytes, ch: u8) Mask {
    return mask(bytes == @as(Bytes, @splat(ch)));
}

pub const Escapes = struct {
    carry: u1 = 0,

    pub fn escaped(self: *Escapes, slashes: Mask) Mask {
        const incoming: Mask = self.carry;
        const candidates = slashes & ~incoming;
        const odd: Mask = 0xaaaa;
        const alternating = (((candidates << 1) | odd) -% candidates) ^ odd;
        self.carry = @intCast((alternating & slashes) >> 15);
        return alternating ^ (slashes | incoming);
    }

    pub fn quotes(self: *Escapes, bytes: Bytes) Mask {
        return eq(bytes, '"') & ~self.escaped(eq(bytes, '\\'));
    }
};

/// Shared prefix-XOR quote/escape tracker for `countNestedArray` and `skipValue`.
pub const QuoteState = struct {
    escapes: Escapes = .{},
    inside: bool = false,

    pub fn next(self: *QuoteState, bytes: Bytes) struct { in_string: Mask, slashes: Mask } {
        const slashes = eq(bytes, '\\');
        var in_str = eq(bytes, '"') & ~self.escapes.escaped(slashes);
        inline for (.{ 1, 2, 4, 8 }) |shift| in_str ^= in_str << shift;
        if (self.inside) in_str = ~in_str;
        self.inside = (in_str >> 15) != 0;
        return .{ .in_string = in_str, .slashes = slashes };
    }
};

pub const NameResult = union(enum) { ok: []const u8, too_long };
pub const RawNumber = struct { raw: []const u8, start: usize };

pub inline fn eqlLiteral(comptime target: []const u8, got: []const u8) bool {
    if (got.len != target.len) return false;
    if (target.len == 0) return true;
    if (target.len <= 8) {
        const W = @Int(.unsigned, target.len * 8);
        return @as(W, @bitCast(got[0..target.len].*)) == comptime @as(W, @bitCast(target[0..target.len].*));
    }
    return std.mem.eql(u8, got, target);
}

fn isWs(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n';
}

fn isTokenDelimiter(ch: u8) bool {
    return isWs(ch) or ch == ',' or ch == ']' or ch == '}' or ch == ':';
}

fn isBareStop(ch: u8) bool {
    return isTokenDelimiter(ch) or ch == '{' or ch == '[' or ch == '"' or ch == '\\';
}

fn hex4(src: []const u8, at: usize) error{InvalidText}!u16 {
    if (src.len - at < 4) return error.InvalidText;
    var val: u16 = 0;
    for (src[at..][0..4]) |c| {
        const digit: u16 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => return error.InvalidText,
        };
        val = (val << 4) | digit;
    }
    return val;
}

fn decodeEscape(src: []const u8, pos: *usize) error{InvalidText}!u21 {
    const i = pos.*;
    if (src.len - i < 2) return error.InvalidText;
    pos.* = i + 2;
    return switch (src[i + 1]) {
        '"', '\\', '/' => src[i + 1],
        'b' => 0x08,
        'f' => 0x0c,
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        'u' => blk: {
            const hi = try hex4(src, i + 2);
            pos.* = i + 6;
            if (u.utf16IsLowSurrogate(hi)) return error.InvalidText;
            if (!u.utf16IsHighSurrogate(hi)) break :blk hi;
            if (src.len - pos.* < 6 or src[pos.*] != '\\' or src[pos.* + 1] != 'u') return error.InvalidText;
            const lo = try hex4(src, pos.* + 2);
            if (!u.utf16IsLowSurrogate(lo)) return error.InvalidText;
            pos.* += 6;
            break :blk u.utf16DecodeSurrogatePair(&.{ hi, lo }) catch return error.InvalidText;
        },
        else => return error.InvalidText,
    };
}

pub const Cursor = struct {
    input: []const u8,
    pos: usize = 0,
    diag: ?*diag.Diagnostic = null,
    frame: ?*const diag.Frame = null,

    pub fn fail(self: *const Cursor, err: WireError, offset: usize) WireError {
        return diag.record(self.diag, err, offset, self.frame, null);
    }

    pub fn failAt(self: *const Cursor, err: WireError, offset: usize, extra: diag.Segment) WireError {
        return diag.record(self.diag, err, offset, self.frame, extra);
    }

    pub fn skipWs(self: *Cursor) void {
        while (self.pos < self.input.len and isWs(self.input[self.pos])) : (self.pos += 1) {}
    }

    pub fn peek(self: *Cursor) WireError!u8 {
        self.skipWs();
        if (self.pos >= self.input.len) return self.fail(error.Syntax, self.pos);
        return self.input[self.pos];
    }

    pub fn consumeByte(self: *Cursor, expected: u8) WireError!void {
        if (try self.peek() != expected) return self.fail(error.Syntax, self.pos);
        self.pos += 1;
    }

    pub fn takeByte(self: *Cursor, expected: u8) bool {
        self.skipWs();
        if (self.pos < self.input.len and self.input[self.pos] == expected) {
            self.pos += 1;
            return true;
        }
        return false;
    }

    pub fn finish(self: *Cursor) WireError!void {
        self.skipWs();
        if (self.pos != self.input.len) return self.fail(error.TrailingData, self.pos);
    }

    pub fn takeNull(self: *Cursor) bool {
        self.skipWs();
        const rem = self.input[self.pos..];
        if (rem.len >= 4 and std.mem.eql(u8, rem[0..4], "null") and (rem.len == 4 or isTokenDelimiter(rem[4]))) {
            self.pos += 4;
            return true;
        }
        return false;
    }

    pub fn readBool(self: *Cursor) WireError!bool {
        const ch = try self.peek();
        const start = self.pos;
        const rem = self.input[start..];
        if (ch == 't' and rem.len >= 4 and std.mem.eql(u8, rem[0..4], "true") and (rem.len == 4 or isTokenDelimiter(rem[4]))) {
            self.pos += 4;
            return true;
        }
        if (ch == 'f' and rem.len >= 5 and std.mem.eql(u8, rem[0..5], "false") and (rem.len == 5 or isTokenDelimiter(rem[5]))) {
            self.pos += 5;
            return false;
        }
        return self.fail(error.Syntax, start);
    }

    pub fn skipScalarToken(self: *Cursor) WireError!void {
        const ch = try self.peek();
        const start = self.pos;
        if (isBareStop(ch)) return self.fail(error.Syntax, start);
        while (self.pos < self.input.len and !isBareStop(self.input[self.pos])) : (self.pos += 1) {}
    }

    pub fn readRawNumber(self: *Cursor) WireError!RawNumber {
        const ch = try self.peek();
        const start = self.pos;
        if (isBareStop(ch)) return self.fail(error.Syntax, start);
        while (self.pos < self.input.len and !isBareStop(self.input[self.pos])) : (self.pos += 1) {}
        const raw = self.input[start..self.pos];
        if (std.mem.eql(u8, raw, "true") or std.mem.eql(u8, raw, "false") or std.mem.eql(u8, raw, "null")) {
            return self.fail(error.Syntax, start);
        }
        if (ch != '-' and ch != '+' and ch != '.' and (ch < '0' or ch > '9')) return self.fail(error.InvalidNumber, start);
        return .{ .raw = raw, .start = start };
    }

    /// Pass-1 enum string boundary scan (16-byte SIMD escape-parity scan).
    pub fn stringBoundary(self: *Cursor) WireError!void {
        try self.consumeByte('"');
        var escapes: Escapes = .{};
        var i = self.pos;
        while (i < self.input.len) {
            const quotes = escapes.quotes(load(self.input[i..]));
            if (quotes != 0) {
                self.pos = i + @ctz(quotes) + 1;
                return;
            }
            i += @min(self.input.len - i, width);
        }
        return self.fail(error.Syntax, self.input.len);
    }

    pub fn measureString(self: *Cursor) DecodeError!usize {
        return (try self.scanString(.measure, &.{})).len;
    }

    pub fn deliverString(self: *Cursor, dst: []u8) DecodeError![]u8 {
        const r = try self.scanString(.deliver, dst);
        return dst[0..r.len];
    }

    /// Decodes a JSON string into `name_buf`. On overflow, stops writing and continues
    /// validating UTF-8/escapes to the closing `"` before returning `.too_long`.
    pub fn decodeName(self: *Cursor, name_buf: []u8) DecodeError!NameResult {
        const r = try self.scanString(.name, name_buf);
        return if (r.overflow) .too_long else .{ .ok = name_buf[0..r.len] };
    }

    /// Fast zero-copy plain-ASCII key/enum reader with fallback to `decodeName`.
    pub fn readKey(self: *Cursor, name_buf: []u8) DecodeError!NameResult {
        if (try self.peek() != '"') return self.fail(error.Syntax, self.pos);
        const open = self.pos;
        var i = open + 1;
        const limit = @min(self.input.len, i +| name_buf.len +| 1);
        while (i < limit) : (i += 1) {
            const ch = self.input[i];
            if (ch == '"') {
                self.pos = i + 1;
                return .{ .ok = self.input[open + 1 .. i] };
            }
            if (ch == '\\' or ch < 0x20 or ch >= 0x80) break;
        }
        self.pos = open;
        return self.decodeName(name_buf);
    }

    fn scanString(
        self: *Cursor,
        comptime mode: enum { measure, deliver, name },
        dst: []u8,
    ) DecodeError!struct { len: usize, overflow: bool } {
        try self.consumeByte('"');
        const src = self.input;
        var i = self.pos;
        var d: usize = 0;
        var overflow = false;
        while (i < src.len) {
            if (src.len - i >= width) {
                const bytes: Bytes = src[i..][0..width].*;
                const special = eq(bytes, '"') | eq(bytes, '\\') |
                    mask(bytes < @as(Bytes, @splat(0x20))) |
                    mask(bytes >= @as(Bytes, @splat(0x80)));
                const n: usize = @ctz(special);
                switch (mode) {
                    .measure => d += n,
                    .deliver => {
                        if (dst.len - d < n) return error.Inconsistent;
                        if (n == width) dst[d..][0..width].* = bytes else @memcpy(dst[d..][0..n], src[i..][0..n]);
                        d += n;
                    },
                    .name => if (!overflow) {
                        if (n <= dst.len - d) {
                            if (n == width) dst[d..][0..width].* = bytes else @memcpy(dst[d..][0..n], src[i..][0..n]);
                            d += n;
                        } else overflow = true;
                    },
                }
                i += n;
                if (n == width) continue;
            }
            switch (src[i]) {
                '"' => {
                    self.pos = i + 1;
                    return .{ .len = d, .overflow = overflow };
                },
                0...0x1f => return self.fail(error.InvalidText, i),
                '\\' => {
                    const esc_start = i;
                    const cp = decodeEscape(src, &i) catch return self.fail(error.InvalidText, esc_start);
                    const n = u.utf8CodepointSequenceLength(cp) catch return self.fail(error.InvalidText, esc_start);
                    switch (mode) {
                        .measure => d += n,
                        .deliver => {
                            if (dst.len - d < n) return error.Inconsistent;
                            _ = u.utf8Encode(cp, dst[d..][0..n]) catch unreachable;
                            d += n;
                        },
                        .name => if (!overflow) {
                            if (n <= dst.len - d) {
                                _ = u.utf8Encode(cp, dst[d..][0..n]) catch unreachable;
                                d += n;
                            } else overflow = true;
                        },
                    }
                },
                else => {
                    const n = u.utf8ByteSequenceLength(src[i]) catch return self.fail(error.InvalidText, i);
                    if (src.len - i < n) return self.fail(error.InvalidText, i);
                    if (n > 1) _ = u.utf8Decode(src[i..][0..n]) catch return self.fail(error.InvalidText, i);
                    switch (mode) {
                        .measure => d += n,
                        .deliver => {
                            if (dst.len - d < n) return error.Inconsistent;
                            @memcpy(dst[d..][0..n], src[i..][0..n]);
                            d += n;
                        },
                        .name => if (!overflow) {
                            if (n <= dst.len - d) {
                                @memcpy(dst[d..][0..n], src[i..][0..n]);
                                d += n;
                            } else overflow = true;
                        },
                    }
                    i += n;
                },
            }
        }
        return self.fail(error.Syntax, src.len);
    }

    /// Pass-1 SIMD counter for UNBOUNDED flat scalar slices (`max_items == null` only).
    pub fn countNumericArray(self: *Cursor) WireError!usize {
        try self.consumeByte('[');
        self.skipWs();
        if (self.pos >= self.input.len) return self.fail(error.Syntax, self.pos);
        if (self.input[self.pos] == ']') {
            self.pos += 1;
            return 0;
        }
        if (self.input[self.pos] == ',') return self.failAt(error.Syntax, self.pos, .{ .index = 0 });

        var n: usize = 1;
        var i = self.pos;
        while (i < self.input.len) {
            const block = load(self.input[i..]);
            const close = eq(block, ']');
            const before: Mask = (close & (0 -% close)) -% 1;
            const bad = (eq(block, '[') | eq(block, '{') | eq(block, '}') | eq(block, '"') | eq(block, '\\')) & before;
            if (bad != 0) {
                const first_bad = bad & (0 -% bad);
                const bad_idx = (n - 1) + @popCount(eq(block, ',') & (first_bad -% 1));
                return self.failAt(error.Syntax, i + @ctz(first_bad), .{ .index = bad_idx });
            }
            n += @popCount(eq(block, ',') & before);
            if (close != 0) {
                self.pos = i + @ctz(close) + 1;
                return n;
            }
            i += @min(self.input.len - i, width);
        }
        return self.fail(error.Syntax, self.input.len);
    }

    /// Pass-1 SIMD top-level counter for UNBOUNDED fixed-struct slices (`max_items == null` only).
    pub fn countNestedArray(self: *Cursor, remaining_depth: usize) DecodeError!usize {
        if (remaining_depth == 0) return error.DepthLimit;
        try self.consumeByte('[');
        self.skipWs();
        if (self.pos >= self.input.len) return self.fail(error.Syntax, self.pos);
        if (self.input[self.pos] == ']') {
            self.pos += 1;
            return 0;
        }
        if (self.input[self.pos] == ',') return self.failAt(error.Syntax, self.pos, .{ .index = 0 });

        var qs: QuoteState = .{};
        var close_stack: [diag.max_depth]u8 = undefined;
        close_stack[0] = ']';
        var local_depth: usize = 1;
        var n: usize = 1;
        var i = self.pos;
        while (i < self.input.len) {
            const block = load(self.input[i..]);
            const qb = qs.next(block);
            const brackets = eq(block, '[') | eq(block, ']') | eq(block, '{') | eq(block, '}');
            var events = (brackets | eq(block, ',') | qb.slashes) & ~qb.in_string;
            while (events != 0) : (events &= events - 1) {
                const pos = i + @ctz(events);
                switch (self.input[pos]) {
                    ',' => if (local_depth == 1) {
                        n += 1;
                    },
                    '[', '{' => |c| {
                        if (local_depth >= remaining_depth) return error.DepthLimit;
                        close_stack[local_depth] = if (c == '[') ']' else '}';
                        local_depth += 1;
                    },
                    ']', '}' => |c| {
                        local_depth -= 1;
                        if (close_stack[local_depth] != c) return self.fail(error.Syntax, pos);
                        if (local_depth == 0) {
                            self.pos = pos + 1;
                            return n;
                        }
                    },
                    '\\' => return self.fail(error.Syntax, pos),
                    else => unreachable,
                }
            }
            i += @min(self.input.len - i, width);
        }
        return self.fail(error.Syntax, self.input.len);
    }

    /// Bounded structural value skipper used by `probeUnion` with `QuoteState`, depth, and `spendProbe`.
    pub fn skipValue(self: *Cursor, ctx: anytype, remaining_depth: usize) DecodeError!void {
        const ch = try self.peek();
        const start = self.pos;
        switch (ch) {
            '"' => {
                try self.stringBoundary();
                try ctx.spendProbe(self.pos - start);
            },
            '{', '[' => {
                if (remaining_depth == 0) return error.DepthLimit;
                var qs: QuoteState = .{};
                var close_stack: [diag.max_depth]u8 = undefined;
                close_stack[0] = if (ch == '{') '}' else ']';
                var local_depth: usize = 1;
                var i = start + 1;
                try ctx.spendProbe(1);
                while (i < self.input.len) {
                    const step = @min(self.input.len - i, width);
                    const block = load(self.input[i..]);
                    const qb = qs.next(block);
                    var events = (eq(block, '[') | eq(block, ']') | eq(block, '{') | eq(block, '}') | qb.slashes) & ~qb.in_string;
                    while (events != 0) : (events &= events - 1) {
                        const pos = i + @ctz(events);
                        switch (self.input[pos]) {
                            '[', '{' => |c| {
                                if (local_depth >= remaining_depth) return error.DepthLimit;
                                close_stack[local_depth] = if (c == '[') ']' else '}';
                                local_depth += 1;
                            },
                            ']', '}' => |c| {
                                local_depth -= 1;
                                if (close_stack[local_depth] != c) return self.fail(error.Syntax, pos);
                                if (local_depth == 0) {
                                    try ctx.spendProbe(pos + 1 - i);
                                    self.pos = pos + 1;
                                    return;
                                }
                            },
                            '\\' => return self.fail(error.Syntax, pos),
                            else => unreachable,
                        }
                    }
                    try ctx.spendProbe(step);
                    i += step;
                }
                return self.fail(error.Syntax, self.input.len);
            },
            else => {
                try self.skipScalarToken();
                try ctx.spendProbe(self.pos - start);
            },
        }
    }
};
