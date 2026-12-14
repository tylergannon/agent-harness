const lib = @import("internal");
const t = @import("std").testing;
test "extent handles escaped quotes, nesting and mismatched braces" {
    const good = "[{\"s\":\"\\\"}][\"}]";
    var c: lib.Cursor = .{ .input = good ++ "!" };
    try lib.skip.value(2, &c);
    try t.expect(c.pos == good.len);
    inline for (.{ "[{]}", "{[}]", "[{", "[" }) |s| try t.expectError(error.Syntax, check(2, s));
    try t.expectError(error.InvalidText, check(2, "[\"x\\"));
}
fn Deep(comptime n: usize) type {
    return if (n == 0) bool else [1]Deep(n - 1);
}
test "finite shape sets depth, including above 32" {
    const depth = lib.facts.Shape(Deep(35)).depth;
    const s = @as([35]u8, @splat(91)) ++ "true" ++ @as([35]u8, @splat(93));
    var c: lib.Cursor = .{ .input = s };
    try lib.skip.value(depth, &c);
    try t.expect(c.pos == s.len);
    try t.expectError(error.DepthExceeded, check(depth, "[" ++ s ++ "]"));
}
test "bounded absolute cursor and truncated path" {
    var buffer: [1]lib.diag.Segment = undefined;
    var d: lib.diag.Diagnostic = .{ .storage = &buffer };
    const outer: lib.Cursor = .{ .input = "xx [ ]!", .diag = &d };
    var c = outer.bounded(2, 6);
    var f: lib.diag.Frame = undefined;
    var g: lib.diag.Frame = undefined;
    c.push(&f, .{ .field = "rows" });
    c.push(&g, .{ .index = 5 });
    c.ws();
    try t.expectError(error.TrailingData, c.finish());
    try t.expect(d.depth == 2 and d.offset == 3 and d.path.len == 1);
    try t.expectEqualStrings("rows", d.path[0].field);
    try lib.skip.value(1, &c);
    try c.finish();
}
fn check(comptime n: usize, s: []const u8) !void {
    var c: lib.Cursor = .{ .input = s };
    try lib.skip.value(n, &c);
}
