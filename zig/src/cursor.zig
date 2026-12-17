//! Custom byte cursor with unpadded 32-byte AVX2 / 16-byte portable SIMD scanners,
//! zero-overhead optional diagnostic tracking (`Cursor(track_diag)`), fast inline
//! token primitives, SIMD string measurement/delivery, and prefix-XOR structural scanning.
//!
//! Attributions:
//! - Inline 1-byte `peek` / `consumeByte` / `skipWs` (`ch > ' '`), combined `firstItem` /
//!   `nextItem` container loops, `tryToken` comptime word compares, and piggybacked `acc |= bytes`
//!   non-ASCII detection adapted from `lalinsky/json.zig` (`443bd1c3`, `src/decode.zig:L324-L493`,
//!   `L762-L786`).
//! - Fixed-width bounds-checked SIMD string stores adapted from `simdjson` (`stringparsing.h`),
//!   guarded by `dst.len - d >= width` so no caller padding is required.
//! - Exact lane-masked `hasNonAscii` + chunked ASCII-skipping UTF-8 validation + cold
//!   exact-offset finder preserves strict RFC 8259 and exact 0-based `diag.offset` with zero
//!   UTF-8 work on pure-ASCII strings or pure-ASCII runs between escapes.
const std = @import("std");
const builtin = @import("builtin");
const u = std.unicode;
const diag = @import("diag.zig");

const WireError = diag.WireError;
const DecodeError = diag.DecodeError;

pub const has_avx2 = builtin.cpu.arch == .x86_64 and
    std.Target.x86.featureSetHas(builtin.cpu.features, .avx2);
pub const width: usize = if (has_avx2) 32 else 16;
pub const Bytes = @Vector(width, u8);
pub const Mask = if (width == 32) u32 else u16;
const mask_top_shift: std.math.Log2Int(Mask) = width - 1;

const Bytes16 = @Vector(16, u8);

pub inline fn load(src: []const u8) Bytes {
    if (src.len >= width) {
        @branchHint(.likely);
        return src[0..width].*;
    }
    var last: [width]u8 = @splat(' ');
    @memcpy(last[0..src.len], src);
    return last;
}

pub inline fn mask(bits: @Vector(width, bool)) Mask {
    const lane_zero: @Vector(width, bool) = @bitCast(@as(Mask, 1));
    return if (lane_zero[0]) @bitCast(bits) else @bitReverse(@as(Mask, @bitCast(bits)));
}

inline fn mask16(bits: @Vector(16, bool)) u16 {
    const lane_zero: @Vector(16, bool) = @bitCast(@as(u16, 1));
    return if (lane_zero[0]) @bitCast(bits) else @bitReverse(@as(u16, @bitCast(bits)));
}

pub inline fn eq(bytes: Bytes, ch: u8) Mask {
    return mask(bytes == @as(Bytes, @splat(ch)));
}

inline fn highBitMask(bytes: Bytes) Mask {
    // Lowers directly to a single `vpmovmskb` on x86-64 AVX2/SSE2.
    return mask(@as(@Vector(width, i8), @bitCast(bytes)) < @as(@Vector(width, i8), @splat(0)));
}

inline fn stringSpecialMask(bytes: Bytes) Mask {
    // Single `vpmovmskb` by vector-ORing predicates before extracting the bitmask.
    const is_quote = bytes == @as(Bytes, @splat('"'));
    const is_slash = bytes == @as(Bytes, @splat('\\'));
    const is_ctrl = bytes < @as(Bytes, @splat(0x20));
    return mask(is_quote | is_slash | is_ctrl);
}

pub const Escapes = struct {
    carry: u1 = 0,

    pub inline fn escaped(self: *Escapes, slashes: Mask) Mask {
        const incoming: Mask = self.carry;
        const candidates = slashes & ~incoming;
        const odd: Mask = if (width == 32) 0xaaaa_aaaa else 0xaaaa;
        const alternating = (((candidates << 1) | odd) -% candidates) ^ odd;
        self.carry = @intCast((alternating & slashes) >> mask_top_shift);
        return alternating ^ (slashes | incoming);
    }

    pub inline fn quotes(self: *Escapes, bytes: Bytes) Mask {
        return eq(bytes, '"') & ~self.escaped(eq(bytes, '\\'));
    }
};

/// Shared prefix-XOR quote/escape tracker for `countNestedArray` and `skipValue`.
pub const QuoteState = struct {
    escapes: Escapes = .{},
    inside: bool = false,

    pub inline fn next(self: *QuoteState, bytes: Bytes) struct { in_string: Mask, slashes: Mask } {
        const slashes = eq(bytes, '\\');
        var in_str = eq(bytes, '"') & ~self.escapes.escaped(slashes);
        const shifts = if (width == 32) .{ 1, 2, 4, 8, 16 } else .{ 1, 2, 4, 8 };
        inline for (shifts) |shift| in_str ^= in_str << shift;
        if (self.inside) in_str = ~in_str;
        self.inside = (in_str >> mask_top_shift) != 0;
        return .{ .in_string = in_str, .slashes = slashes };
    }
};

pub const NameResult = union(enum) { ok: []const u8, too_long };
pub const RawNumber = struct { raw: []const u8, start: usize };

/// Recorded span of a validated JSON string for the 1-pass text-only fast path.
pub const TextSpan = struct {
    start: usize = 0,
    end: usize = 0,
    decoded_len: usize = 0,
    has_escapes: bool = false,
    present: bool = false,
};

