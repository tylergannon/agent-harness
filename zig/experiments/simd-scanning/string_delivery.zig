//! Write one JSON string into a disjoint, caller-owned byte slice.
//! A failure can dirty the slice. Only success supplies lengths to publish.
const std = @import("std");
const u = std.unicode;
const t = std.testing;
const b = @import("common.zig");
const ref = @import("scalar.zig");
const Lengths = struct { quoted: usize, decoded: usize, whole_blocks: usize };

fn hex4(src: []const u8) !u16 {
    if (src.len < 4) return error.InvalidString;
    var value: u16 = 0;
    for (src[0..4]) |c| {
        const digit = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => return error.InvalidString,
        };
        value = (value << 4) | digit;
    }
    return value;
}

fn escape(src: []const u8, cursor: *usize) !u21 {
    const rest = src[cursor.*..];
    if (rest.len < 2) return error.InvalidString;
    cursor.* += 2;
    return switch (rest[1]) {
        '"', '\\', '/' => rest[1],
        'b' => 8,
        'f' => 12,
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        'u' => blk: {
            const hi = try hex4(rest[2..]);
            cursor.* += 4;
            if (u.utf16IsLowSurrogate(hi)) return error.InvalidString;
            if (!u.utf16IsHighSurrogate(hi)) break :blk hi;
            if (rest.len < 12 or rest[6] != '\\' or rest[7] != 'u') return error.InvalidString;
            const lo = try hex4(rest[8..]);
            cursor.* += 6;
            break :blk u.utf16DecodeSurrogatePair(&.{ hi, lo }) catch return error.InvalidString;
        },
        else => return error.InvalidString,
    };
}

fn deliver(src: []const u8, dst: []u8) !Lengths {
    if (src.len == 0 or src[0] != '"') return error.InvalidString;
    var i: usize = 1;
    var d: usize = 0;
    var blocks: usize = 0;
    while (i < src.len) {
        if (src.len - i >= b.width) {
            const bytes: b.Bytes = src[i..][0..b.width].*;
            const special = b.eq(bytes, '"') | b.eq(bytes, '\\') |
                b.mask(bytes < @as(b.Bytes, @splat(0x20))) |
                b.mask(bytes >= @as(b.Bytes, @splat(0x80)));
            // @ctz(0) is the full width. Never store across a stop byte.
            const n: usize = @ctz(special);
            if (dst.len - d < n) return error.DestinationFull;
            if (n == b.width) {
                dst[d..][0..b.width].* = bytes;
                blocks += 1;
            } else {
                @memcpy(dst[d..][0..n], src[i..][0..n]);
            }
            i += n;
            d += n;
            if (n == b.width) continue;
        }

        switch (src[i]) {
            '"' => return .{ .quoted = i + 1, .decoded = d, .whole_blocks = blocks },
            0...0x1f => return error.InvalidString,
            '\\' => {
                const cp = try escape(src, &i);
                const n = u.utf8CodepointSequenceLength(cp) catch return error.InvalidString;
                if (dst.len - d < n) return error.DestinationFull;
                _ = u.utf8Encode(cp, dst[d..][0..n]) catch return error.InvalidString;
                d += n;
            },
            else => {
                const n = u.utf8ByteSequenceLength(src[i]) catch return error.InvalidString;
                if (src.len - i < n) return error.InvalidString;
                if (n > 1) _ = u.utf8Decode(src[i..][0..n]) catch return error.InvalidString;
                if (dst.len - d < n) return error.DestinationFull;
                @memcpy(dst[d..][0..n], src[i..][0..n]);
                i += n;
                d += n;
            },
        }
    }
    return error.InvalidString;
}

fn guarded(buf: []const u8, start: usize, len: usize) !void {
    for (buf[0..start]) |c| try t.expectEqual(0xa5, c);
    for (buf[start + len ..]) |c| try t.expectEqual(0xa5, c);
}

