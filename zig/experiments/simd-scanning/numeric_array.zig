//! Count a flat numeric list. Full number grammar and conversion belong to construction.
const b = @import("common.zig");
const ref = @import("scalar.zig");
const t = @import("std").testing;

fn count(src: []const u8) !b.Array {
    if (src.len == 0) return error.Incomplete;
    if (src[0] != '[') return error.ExpectedArray;
    const first = b.skipSpace(src, 1);
    if (first == src.len) return error.Incomplete;
    if (src[first] == ']') return .{ .count = 0, .end = first + 1 };

    var n: usize = 1;
    var i: usize = 1;
    while (i < src.len) {
        const block = b.load(src[i..]);
        const close = b.eq(block, ']');
        // Isolate lanes strictly before the first close, or all lanes.
        const before = (close & (0 -% close)) -% 1;
        const foreign = b.eq(block, '[') | b.eq(block, '{') | b.eq(block, '}') | b.eq(block, '"');
        if (foreign & before != 0) return error.WrongShape;
        n += @popCount(b.eq(block, ',') & before);
        if (close != 0) return .{ .count = n, .end = i + @ctz(close) + 1 };
        i += @min(src.len - i, b.width);
    }
    return error.Incomplete;
}

test "empty, singleton, many blocks, arbitrary precision and a following field" {
    try ref.checkArray(count, "", 0);
    try ref.checkArray(count, " \r\n\t", 0);
    try ref.checkArray(count, " -0.03e+17 ", 1);
    const group = "1,2,3,4,5,6,7,8,";
    try ref.checkArray(count, group ++ group ++ group ++ group ++ "9007199254740993,1e99999", 34);
}

test "a count does not certify number grammar or convert to a native type" {
    try t.expectEqual(3, (try count("[1,2,999]")).count);
    try t.expectEqual(2, (try count("[01,1e+]")).count);
    try t.expectError(error.WrongShape, count("[1,\"2,3\"]"));
    try t.expectError(error.WrongShape, count("[[1,2]]"));
}