/// Compares `got` (exact comptime length `target.len`) against `target` using
/// overlapping word loads so tokens up to 32 bytes lower to 1-2 compare instructions.
pub inline fn eqlComptimeBytes(comptime target: []const u8, got: *const [target.len]u8) bool {
    const n = target.len;
    if (n == 0) return true;
    if (n == 1) return got[0] == target[0];
    if (n == 2) return @as(u16, @bitCast(got.*)) == comptime @as(u16, @bitCast(target[0..2].*));
    if (n == 3) {
        return (@as(u16, @bitCast(got[0..2].*)) == comptime @as(u16, @bitCast(target[0..2].*))) and
            got[2] == target[2];
    }
    if (n == 4) return @as(u32, @bitCast(got.*)) == comptime @as(u32, @bitCast(target[0..4].*));
    if (n <= 7) {
        const a = @as(u32, @bitCast(got[0..4].*)) ^ comptime @as(u32, @bitCast(target[0..4].*));
        const b = @as(u32, @bitCast(got[n - 4 .. n].*)) ^ comptime @as(u32, @bitCast(target[n - 4 .. n].*));
        return (a | b) == 0;
    }
    if (n == 8) return @as(u64, @bitCast(got.*)) == comptime @as(u64, @bitCast(target[0..8].*));
    if (n <= 16) {
        const a = @as(u64, @bitCast(got[0..8].*)) ^ comptime @as(u64, @bitCast(target[0..8].*));
        const b = @as(u64, @bitCast(got[n - 8 .. n].*)) ^ comptime @as(u64, @bitCast(target[n - 8 .. n].*));
        return (a | b) == 0;
    }
    if (n <= 32) {
        const a = @as(u128, @bitCast(got[0..16].*)) ^ comptime @as(u128, @bitCast(target[0..16].*));
        const b = @as(u128, @bitCast(got[n - 16 .. n].*)) ^ comptime @as(u128, @bitCast(target[n - 16 .. n].*));
        return (a | b) == 0;
    }
    return std.mem.eql(u8, got, target);
}

pub inline fn eqlLiteral(comptime target: []const u8, got: []const u8) bool {
    if (got.len != target.len) return false;
    return eqlComptimeBytes(target, got[0..target.len]);
}

const ws_mask_u64: u64 = (@as(u64, 1) << ' ') | (@as(u64, 1) << '\t') | (@as(u64, 1) << '\n') | (@as(u64, 1) << '\r');

inline fn isWsLeSpace(ch: u8) bool {
    return ((ws_mask_u64 >> @as(u6, @intCast(ch))) & 1) != 0;
}

inline fn isWs(ch: u8) bool {
    return ch <= ' ' and isWsLeSpace(ch);
}

const token_delim_table: [256]bool = blk: {
    var t: [256]bool = @splat(false);
    for ([_]u8{ ' ', '\t', '\r', '\n', ',', ']', '}', ':' }) |ch| t[ch] = true;
    break :blk t;
};

const bare_stop_table: [256]bool = blk: {
    var t: [256]bool = @splat(false);
    for ([_]u8{ ' ', '\t', '\r', '\n', ',', ']', '}', ':', '{', '[', '"', '\\' }) |ch| t[ch] = true;
    break :blk t;
};

const hex_table: [256]u8 = blk: {
    var t: [256]u8 = @splat(0xff);
    for ('0'..'9' + 1) |c| t[c] = @intCast(c - '0');
    for ('a'..'f' + 1) |c| t[c] = @intCast(c - 'a' + 10);
    for ('A'..'F' + 1) |c| t[c] = @intCast(c - 'A' + 10);
    break :blk t;
};

inline fn hex4(src: []const u8, at: usize) error{InvalidText}!u16 {
    if (src.len - at < 4) return error.InvalidText;
    const d0 = hex_table[src[at]];
    const d1 = hex_table[src[at + 1]];
    const d2 = hex_table[src[at + 2]];
    const d3 = hex_table[src[at + 3]];
    if ((d0 | d1 | d2 | d3) & 0xf0 != 0) return error.InvalidText;
    return (@as(u16, d0) << 12) | (@as(u16, d1) << 8) | (@as(u16, d2) << 4) | @as(u16, d3);
}

/// Fast SIMD-assisted UTF-8 validator for non-ASCII runs: resumes full-width SIMD
/// ASCII skipping even after encountering non-ASCII characters.
fn validateUtf8Fast(raw: []const u8) bool {
    var i: usize = 0;
    while (i < raw.len) {
        while (i + width <= raw.len) {
            const chunk: Bytes = raw[i..][0..width].*;
            if (highBitMask(chunk) != 0) break;
            i += width;
        }
        while (i < raw.len and raw[i] < 0x80) : (i += 1) {}
        if (i >= raw.len) return true;

        while (i < raw.len) {
            const b0 = raw[i];
            if (b0 < 0x80) break;
            if (b0 < 0xc2) return false;
            if (b0 < 0xe0) {
                if (raw.len - i < 2) return false;
                if ((raw[i + 1] & 0xc0) != 0x80) return false;
                i += 2;
            } else if (b0 < 0xf0) {
                if (raw.len - i < 3) return false;
                const b1 = raw[i + 1];
                const b2 = raw[i + 2];
                if ((b1 & 0xc0) != 0x80 or (b2 & 0xc0) != 0x80) return false;
                if (b0 == 0xe0 and b1 < 0xa0) return false; // overlong
                if (b0 == 0xed and b1 >= 0xa0) return false; // UTF-16 surrogate
                i += 3;
            } else if (b0 <= 0xf4) {
                if (raw.len - i < 4) return false;
                const b1 = raw[i + 1];
                const b2 = raw[i + 2];
                const b3 = raw[i + 3];
                if ((b1 & 0xc0) != 0x80 or (b2 & 0xc0) != 0x80 or (b3 & 0xc0) != 0x80) return false;
                if (b0 == 0xf0 and b1 < 0x90) return false; // overlong
                if (b0 == 0xf4 and b1 > 0x8f) return false; // > U+10FFFF
                i += 4;
            } else {
                return false;
            }
        }
    }
    return true;
}