fn check(src: []const u8, offset: usize) !void {
    var scratch: [4096]u8 = undefined;
    const want = try ref.decode(src, &scratch);
    const end = ref.stringEnd(src).?;
    var buf: [256]u8 align(16) = @splat(0xa5);
    const dst = buf[offset..][0..want.len];
    const got = try deliver(src, dst);
    try t.expectEqual(end, got.quoted);
    try t.expectEqual(want.len, got.decoded);
    try t.expectEqualSlices(u8, want, dst);
    try guarded(&buf, offset, want.len);
    // A caller can also lease its entire unused tail. The bytes after the
    // decoded string must remain available even when a full store would fit.
    @memset(&buf, 0xa5);
    try t.expectEqual(got, try deliver(src, buf[offset..]));
    try t.expectEqualSlices(u8, want, dst);
    try guarded(&buf, offset, want.len);
    if (dst.len > 0) {
        @memset(&buf, 0xa5);
        try t.expectError(error.DestinationFull, deliver(src, dst[0 .. dst.len - 1]));
        try guarded(&buf, offset, want.len - 1);
    }
}

test "all stops cross the block boundary with exact or one-short output" {
    const cases = [_][]const u8{
        "",        "\\\"",    "\\\\",    "\\/",            "\\b\\f\\n\\r\\t",
        "\\u0000", "\\u00e9", "\\u20AC", "\\uD83D\\uDE00", "\\udbff\\udfff",
        "é",
        "€",
        "😀",
    };
    const suffix = "abcdefghijklmnop\"";
    const next = ",\"next\":[]";
    var buf: [160]u8 align(16) = undefined;
    for (cases) |body| for (0..16) |offset| for (0..33) |pad| {
        const src = buf[offset..];
        src[0] = '"';
        @memset(src[1..][0..pad], 'x');
        @memcpy(src[1 + pad ..][0..body.len], body);
        const pos = 1 + pad + body.len;
        src[pos] = '"';
        try check(src[0 .. pos + 1], 16 - offset);
        @memcpy(src[pos..][0..suffix.len], suffix);
        const end = pos + suffix.len;
        @memcpy(src[end..][0..next.len], next);
        try check(src[0..end], 16 - offset);
        try check(src[0 .. end + next.len], 16 - offset);
    };
}

test "resume full stores after a split surrogate pair and retain bytes after source reuse" {
    const plain = "0123456789abcdef";
    const prefix = plain ++ "123456789012345";
    var src = ("\"" ++ prefix ++ "\\uD83D\\uDE00" ++ plain ++ "\"").*;
    const want = prefix ++ "😀" ++ plain;
    var dst: [want.len]u8 = undefined;
    const got = try deliver(&src, &dst);
    @memset(&src, 0xcc);
    try t.expectEqual(Lengths{ .quoted = src.len, .decoded = want.len, .whole_blocks = 2 }, got);
    try t.expectEqualStrings(want, &dst);
}

test "empty, every source truncation and every short destination" {
    try check("\"\"", 1);
    const src = "\"abcdefghijklmnop-é-\\u0000-\\uD83D\\uDE00-😀-\\n\"";
    var scratch: [4096]u8 = undefined;
    var buf: [128]u8 = undefined;
    const want = try ref.decode(src, &scratch);
    for (0..src.len) |n| {
        try t.expectError(error.InvalidString, ref.decode(src[0..n], &scratch));
        try t.expectError(error.InvalidString, deliver(src[0..n], &buf));
    }
    for (0..want.len) |n| {
        @memset(&buf, 0xa5);
        try t.expectError(error.DestinationFull, deliver(src, buf[1..][0..n]));
        try guarded(&buf, 1, n);
    }
}

test "reject malformed raw UTF-8, controls, escapes and surrogate pairs at every lane" {
    const bad = [_][]const u8{
        "\x00",         "\x1f",             "\n",      "\x80",           "\xc0\x80",      "\xe0\x80\x80", "\xf0\x80\x80\x80",
        "\xed\xa0\x80", "\xf4\x90\x80\x80", "\xff",    "\xe2(\xa1",      "\xf0\x9f",      "\\v",          "\\u00g0",
        "\\u+123",      "\\uD800",          "\\uDC00", "\\uD800\\uABCD", "\\uD800\\uDFF",
    };
    var scratch: [4096]u8 = undefined;
    var dst: [128]u8 = undefined;
    var buf: [128]u8 = undefined;
    for (bad) |body| for (0..32) |prefix| {
        const wire = try std.fmt.bufPrint(&buf, "\"{s}{s}\"", .{ "abcdefghijklmnopqrstuvwxyz012345"[0..prefix], body });
        try t.expectError(error.InvalidString, ref.decode(wire, &scratch));
        try t.expectError(error.InvalidString, deliver(wire, &dst));
    };
}
