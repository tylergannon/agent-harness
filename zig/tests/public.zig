const std = @import("std");
const t = std.testing;
const Codec = @import("agent_harness").Codec;
const c = @import("common.zig");
const Text = c.Text;

pub const Review = struct {
    summary: Text,
    recommendation: ?Text,
    confidence: ?f32,
    verdict: enum { accept, revise },
    approved: bool,
    findings: []const struct { message: Text, line: u32 },
    pub const json_schema = .{
        .description = "A code review",
        .fields = .{ .recommendation = .{ .description = "Suggested course of action" } },
    };
};

const C = Codec(Review);
pub const first =
    \\{"summary":"Check \"A\"","recommendation":"Fix it","confidence":null,"verdict":"revise","approved":false,"findings":[{"message":"First","line":1},{"message":"Second","line":2}]}
;
pub const late =
    \\{"summary":"Later","recommendation":null,"confidence":0,"verdict":"accept","approved":true,"findings":[{"message":"First","line":1},{"message":"Second","line":-1}]}
;
fn checkFirst(v: Review) !void {
    try t.expectEqualStrings("Check \"A\"", v.summary);
    try t.expectEqualStrings("Fix it", v.recommendation.?);
    try t.expect(v.confidence == null and v.verdict == .revise and !v.approved);
    try t.expectEqual(2, v.findings.len);
    try t.expectEqualStrings("First", v.findings[0].message);
    try t.expectEqualStrings("Second", v.findings[1].message);
    try t.expectEqual(1, v.findings[0].line);
    try t.expectEqual(2, v.findings[1].line);
}
fn checkSecond(v: Review) !void {
    try t.expectEqualStrings("Next", v.summary);
    try t.expect(v.recommendation == null and v.confidence.? == 0 and v.verdict == .accept and v.approved and v.findings.len == 0);
}

test "two reviews survive scratch reuse, late failure, teardown and re-encoding" {
    try t.expect(C.strict_shape);
    try c.schema(Review, @embedFile("../testdata/local/Review.json"));
    const saved = blk: {
        var results = std.heap.ArenaAllocator.init(t.allocator);
        defer results.deinit();
        const a = results.allocator();
        var one: Review = undefined;
        var two: Review = undefined;
        {
            var scratch = std.heap.ArenaAllocator.init(t.allocator);
            defer scratch.deinit();
            var input = first.*;
            one = try C.decode(a, scratch.allocator(), &input);
            @memset(&input, '?');
            _ = scratch.reset(.retain_capacity);
            try checkFirst(one);
            two = try C.decode(a, scratch.allocator(),
                \\{"summary":"Next","recommendation":null,"confidence":0,"verdict":"accept","approved":true,"findings":[]}
            );
            _ = scratch.reset(.free_all);
            try checkFirst(one);
            try checkSecond(two);
            try t.expectError(error.Overflow, C.decode(a, scratch.allocator(), late));
            try checkFirst(one);
            try checkSecond(two);
        }
        try checkFirst(one);
        try checkSecond(two);
        var limited = t.FailingAllocator.init(a, .{ .fail_index = 4 });
        try t.expectError(error.OutOfMemory, C.decode(limited.allocator(), t.allocator, first));
        try checkFirst(one);
        try checkSecond(two);
        try c.encoded(Review, one, first);
        break :blk try t.allocator.dupe(u8, one.findings[1].message);
    };
    defer t.allocator.free(saved);
    try t.expectEqualStrings("Second", saved);
}

test "diagnostic path outlives failed answer, scratch and allocation failure" {
    var location: @import("agent_harness").Diagnostic = undefined;
    {
        var scratch = std.heap.ArenaAllocator.init(t.allocator);
        defer scratch.deinit();
        var input = late.*;
        try t.expectError(error.Overflow, C.decodeWithDiagnostic(t.allocator, scratch.allocator(), &input, &location));
        @memset(&input, '?');
    }
    try t.expectEqual(3, location.path().len);
    try t.expectEqualStrings("findings", location.path()[0].field);
    try t.expectEqual(1, location.path()[1].index);
    try t.expectEqualStrings("line", location.path()[2].field);
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    try t.expectError(error.OutOfMemory, C.decodeWithDiagnostic(failing.allocator(), t.allocator, first, &location));
    try t.expectEqual(1, location.path().len);
    try t.expectEqualStrings("summary", location.path()[0].field);
    try t.expectError(error.SyntaxError, C.decodeWithDiagnostic(t.allocator, t.allocator, "{!}", &location));
    try t.expectEqual(0, location.path().len);
    try t.expectEqual(1, location.byte_offset.?);
}
