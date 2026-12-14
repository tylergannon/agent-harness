const std = @import("std");
const t = std.testing;
const Codec = @import("agent_harness").Codec;
const W = std.Io.Writer;
const Answer = union(enum) {
    ok: struct {
        n: [2]i7,
        why: ?[]const u8,
        pub const json_schema = .{ .fields = .{ .why = .{ .required = false, .description = "Note" } } };
    },
    no: struct { error_code: ?enum { slow, busy } },
    pub const json_schema = .{ .description = "A\"B", .discriminator = "kind" };
};
test "tag first, absent null omitted, required null explicit, signed zero" {
    var buf: [512]u8 = undefined;
    var w = W.fixed(&buf);
    try Codec(Answer).encode(&w, .{ .ok = .{ .n = .{ -64, 63 }, .why = null } });
    try Codec(Answer).encode(&w, .{ .no = .{ .error_code = null } });
    try Codec([2]f32).encode(&w, .{ -0.0, 0.0 });
    try Codec([]const u8).encode(&w, "水\\\"\x01");
    try t.expectEqualStrings(
        \\{"kind":"ok","n":[-64,63]}{"kind":"no","error_code":null}[-0,0]"水\\\"\u0001"
    , w.buffered());
}
test "schema is closed, alternatives disjoint and nullable independent of presence" {
    var buf: [1024]u8 = undefined;
    var w = W.fixed(&buf);
    try Codec(Answer).writeSchema(&w);
    try t.expectEqualStrings(
        \\{"description":"A\"B","oneOf":[{"type":"object","properties":{"kind":{"const":"ok"},"n":{"type":"array","items":{"type":"integer","minimum":-64,"maximum":63},"minItems":2,"maxItems":2},"why":{"description":"Note","anyOf":[{"type":"string"},{"type":"null"}]}},"required":["kind","n"],"additionalProperties":false},{"type":"object","properties":{"kind":{"const":"no"},"error_code":{"anyOf":[{"type":"string","enum":["slow","busy"]},{"type":"null"}]}},"required":["kind","error_code"],"additionalProperties":false}]}
    , w.buffered());
}
test "bad text, nonfinite output and short sinks" {
    var w: W = .failing;
    try t.expectError(error.InvalidText, Codec([]const u8).encode(&w, "\xff"));
    try t.expectError(error.NonFinite, Codec(f32).encode(&w, std.math.inf(f32)));
    try t.expectError(error.NonFinite, Codec(f64).encode(&w, std.math.nan(f64)));
    try t.expectError(error.WriteFailed, Codec(bool).encode(&w, true));
    try t.expectError(error.WriteFailed, Codec(Answer).writeSchema(&w));
}
