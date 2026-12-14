const t = @import("std").testing;
const h = @import("agent_harness");
test "record order, escaped key and enum, nullable and exact arrays" {
    const T = struct {
        ok: bool,
        n: [2]?i7,
        state: enum { done, waiting },
        missing: ?u32,
        pub const json_schema = .{ .fields = .{ .missing = .{ .required = false } } };
    };
    const C = h.Codec(T);
    const v = try C.decode(t.allocator,
        \\{"ok":true,"st\u0061te" : "d\u006fne","n":[-64,null]}
    , null);
    try t.expect(v.ok and v.state == .done and v.n[0] == -64 and v.n[1] == null and v.missing == null);
}
test "fixed grammar reports absolute offsets" {
    const T = struct { a: ?bool };
    inline for (.{
        .{ "{}", error.MissingKey, 1 },
        .{ "{\"a\":null,\"\\u0061\":false}", error.DuplicateKey, 10 },
        .{ "{\"a\":true,}", error.Syntax, 10 },
        .{ "{\"x\":true}", error.UnknownKey, 1 },
        .{ "{\"a\":null}{}", error.TrailingData, 10 },
    }) |bad| {
        var diag: h.Diagnostic = .{ .storage = &.{} };
        try t.expectError(bad[1], h.Codec(T).decode(t.allocator, bad[0], &diag));
        try t.expectEqual(bad[2], diag.offset);
        try t.expect(diag.reason == @field(h.Reason, @errorName(bad[1])));
    }
}
