const std = @import("std");
const t = std.testing;
const fixtures = @import("fixtures");
const Group = fixtures.types.Group;
const Report = fixtures.types.Report;
const Runs = @import("runs.zig");

// Hand-authored capture. The write position is the entire text budget.
// Only the test caller can supply Bob's count, after observing Alice's addresses.
const Team = struct {
    cursor: Runs,
    rows: []Group,
    names: []const u8,

    fn begin(tail: []u8, members: usize, alice_count: usize) !Team {
        var r = Runs{ .bytes = tail };
        for ([_][]const u8{ "Alice", "Bob" }) |name| @memcpy(try r.claim(u8, name.len), name);
        const names = tail[0..r.used];
        if (members != 2) return error.BadFixture;
        const rows = try r.claim(Group, members);
        const scores = try r.claim(u32, alice_count);
        for (scores, 1..) |*s, i| s.* = @intCast(i);
        rows[0] = .{ .name = names[0..5], .scores = scores };
        return .{ .cursor = r, .rows = rows, .names = names };
    }

    fn finish(self: *Team, bob_count: usize, committed: *usize) !Report {
        const scores = try self.cursor.claim(u32, bob_count);
        for (scores, 4..) |*s, i| s.* = @intCast(i);
        self.rows[1] = .{ .name = self.names[5..], .scores = scores };
        committed.* += self.cursor.used;
        return .{ .groups = self.rows };
    }
};

test "a later count cannot affect either row or Alice's scores, all eight starting residues" {
    try t.expectEqual(32, @sizeOf(Group));
    try t.expectEqual(8, @alignOf(Group));
    var buf: [1024]u8 align(8) = undefined;
    for (0..8) |k| {
        const gap: usize = if (k == 0) 0 else 8 - k;
        const start = k + 8 + gap;
        for ([_]usize{ 2, 200 }) |count| {
            @memset(&buf, 0xaa);
            var end = k;
            const fit = start + 64 + 12 + 4 * count;
            // Identical available space in both trials, independent of count.
            var team = try Team.begin(buf[k..], 2, 3);
            const base = @intFromPtr(&buf);
            try t.expectEqual(base + start, @intFromPtr(&team.rows[0]));
            try t.expectEqual(base + start + 32, @intFromPtr(&team.rows[1]));
            try t.expectEqual(base + start + 64, @intFromPtr(team.rows[0].scores.ptr));
            try t.expectEqual(start + 76, k + team.cursor.used);
            const report = try team.finish(count, &end);
            try t.expectEqual(fit, end);
            try t.expectEqual(base + k, @intFromPtr(report.groups[0].name.ptr));
            try t.expectEqual(base + k + 5, @intFromPtr(report.groups[1].name.ptr));
            try t.expectEqualStrings("AliceBob", buf[k..][0..8]);
            try t.expectEqualSlices(u32, &.{ 1, 2, 3 }, report.groups[0].scores);
            try t.expectEqual(base + start + 76, @intFromPtr(report.groups[1].scores.ptr));
            try t.expectEqual(count, report.groups[1].scores.len);
            try t.expectEqual(count + 3, report.groups[1].scores[count - 1]);
            for (buf[k + 8 .. start]) |b| try t.expectEqual(0xaa, b);
            try t.expectEqual(0xaa, buf[fit]);

            end = k;
            var tight = try Team.begin(buf[k..fit], 2, 3);
            _ = try tight.finish(count, &end);
            try t.expectEqual(fit, end);
        }
    }
}

test "one byte short on the last claim preserves the previous answer and permits reuse" {
    var buf: [192]u8 align(8) = undefined;
    var end: usize = 0;
    var first = try Team.begin(&buf, 2, 3);
    const earlier = try first.finish(2, &end);
    try t.expectEqual(92, end);
    // The next 92-byte payload needs another 4 bytes after its names.
    var second = try Team.begin(buf[end..187], 2, 3);
    try t.expectError(error.DestinationFull, second.finish(2, &end));
    try t.expectEqual(92, end);
    second = try Team.begin(buf[end..188], 2, 3);
    const later = try second.finish(2, &end);
    try t.expectEqual(188, end);
    try t.expectEqualDeep(earlier, later);
    try t.expectEqualStrings("Bob", earlier.groups[1].name);
    try t.expectEqualSlices(u32, &.{ 4, 5 }, earlier.groups[1].scores);
}

test "empty and zero-sized runs spend no padding, failed claims leave the cursor alone" {
    var buf: [8]u8 align(8) = undefined;
    var r = Runs{ .bytes = buf[1..] };
    try t.expectEqual(0, (try r.claim(u64, 0)).len);
    try t.expectEqual(37, (try r.claim(struct {}, 37)).len);
    try t.expectError(error.SizeOverflow, r.claim(u32, std.math.maxInt(usize)));
    try t.expectError(error.DestinationFull, r.claim(u64, 1));
    try t.expectEqual(0, r.used);
    try t.expectEqual(7, (try r.claim(u8, 7)).len);
}

test "equal payload totals can need different space when run order changes" {
    var buf: [16]u8 align(8) = undefined;
    var r = Runs{ .bytes = &buf };
    _ = try r.claim(u16, 1);
    _ = try r.claim(u64, 1);
    try t.expectEqual(16, r.used);
    r.used = 0;
    _ = try r.claim(u64, 1);
    _ = try r.claim(u16, 1);
    try t.expectEqual(10, r.used);
}

const exact = @import("exact.zig");
const sample =
    \\{"groups":[{"scores":[-0,4294967295],"n\u0061me":"A\u0000\ud83d\ude00"},{"name":"Z","scores":[]}]}
;