/// Cold exact-offset finder for malformed UTF-8 sequences so `diag.offset` is exact.
fn findInvalidUtf8Offset(raw: []const u8) usize {
    @branchHint(.cold);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] < 0x80) {
            i += 1;
            continue;
        }
        const n = u.utf8ByteSequenceLength(raw[i]) catch return i;
        if (raw.len - i < n) return i;
        _ = u.utf8Decode(raw[i..][0..n]) catch return i;
        i += n;
    }
    unreachable;
}

/// Measures the decoded UTF-8 byte length of a `\uXXXX` (or surrogate pair) escape
/// directly without calling `utf8Encode`. Advances `pos` past the escape.
inline fn measureUnicodeEscape(src: []const u8, pos: *usize) error{InvalidText}!usize {
    const i = pos.*;
    const hi = try hex4(src, i + 2);
    pos.* = i + 6;
    if (hi < 0x80) return 1;
    if (hi < 0x800) return 2;
    if (hi < 0xD800 or hi >= 0xE000) return 3;
    if (hi > 0xDBFF) return error.InvalidText; // lone low surrogate
    if (src.len - pos.* < 6 or src[pos.*] != '\\' or src[pos.* + 1] != 'u') return error.InvalidText;
    const lo = try hex4(src, pos.* + 2);
    if (lo < 0xDC00 or lo > 0xDFFF) return error.InvalidText;
    pos.* += 6;
    return 4;
}

inline fn decodeUnicodeEscape(src: []const u8, pos: *usize) error{InvalidText}!u21 {
    const i = pos.*;
    const hi = try hex4(src, i + 2);
    pos.* = i + 6;
    if (hi < 0xD800 or hi >= 0xE000) return hi;
    if (hi > 0xDBFF) return error.InvalidText;
    if (src.len - pos.* < 6 or src[pos.*] != '\\' or src[pos.* + 1] != 'u') return error.InvalidText;
    const lo = try hex4(src, pos.* + 2);
    if (lo < 0xDC00 or lo > 0xDFFF) return error.InvalidText;
    pos.* += 6;
    return 0x10000 + ((@as(u21, hi - 0xD800) << 10) | @as(u21, lo - 0xDC00));
}

inline fn encodeUtf8Inline(cp: u21, dst: []u8) DecodeError!usize {
    if (cp < 0x80) {
        if (dst.len < 1) return error.Inconsistent;
        dst[0] = @intCast(cp);
        return 1;
    }
    if (cp < 0x800) {
        if (dst.len < 2) return error.Inconsistent;
        dst[0] = @intCast(0xc0 | (cp >> 6));
        dst[1] = @intCast(0x80 | (cp & 0x3f));
        return 2;
    }
    if (cp < 0x10000) {
        if (dst.len < 3) return error.Inconsistent;
        dst[0] = @intCast(0xe0 | (cp >> 12));
        dst[1] = @intCast(0x80 | ((cp >> 6) & 0x3f));
        dst[2] = @intCast(0x80 | (cp & 0x3f));
        return 3;
    }
    if (dst.len < 4) return error.Inconsistent;
    dst[0] = @intCast(0xf0 | (cp >> 18));
    dst[1] = @intCast(0x80 | ((cp >> 12) & 0x3f));
    dst[2] = @intCast(0x80 | ((cp >> 6) & 0x3f));
    dst[3] = @intCast(0x80 | (cp & 0x3f));
    return 4;
}

/// Unescapes an already-validated JSON string body (`raw` excludes opening/closing quotes)
/// into `dst` (which must have exact `decoded_len` capacity). Used by the 1-pass text-only path.
pub fn unescapeValidated(raw: []const u8, dst: []u8) void {
    var i: usize = 0;
    var d: usize = 0;
    while (i < raw.len) {
        while (i + width <= raw.len) {
            const bytes: Bytes = raw[i..][0..width].*;
            const slashes = eq(bytes, '\\');
            if (slashes == 0) {
                dst[d..][0..width].* = bytes;
                i += width;
                d += width;
                continue;
            }
            const n: usize = @ctz(slashes);
            if (n > 0) {
                if (dst.len - d >= width) {
                    dst[d..][0..width].* = bytes;
                } else {
                    @memcpy(dst[d..][0..n], raw[i..][0..n]);
                }
                i += n;
                d += n;
            }
            break;
        } else {
            var j = i;
            while (j < raw.len and raw[j] != '\\') : (j += 1) {}
            const n = j - i;
            if (n > 0) {
                @memcpy(dst[d..][0..n], raw[i..][0..n]);
                i = j;
                d += n;
            }
        }
        if (i >= raw.len) break;
        switch (raw[i + 1]) {
            '"', '\\', '/' => {
                dst[d] = raw[i + 1];
                d += 1;
                i += 2;
            },
            'b' => {
                dst[d] = 0x08;
                d += 1;
                i += 2;
            },
            'f' => {
                dst[d] = 0x0c;
                d += 1;
                i += 2;
            },
            'n' => {
                dst[d] = '\n';
                d += 1;
                i += 2;
            },
            'r' => {
                dst[d] = '\r';
                d += 1;
                i += 2;
            },
            't' => {
                dst[d] = '\t';
                d += 1;
                i += 2;
            },
            'u' => {
                const cp = decodeUnicodeEscape(raw, &i) catch unreachable;
                d += encodeUtf8Inline(cp, dst[d..]) catch unreachable;
            },
            else => unreachable,
        }
    }
    std.debug.assert(d == dst.len);
}

/// Comptime-specialized byte cursor. When `track_diag == false` (caller passed `null`),
/// diagnostic pointers and stack frames vanish completely and `fail` returns `err` directly.
pub fn Cursor(comptime track_diag: bool) type {
    return struct {
        const Self = @This();
        pub const tracks_diag: bool = track_diag;

        input: []const u8,
        pos: usize = 0,
        diag: if (track_diag) *diag.Diagnostic else void = if (track_diag) undefined else {},
        frame: if (track_diag) ?*const diag.Frame else void = if (track_diag) null else {},

        pub inline fn fail(self: *const Self, err: WireError, offset: usize) WireError {
            if (comptime !track_diag) return err;
            return diag.record(self.diag, err, offset, self.frame, null);
        }

        pub inline fn failAt(self: *const Self, err: WireError, offset: usize, extra: diag.Segment) WireError {
            if (comptime !track_diag) return err;
            return diag.record(self.diag, err, offset, self.frame, extra);
        }

        /// Inline fast path: single predicted compare on compact JSON (`ch > ' '`),
        /// plus inline 1-byte whitespace skip (via 1-cycle bitmask test) so spaced/pretty JSON
        /// avoids cold `noinline` calls on every token boundary
        /// (building on lalinsky/json.zig 443bd1c3 src/decode.zig:L324-L337).
        pub inline fn skipWs(self: *Self) void {
            const src = self.input;
            if (self.pos < src.len) {
                @branchHint(.likely);
                const ch = src[self.pos];
                if (ch > ' ') {
                    @branchHint(.likely);
                    return;
                }
                if (isWsLeSpace(ch)) {
                    var i = self.pos + 1;
                    while (i < src.len and src[i] == ' ') : (i += 1) {}
                    self.pos = i;
                    if (i < src.len and src[i] > ' ') {
                        @branchHint(.likely);
                        return;
                    }
                    self.skipWsLoop();
                }
            }
        }

        noinline fn skipWsLoop(self: *Self) void {
            const src = self.input;
            var i = self.pos;
            while (i < src.len) : (i += 1) {
                const ch = src[i];
                if (ch == ' ') continue;
                if (ch > ' ' or !isWsLeSpace(ch)) break;
            }
            self.pos = i;
        }

        pub inline fn peek(self: *Self) WireError!u8 {
            self.skipWs();
            if (self.pos < self.input.len) {
                @branchHint(.likely);
                return self.input[self.pos];
            }
            return self.fail(error.Syntax, self.pos);
        }

        pub inline fn consumeByte(self: *Self, comptime expected: u8) WireError!void {
            const src = self.input;
            if (self.pos < src.len and src[self.pos] == expected) {
                @branchHint(.likely);
                self.pos += 1;
                return;
            }
            self.skipWs();
            if (self.pos < src.len and src[self.pos] == expected) {
                @branchHint(.likely);
                self.pos += 1;
                return;
            }
            return self.fail(error.Syntax, self.pos);
        }

        pub inline fn takeByte(self: *Self, comptime expected: u8) bool {
            self.skipWs();
            if (self.pos < self.input.len and self.input[self.pos] == expected) {
                self.pos += 1;
                return true;
            }
            return false;
        }

        /// Right after `{` or `[`: returns `true` with `self.pos` at the first non-ws byte
        /// of item 0, or consumes `close` and returns `false` if the container is empty
        /// (credit lalinsky/json.zig 443bd1c3 src/decode.zig:L473-L477).
        pub inline fn firstItem(self: *Self, comptime close: u8) WireError!bool {
            const ch = try self.peek();
            if (ch == close) {
                self.pos += 1;
                return false;
            }
            return true;
        }

        /// Right after an item: consumes `,` (rejecting trailing `,}` / `,]` with exact offset)
        /// and positions `self.pos` on the next item's first non-ws byte, or consumes `close`
        /// and returns `false` (credit lalinsky/json.zig 443bd1c3 src/decode.zig:L481-L493).
        pub inline fn nextItem(self: *Self, comptime close: u8) WireError!bool {
            const src = self.input;
            if (self.pos < src.len) {
                const ch = src[self.pos];
                if (ch == ',') {
                    @branchHint(.likely);
                    const np = self.pos + 1;
                    if (np < src.len and src[np] > ' ' and src[np] != close) {
                        @branchHint(.likely);
                        self.pos = np;
                        return true;
                    }
                    self.pos = np;
                    self.skipWs();
                    if (self.pos < src.len and src[self.pos] != close) {
                        @branchHint(.likely);
                        return true;
                    }
                    return self.fail(error.Syntax, self.pos);
                }
                if (ch == close) {
                    self.pos += 1;
                    return false;
                }
            }
            self.skipWs();
            if (self.pos < src.len) {
                const ch = src[self.pos];
                if (ch == ',') {
                    self.pos += 1;
                    self.skipWs();
                    if (self.pos < src.len and src[self.pos] != close) return true;
                    return self.fail(error.Syntax, self.pos);
                }
                if (ch == close) {
                    self.pos += 1;
                    return false;
                }
            }
            return self.fail(error.Syntax, self.pos);
        }

        /// Consumes `,` between known-remaining Pass-2 array items and rejects trailing `]`.
        pub inline fn nextArrayComma(self: *Self) WireError!void {
            const src = self.input;
            if (self.pos < src.len and src[self.pos] == ',') {
                @branchHint(.likely);
                const np = self.pos + 1;
                if (np < src.len and src[np] > ' ' and src[np] != ']') {
                    @branchHint(.likely);
                    self.pos = np;
                    return;
                }
                self.pos = np;
                self.skipWs();
                if (self.pos < src.len and src[self.pos] != ']') {
                    @branchHint(.likely);
                    return;
                }
                return self.fail(error.Syntax, self.pos);
            }
            self.skipWs();
            if (self.pos < src.len and src[self.pos] == ',') {
                self.pos += 1;
                self.skipWs();
                if (self.pos < src.len and src[self.pos] != ']') return;
            }
            return self.fail(error.Syntax, self.pos);
        }

        /// Whole-token comptime match at `self.pos` using comptime-sized word loads
        /// (credit lalinsky/json.zig 443bd1c3 src/decode.zig:L403-L413).
        /// Leaves `self.pos` untouched on mismatch.
        pub inline fn tryToken(self: *Self, comptime lit: []const u8) bool {
            if (self.input.len - self.pos >= lit.len) {
                @branchHint(.likely);
                if (eqlComptimeBytes(lit, self.input[self.pos..][0..lit.len])) {
                    self.pos += lit.len;
                    return true;
                }
            }
            return false;
        }

        pub inline fn finish(self: *Self) WireError!void {
            if (self.pos == self.input.len) {
                @branchHint(.likely);
                return;
            }
            self.skipWs();
            if (self.pos != self.input.len) return self.fail(error.TrailingData, self.pos);
        }

        pub inline fn takeNull(self: *Self) bool {
            self.skipWs();
            const rem = self.input[self.pos..];
            if (rem.len >= 4 and eqlComptimeBytes("null", rem[0..4]) and (rem.len == 4 or token_delim_table[rem[4]])) {
                self.pos += 4;
                return true;
            }
            return false;
        }

        pub inline fn readBool(self: *Self) WireError!bool {
            const ch = try self.peek();
            const start = self.pos;
            const rem = self.input[start..];
            if (ch == 't' and rem.len >= 4 and eqlComptimeBytes("true", rem[0..4]) and (rem.len == 4 or token_delim_table[rem[4]])) {
                self.pos = start + 4;
                return true;
            }
            if (ch == 'f' and rem.len >= 5 and eqlComptimeBytes("false", rem[0..5]) and (rem.len == 5 or token_delim_table[rem[5]])) {
                self.pos = start + 5;
                return false;
            }
            return self.fail(error.Syntax, start);
        }

        pub inline fn skipScalarToken(self: *Self) WireError!void {
            const ch = try self.peek();
            const start = self.pos;
            if (bare_stop_table[ch]) return self.fail(error.Syntax, start);
            const src = self.input;
            var i = start + 1;
            while (i < src.len and !bare_stop_table[src[i]]) : (i += 1) {}
            self.pos = i;
        }

        pub inline fn readRawNumber(self: *Self) WireError!RawNumber {
            const ch = try self.peek();
            const start = self.pos;
            if (bare_stop_table[ch]) return self.fail(error.Syntax, start);
            const src = self.input;
            var i = start + 1;
            while (i < src.len and !bare_stop_table[src[i]]) : (i += 1) {}
            self.pos = i;
            const raw = src[start..i];
            if ((ch >= '0' and ch <= '9') or ch == '-') {
                @branchHint(.likely);
                return .{ .raw = raw, .start = start };
            }
            return self.classifyNonDigitNumber(ch, raw, start);
        }

        noinline fn classifyNonDigitNumber(self: *const Self, ch: u8, raw: []const u8, start: usize) WireError!RawNumber {
            @branchHint(.cold);
            if (eqlLiteral("true", raw) or eqlLiteral("false", raw) or eqlLiteral("null", raw)) {
                return self.fail(error.Syntax, start);
            }
            if (ch == '+' or ch == '.') return .{ .raw = raw, .start = start };
            return self.fail(error.InvalidNumber, start);
        }

        /// Pass-1 enum string boundary scan (32-byte AVX2 / 16-byte SIMD escape-parity scan).
        pub fn stringBoundary(self: *Self) WireError!void {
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

        /// Pass-1 SIMD string measurement: stops ONLY on `"`, `\`, `< 0x20`, piggybacks
        /// `acc |= bytes` with exact lane-masked non-ASCII detection (zero false positives
        /// on pure-ASCII runs between escapes!), validates UTF-8 once on non-ASCII runs,
        /// and computes `\uXXXX` UTF-8 lengths directly without `utf8Encode`.
        pub inline fn measureString(self: *Self) DecodeError!usize {
            return (try self.scanTextSpan()).decoded_len;
        }

        /// Scans and validates a JSON string, returning its source span, exact decoded byte length,
        /// and whether it contained escapes. Pure ASCII pays zero UTF-8 validation.
        pub fn scanTextSpan(self: *Self) DecodeError!TextSpan {
            try self.consumeByte('"');
            const src = self.input;
            const content_start = self.pos;
            var i = content_start;

            // Pure-ASCII fast path: signed i8 < 0x20 catches BOTH control chars (0x00..0x1f)
            // and non-ASCII bytes (0x80..0xff) in one instruction, avoiding per-chunk
            // `acc |= bytes` and `highBitMask` on pure-ASCII strings.
            while (i + width <= src.len) {
                const bytes: Bytes = src[i..][0..width].*;
                const stop = mask(
                    (bytes == @as(Bytes, @splat('"'))) |
                        (bytes == @as(Bytes, @splat('\\'))) |
                        (@as(@Vector(width, i8), @bitCast(bytes)) < @as(@Vector(width, i8), @splat(0x20))),
                );
                if (stop == 0) {
                    i += width;
                    continue;
                }
                i += @ctz(stop);
                if (src[i] == '"') {
                    @branchHint(.likely);
                    self.pos = i + 1;
                    return .{
                        .start = content_start,
                        .end = i,
                        .decoded_len = i - content_start,
                        .has_escapes = false,
                        .present = true,
                    };
                }
                break;
            }

            var total_len: usize = i - content_start;
            var has_escapes = false;

            while (true) {
                const run_start = i;
                var acc: Bytes = @splat(0);
                var non_ascii = false;
                var hit_special = false;

                while (i + width <= src.len) {
                    const bytes: Bytes = src[i..][0..width].*;
                    const special = stringSpecialMask(bytes);
                    if (special == 0) {
                        acc |= bytes;
                        i += width;
                        continue;
                    }
                    const n: usize = @ctz(special);
                    const before_mask: Mask = (special & (0 -% special)) -% 1;
                    const hi = highBitMask(acc) | (highBitMask(bytes) & before_mask);
                    i += n;
                    if (src[i] == '"' and hi == 0) {
                        @branchHint(.likely);
                        self.pos = i + 1;
                        return .{
                            .start = content_start,
                            .end = i,
                            .decoded_len = total_len + (i - run_start),
                            .has_escapes = has_escapes,
                            .present = true,
                        };
                    }
                    non_ascii = hi != 0;
                    hit_special = true;
                    break;
                }

                if (!hit_special) {
                    var tail_or: u8 = if (highBitMask(acc) != 0) 0x80 else 0;
                    while (i < src.len) {
                        const ch = src[i];
                        if (ch == '"' or ch == '\\' or ch < 0x20) {
                            hit_special = true;
                            break;
                        }
                        tail_or |= ch;
                        i += 1;
                    }
                    non_ascii = tail_or >= 0x80;
                }

                if (non_ascii) {
                    const raw = src[run_start..i];
                    if (!validateUtf8Fast(raw)) {
                        return self.fail(error.InvalidText, run_start + findInvalidUtf8Offset(raw));
                    }
                }

                if (!hit_special) return self.fail(error.Syntax, src.len);

                total_len += i - run_start;
                const ch = src[i];
                if (ch == '"') {
                    @branchHint(.likely);
                    self.pos = i + 1;
                    return .{
                        .start = content_start,
                        .end = i,
                        .decoded_len = total_len,
                        .has_escapes = has_escapes,
                        .present = true,
                    };
                }
                if (ch < 0x20) return self.fail(error.InvalidText, i);

                // ch == '\\'
                has_escapes = true;
                const esc_start = i;
                if (src.len - i < 2) return self.fail(error.InvalidText, esc_start);
                switch (src[i + 1]) {
                    '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => {
                        i += 2;
                        total_len += 1;
                    },
                    'u' => {
                        total_len += measureUnicodeEscape(src, &i) catch return self.fail(error.InvalidText, esc_start);
                    },
                    else => return self.fail(error.InvalidText, esc_start),
                }
            }
        }

        /// Pass-2 SIMD string delivery into the pre-sized text bucket.
        /// UTF-8 was already validated in Pass 1 (`measureString`), so raw runs copy straight at
        /// full 32-byte AVX2 speed using bounds-checked fixed-width stores (credit simdjson
        /// `stringparsing.h`) without re-validating UTF-8.
        pub fn deliverString(self: *Self, dst: []u8) DecodeError![]u8 {
            try self.consumeByte('"');
            const src = self.input;
            var i = self.pos;
            var d: usize = 0;

            while (true) {
                var hit_special = false;
                const fast_limit = i + @min(src.len - i, dst.len - d);
                while (i + width <= fast_limit) {
                    const bytes: Bytes = src[i..][0..width].*;
                    const special = stringSpecialMask(bytes);
                    if (special == 0) {
                        dst[d..][0..width].* = bytes;
                        i += width;
                        d += width;
                        continue;
                    }
                    const n: usize = @ctz(special);
                    if (n > 0) {
                        dst[d..][0..width].* = bytes;
                        i += n;
                        d += n;
                    }
                    if (src[i] == '"') {
                        @branchHint(.likely);
                        self.pos = i + 1;
                        return dst[0..d];
                    }
                    hit_special = true;
                    break;
                }

                if (!hit_special) {
                    const run_start = i;
                    while (i < src.len) {
                        const ch = src[i];
                        if (ch == '"' or ch == '\\' or ch < 0x20) {
                            hit_special = true;
                            break;
                        }
                        i += 1;
                    }
                    const n = i - run_start;
                    if (n > 0) {
                        if (dst.len - d < n) return error.Inconsistent;
                        @memcpy(dst[d..][0..n], src[run_start..][0..n]);
                        d += n;
                    }
                    if (!hit_special) return self.fail(error.Syntax, src.len);
                    if (src[i] == '"') {
                        @branchHint(.likely);
                        self.pos = i + 1;
                        return dst[0..d];
                    }
                }

                const ch = src[i];
                if (ch < 0x20) return self.fail(error.InvalidText, i);

                // ch == '\\'
                const esc_start = i;
                if (src.len - i < 2) return self.fail(error.InvalidText, esc_start);
                switch (src[i + 1]) {
                    '"', '\\', '/' => {
                        if (d >= dst.len) return error.Inconsistent;
                        dst[d] = src[i + 1];
                        d += 1;
                        i += 2;
                    },
                    'b' => {
                        if (d >= dst.len) return error.Inconsistent;
                        dst[d] = 0x08;
                        d += 1;
                        i += 2;
                    },
                    'f' => {
                        if (d >= dst.len) return error.Inconsistent;
                        dst[d] = 0x0c;
                        d += 1;
                        i += 2;
                    },
                    'n' => {
                        if (d >= dst.len) return error.Inconsistent;
                        dst[d] = '\n';
                        d += 1;
                        i += 2;
                    },
                    'r' => {
                        if (d >= dst.len) return error.Inconsistent;
                        dst[d] = '\r';
                        d += 1;
                        i += 2;
                    },
                    't' => {
                        if (d >= dst.len) return error.Inconsistent;
                        dst[d] = '\t';
                        d += 1;
                        i += 2;
                    },
                    'u' => {
                        const cp = decodeUnicodeEscape(src, &i) catch return self.fail(error.InvalidText, esc_start);
                        d += try encodeUtf8Inline(cp, dst[d..]);
                    },
                    else => return self.fail(error.InvalidText, esc_start),
                }
            }
        }

        /// Decodes a JSON string into `name_buf`. On overflow, stops writing and continues
        /// validating UTF-8/escapes to the closing `"` before returning `.too_long`.
        pub fn decodeName(self: *Self, name_buf: []u8) DecodeError!NameResult {
            try self.consumeByte('"');
            const src = self.input;
            var i = self.pos;
            var d: usize = 0;
            var overflow = false;

            while (true) {
                const run_start = i;
                var acc: Bytes = @splat(0);
                var non_ascii = false;
                var hit_special = false;

                while (i + width <= src.len) {
                    const bytes: Bytes = src[i..][0..width].*;
                    const special = stringSpecialMask(bytes);
                    if (special == 0) {
                        acc |= bytes;
                        i += width;
                        continue;
                    }
                    const n: usize = @ctz(special);
                    const before_mask: Mask = (special & (0 -% special)) -% 1;
                    non_ascii = (highBitMask(acc) | (highBitMask(bytes) & before_mask)) != 0;
                    i += n;
                    hit_special = true;
                    break;
                }

                if (!hit_special) {
                    var tail_or: u8 = if (highBitMask(acc) != 0) 0x80 else 0;
                    while (i < src.len) {
                        const ch = src[i];
                        if (ch == '"' or ch == '\\' or ch < 0x20) {
                            hit_special = true;
                            break;
                        }
                        tail_or |= ch;
                        i += 1;
                    }
                    non_ascii = tail_or >= 0x80;
                }

                const raw = src[run_start..i];
                if (non_ascii and !validateUtf8Fast(raw)) {
                    return self.fail(error.InvalidText, run_start + findInvalidUtf8Offset(raw));
                }
                if (!hit_special) return self.fail(error.Syntax, src.len);

                if (!overflow and raw.len > 0) {
                    if (raw.len <= name_buf.len - d) {
                        @memcpy(name_buf[d..][0..raw.len], raw);
                        d += raw.len;
                    } else {
                        overflow = true;
                    }
                }

                const ch = src[i];
                if (ch == '"') {
                    @branchHint(.likely);
                    self.pos = i + 1;
                    return if (overflow) .too_long else .{ .ok = name_buf[0..d] };
                }
                if (ch < 0x20) return self.fail(error.InvalidText, i);

                // ch == '\\'
                const esc_start = i;
                if (src.len - i < 2) return self.fail(error.InvalidText, esc_start);
                switch (src[i + 1]) {
                    '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => |esc| {
                        const out_ch: u8 = switch (esc) {
                            '"', '\\', '/' => esc,
                            'b' => 0x08,
                            'f' => 0x0c,
                            'n' => '\n',
                            'r' => '\r',
                            't' => '\t',
                            else => unreachable,
                        };
                        i += 2;
                        if (!overflow) {
                            if (d < name_buf.len) {
                                name_buf[d] = out_ch;
                                d += 1;
                            } else overflow = true;
                        }
                    },
                    'u' => {
                        const cp = decodeUnicodeEscape(src, &i) catch return self.fail(error.InvalidText, esc_start);
                        if (!overflow) {
                            var tmp: [4]u8 = undefined;
                            const n = encodeUtf8Inline(cp, &tmp) catch unreachable;
                            if (n <= name_buf.len - d) {
                                @memcpy(name_buf[d..][0..n], tmp[0..n]);
                                d += n;
                            } else overflow = true;
                        }
                    },
                    else => return self.fail(error.InvalidText, esc_start),
                }
            }
        }

        /// Fast zero-copy plain-ASCII key/enum reader using a single 16-byte SIMD scan
        /// for keys < 16 bytes, falling back to scalar scan / `decodeName`.
        pub inline fn readKey(self: *Self, name_buf: []u8) DecodeError!NameResult {
            self.skipWs();
            if (self.pos >= self.input.len or self.input[self.pos] != '"') {
                return self.fail(error.Syntax, self.pos);
            }
            const open = self.pos;
            const src = self.input;
            const start = open + 1;
            if (src.len - start >= 16) {
                @branchHint(.likely);
                const chunk: Bytes16 = src[start..][0..16].*;
                // Signed i8 < 0x20 catches BOTH control chars (0x00..0x1f) and non-ASCII (0x80..0xff) in 1 instruction.
                const stop = mask16(
                    (chunk == @as(Bytes16, @splat('"'))) |
                        (chunk == @as(Bytes16, @splat('\\'))) |
                        (@as(@Vector(16, i8), @bitCast(chunk)) < @as(@Vector(16, i8), @splat(0x20))),
                );
                if (stop != 0) {
                    const n: usize = @ctz(stop);
                    if (src[start + n] == '"') {
                        @branchHint(.likely);
                        self.pos = start + n + 1;
                        if (n > name_buf.len) {
                            @branchHint(.unlikely);
                            return .too_long;
                        }
                        return .{ .ok = src[start .. start + n] };
                    }
                    self.pos = open;
                    return self.decodeName(name_buf);
                }
            }
            var i = start;
            const limit = @min(src.len, i +| name_buf.len +| 1);
            while (i < limit) : (i += 1) {
                const ch = src[i];
                if (ch == '"') {
                    @branchHint(.likely);
                    self.pos = i + 1;
                    return .{ .ok = src[start..i] };
                }
                if (ch == '\\' or ch < 0x20 or ch >= 0x80) break;
            }
            self.pos = open;
            return self.decodeName(name_buf);
        }

        /// Combined key + `:` reader: consumes `"key":` in one 16-byte SIMD step on the
        /// common compact-JSON path. On `.too_long` leaves `self.pos` right after the closing `"`
        /// (same as `readKey` before `consumeByte(':')`).
        pub inline fn readKeyColon(self: *Self, name_buf: []u8) DecodeError!NameResult {
            self.skipWs();
            if (self.pos >= self.input.len or self.input[self.pos] != '"') {
                return self.fail(error.Syntax, self.pos);
            }
            const open = self.pos;
            const src = self.input;
            const start = open + 1;
            if (src.len - start >= 16) {
                @branchHint(.likely);
                const chunk: Bytes16 = src[start..][0..16].*;
                // Signed i8 < 0x20 catches BOTH control chars (0x00..0x1f) and non-ASCII (0x80..0xff) in 1 instruction.
                const stop = mask16(
                    (chunk == @as(Bytes16, @splat('"'))) |
                        (chunk == @as(Bytes16, @splat('\\'))) |
                        (@as(@Vector(16, i8), @bitCast(chunk)) < @as(@Vector(16, i8), @splat(0x20))),
                );
                if (stop != 0) {
                    const n: usize = @ctz(stop);
                    if (src[start + n] == '"') {
                        @branchHint(.likely);
                        const after_q = start + n + 1;
                        if (n > name_buf.len) {
                            @branchHint(.unlikely);
                            self.pos = after_q;
                            return .too_long;
                        }
                        if (after_q < src.len and src[after_q] == ':') {
                            @branchHint(.likely);
                            self.pos = after_q + 1;
                            return .{ .ok = src[start .. start + n] };
                        }
                        self.pos = after_q;
                        try self.consumeByte(':');
                        return .{ .ok = src[start .. start + n] };
                    }
                    self.pos = open;
                    const res = try self.decodeName(name_buf);
                    if (res == .ok) try self.consumeByte(':');
                    return res;
                }
            }
            self.pos = open;
            const res = try self.readKey(name_buf);
            if (res == .ok) try self.consumeByte(':');
            return res;
        }

        /// Pass-1 SIMD counter for UNBOUNDED flat scalar slices (`max_items == null` only).
        pub fn countNumericArray(self: *Self) WireError!usize {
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
                const bad = mask(
                    (block == @as(Bytes, @splat('['))) |
                        (block == @as(Bytes, @splat('{'))) |
                        (block == @as(Bytes, @splat('}'))) |
                        (block == @as(Bytes, @splat('"'))) |
                        (block == @as(Bytes, @splat('\\'))),
                ) & before;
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
        pub fn countNestedArray(self: *Self, remaining_depth: usize) DecodeError!usize {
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
                const structural = mask(
                    (block == @as(Bytes, @splat('['))) |
                        (block == @as(Bytes, @splat(']'))) |
                        (block == @as(Bytes, @splat('{'))) |
                        (block == @as(Bytes, @splat('}'))) |
                        (block == @as(Bytes, @splat(','))),
                );
                var events = (structural | qb.slashes) & ~qb.in_string;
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
        pub fn skipValue(self: *Self, ctx: anytype, remaining_depth: usize) DecodeError!void {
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
                        const brackets = mask(
                            (block == @as(Bytes, @splat('['))) |
                                (block == @as(Bytes, @splat(']'))) |
                                (block == @as(Bytes, @splat('{'))) |
                                (block == @as(Bytes, @splat('}'))),
                        );
                        var events = (brackets | qb.slashes) & ~qb.in_string;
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
}