test "seven decoded bytes, two rows and two scores, one exact request" {
    inline for (.{ .text_first, .text_last }) |order| {
        var input = sample.*;
        var target = t.FailingAllocator.init(t.allocator, .{ .fail_index = 1 });
        const a = target.allocator();
        const result = try exact.decode(&input, a, order);
        defer a.free(result.block);
        @memset(&input, 0xdd);
        const first = order == .text_first;
        const base = @intFromPtr(result.block.ptr);
        const groups = result.value.groups;
        try t.expectEqual(1, target.allocations);
        try t.expectEqual(if (first) 80 else 79, target.allocated_bytes);
        try t.expectEqual(base + (if (first) 8 else 0), @intFromPtr(groups.ptr));
        try t.expectEqual(base + (if (first) 0 else 72), @intFromPtr(groups[0].name.ptr));
        try t.expectEqualStrings("A\x00😀", groups[0].name);
        try t.expectEqualStrings("Z", groups[1].name);
        try t.expectEqualSlices(u32, &.{ 0, 4294967295 }, groups[0].scores);
        try t.expectEqual(0, groups[1].scores.len);
    }
}

test "a late invalid field never touches the target allocator" {
    var fail = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    const a = fail.allocator();
    const prefix =
        \\{"groups":[{"name":"Alice","scores":[1,2,3]},{"name":"Bob",
    ;
    inline for (.{ "4294967296", "-1", "1e1", "1.5", "true" }) |bad| {
        try t.expectError(error.BadScore, exact.decode(prefix ++ "\"scores\":[4," ++ bad ++ "]}]}", a, .text_last));
    }
    try t.expectError(error.Duplicate, exact.decode(prefix ++ "\"\\u006eame\":\"\"}]}", a, .text_last));
    try t.expectError(error.Missing, exact.decode(
        \\{"groups":[{"scores":[]}]}
    , a, .text_last));
    try t.expectError(error.SyntaxError, exact.decode(
        \\{"groups":[{"scores":[],"name":"\uD800"}]}
    , a, .text_last));
    try t.expectError(error.SyntaxError, exact.decode(sample ++ "!", a, .text_last));
    var too_many: [33]Group = undefined;
    @memset(&too_many, .{ .name = "", .scores = &.{} });
    var wire: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&wire);
    try fixtures.render(Report{ .groups = &too_many }, &w, .{});
    try t.expectError(error.PlanFull, exact.decode(w.buffered(), a, .text_last));
    const empty = try exact.decode("{\"groups\":[]}", a, .text_last);
    try t.expectEqual(0, empty.block.len);
    try t.expect(!fail.has_induced_failure);
    try t.expectError(error.OutOfMemory, exact.decode(sample, a, .text_last));
    try t.expect(fail.has_induced_failure);
}

test "seeded reports agree with both text placements and independently computed byte counts" {
    for (0..256) |seed| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const fixture = try fixtures.emit(Report, arena.allocator(), .{
            .seed = seed,
            .escapes = seed & 1 != 0,
            .unicode_escapes = seed & 2 != 0,
        });
        const groups = fixture.value.groups;
        var names: usize = 0;
        var native = groups.len * 32;
        for (groups) |g| {
            names += g.name.len;
            native += g.scores.len * 4;
        }
        inline for (.{ .text_first, .text_last }) |order| {
            var target = t.FailingAllocator.init(t.allocator, .{ .fail_index = 1 });
            const a = target.allocator();
            const result = try exact.decode(fixture.json, a, order);
            defer a.free(result.block);
            const first = order == .text_first;
            const before_rows = if (first) (names + 7) / 8 * 8 else 0;
            const expected = native + if (first) before_rows else names;
            try t.expectEqualDeep(fixture.value, result.value);
            try t.expectEqual(expected, result.block.len);
            try t.expectEqual(expected, target.allocated_bytes);
            try t.expectEqual(@intFromBool(expected != 0), target.allocations);
            const base = @intFromPtr(result.block.ptr);
            var name_pos = base + if (first) 0 else native;
            var score_pos = base + before_rows + groups.len * 32;
            for (result.value.groups, 0..) |*g, i| {
                try t.expectEqual(base + before_rows + i * 32, @intFromPtr(g));
                try t.expectEqual(name_pos, @intFromPtr(g.name.ptr));
                if (g.scores.len > 0) try t.expectEqual(score_pos, @intFromPtr(g.scores.ptr));
                name_pos += g.name.len;
                score_pos += 4 * g.scores.len;
            }
        }
    }
}

test "one text block versus each name immediately before its scores" {
    // Keep the same two adjacent rows. Split 8 name bytes as 5 + 3.
    var buf: [96]u8 align(8) = undefined;
    var r = Runs{ .bytes = &buf };
    const rows = try r.claim(Group, 2);
    const alice = try r.claim(u8, 5);
    @memcpy(alice, "Alice");
    const a = try r.claim(u32, 3);
    @memcpy(a, &[_]u32{ 1, 2, 3 });
    rows[0] = .{ .name = alice, .scores = a };
    const bob = try r.claim(u8, 3);
    @memcpy(bob, "Bob");
    const b = try r.claim(u32, 2);
    @memcpy(b, &[_]u32{ 4, 5 });
    rows[1] = .{ .name = bob, .scores = b };
    try t.expectEqual(96, r.used); // 3 bytes before Alice's scores, 1 before Bob's.

    var packed_names: [92]u8 align(8) = undefined;
    var team = try Team.begin(&packed_names, 2, 3);
    var used: usize = 0;
    const together = try team.finish(2, &used);
    try t.expectEqual(92, used);
    try t.expectEqualDeep(Report{ .groups = rows }, together);
}
