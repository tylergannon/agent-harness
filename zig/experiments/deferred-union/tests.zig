const std = @import("std");
const t = std.testing;
const f = @import("fixtures");
const r = @import("reader.zig");
const Text = []const u8;
const Body = struct { message: Text };
const Note = union(enum) { info: Body, warning: Body };
const Children = struct { children: []const Note };
const Outer = union(enum) { a: Children, b: Children, report: Children };

const Example = struct {
    work: r.Work = .{ .allocator = t.allocator },
    tr: r.Trace = .{},
    tail: [16384]u8 align(8) = undefined,
    written: usize = 0,

    fn run(e: *Example, comptime T: type, input: Text) !T {
        e.work.reset();
        e.tr = .{};
        var call = r.Call{ .tail = &e.tail, .work = &e.work, .tr = &e.tr };
        var c = r.Cursor{ .input = input };
        try call.capture(T, &c);
        try c.finish();
        try call.seal();
        e.written = call.written;
        try t.expectEqual(0, e.tr.numbers);
        try t.expectEqual(0, e.tr.enums);
        try t.expectEqual(0, e.tr.claims);
        var result: T = undefined;
        c.at = 0;
        try call.fill(T, &c, &result, .replay);
        try c.finish();
        try call.finish();
        try t.expectEqual(e.tr.writes, e.tr.bindings);
        return result;
    }
};

test "three nested reservations, seven cells grow to hold eight, seal five" {
    const json =
        \\{"children":[{"message":"hello","type":"warning"}],"type":"report"}
    ;
    var cells: [8]usize = undefined;
    var log: r.Work.Log = .{};
    var e = Example{};
    defer e.work.deinit();
    e.work.fixed = cells[0..7];
    try t.expectError(error.PlanFull, e.run(Outer, json));
    try t.expectEqual(0, e.tr.writes);
    for ([_]bool{ true, false }) |fixed| {
        e.work.fixed = if (fixed) &cells else null;
        if (!fixed) try e.work.list.resize(t.allocator, 7);
        log.len = 0;
        e.work.observer = &log;
        const got = try e.run(Outer, json);
        try t.expectEqualStrings("hello", got.report.children[0].warning.message);
        try t.expectEqual(@intFromPtr(&e.tail), @intFromPtr(got.report.children[0].warning.message.ptr));
        try t.expectEqual(0, e.tr.probes);
        try t.expectEqual(@intFromBool(!fixed), e.work.growths);
        try t.expectEqual(8, e.work.peak);
        const prefixes = [_][]const usize{ &.{0}, &.{ 0, 0 }, &.{ 0, 0, 0 }, &.{ 0, 0, 0, 7, 5 }, &.{ 0, 0, 1, 7, 5 }, &.{ 0, 1, 1, 7, 5 }, &.{ 2, 1, 1, 7, 5 } };
        const pending = [_][]const usize{ &.{0}, &.{ 1, 0 }, &.{ 2, 1, 0 }, &.{ 2, 1, 0 }, &.{ 1, 0 }, &.{0}, &.{} };
        try t.expectEqual(prefixes.len, log.len);
        for (prefixes, pending, 0..) |facts, stack, i| {
            const event = log.events[i];
            try t.expectEqualSlices(usize, facts, event.prefix[0..event.n]);
            try t.expectEqualSlices(usize, stack, event.indices[0..event.depth]);
            try t.expectEqual(@as(usize, if (i < 3) 0 else 5), event.text_end);
        }
    }
}

test "middle tag patches immediately before another list, then sibling" {
    const P = struct { title: Text, scores: []const u16 };
    const Event = union(enum) { old: P, new: P };
    const Pair = struct { event: Event, tail: Text };
    var log: r.Work.Log = .{};
    var e = Example{};
    defer e.work.deinit();
    e.work.observer = &log;
    const got = try e.run(Pair,
        \\{"event":{"title":"Q","t\u0079pe":"n\u0065w","scores":[3,4]},"tail":"Z"}
    );
    try t.expectEqualSlices(usize, &.{ 1, 3, 1, 2, 3, 1 }, e.work.facts());
    try t.expectEqual(.patch, log.events[2].event);
    try t.expectEqual(0, log.events[2].depth);
    try t.expectEqual(.open, log.events[3].event);
    try t.expectEqual(3, log.events[3].slot);
    try t.expectEqualStrings("Z", got.tail);
    try t.expectEqual(@intFromPtr(got.event.new.title.ptr) + 1, @intFromPtr(got.tail.ptr));
    try t.expectEqualSlices(u16, &.{ 3, 4 }, got.event.new.scores);
    try t.expectEqual(0, e.tr.probes);
}

test "count before tag, convert once to the selected numeric type" {
    const Numeric = union(enum) { integers: struct { values: []const u64 }, floats: struct { values: []const f64 } };
    try t.expectEqual(.skip_strings, comptime r.route(Numeric));
    var e = Example{};
    defer e.work.deinit();
    var log: r.Work.Log = .{};
    e.work.observer = &log;
    const prefix = "{\"values\":[9007199254740993,-0";
    const a = try e.run(Numeric, prefix ++ "],\"type\":\"integers\"}");
    try t.expectEqualSlices(u64, &.{ 9007199254740993, 0 }, a.integers.values);
    try t.expectEqualSlices(usize, &.{ 0, 2 }, e.work.facts());
    try t.expectEqual(2, e.tr.numbers);
    try t.expectEqual(0, e.tr.probes);
    log.len = 0;
    const b = try e.run(Numeric, prefix ++ ",1e0],\"type\":\"floats\"}");
    try t.expectEqual(9007199254740992.0, b.floats.values[0]);
    try t.expect(std.math.signbit(b.floats.values[1]));
    try t.expectEqual(1.0, b.floats.values[2]);
    try t.expectEqualSlices(usize, &.{ 1, 3 }, e.work.facts());
    try t.expectEqual(3, e.tr.numbers);
    try t.expectEqual(0, e.tr.probes);
    try t.expectEqual(0, e.written);
    try t.expectEqualSlices(usize, &.{ 0, 3 }, log.events[2].prefix[0..2]);
    try t.expectEqual(1, log.events[2].depth);
    try t.expectEqual(0, log.events[3].depth);
    try t.expectError(error.InvalidCharacter, e.run(Numeric, prefix ++ ",1e0],\"type\":\"integers\"}"));
}

const Kind = enum { @"12", @"34" };
const Labels = struct { payload: []const Text };
const Evidence = union(enum) { labels: Labels, codes: struct { payload: []const Kind } };
const Envelope = struct { evidence: Evidence, next: Text };

test "first quoted item requires a decision for immediate delivery, only late evidence probes" {
    try t.expectEqual(.lookup, comptime r.route(Evidence));
    var e = Example{};
    defer e.work.deinit();
    const payload = "\"payload\":[\"12\",\"34\"]";
    inline for (.{ "labels", "codes" }) |name| {
        const labels = comptime std.mem.eql(u8, name, "labels");
        const tag = "\"type\":\"" ++ name ++ "\"";
        inline for (.{ true, false }) |early| {
            const object = "{" ++ (if (early) tag ++ "," ++ payload else payload ++ "," ++ tag) ++ "}";
            const head = "{\"evidence\":";
            const value = try e.run(Envelope, head ++ object ++ ",\"next\":\"Z\"}");
            try t.expectEqual(@intFromBool(!early), e.tr.probes);
            if (!early) try t.expectEqual(r.Range{ .start = head.len, .end = head.len + object.len }, e.tr.last_probe.?);
            try t.expectEqualStrings("Z", value.next);
            try t.expectEqualStrings(if (labels) "1234Z" else "Z", e.tail[0..e.written]);
            if (labels) {
                try t.expectEqualSlices(usize, &.{ 0, 2, 4, 2, 4, 2, 3, 1 }, e.work.facts());
                try t.expectEqualStrings("34", value.evidence.labels.payload[1]);
                try t.expectEqual(0, e.tr.enums);
            } else {
                try t.expectEqualSlices(usize, &.{ 1, 2, 3, 1 }, e.work.facts());
                try t.expectEqualSlices(Kind, &.{ .@"12", .@"34" }, value.evidence.codes.payload);
                try t.expectEqual(2, e.tr.enums);
            }
        }
    }
}

test "only a single valid tag at this depth can supply an ordinal" {
    const Event = union(enum) { point: struct { x: u32 }, message: struct { body: Text } };
    var e = Example{};
    defer e.work.deinit();
    try t.expectError(error.MissingTag, e.run(Event,
        \\{"x":1}
    ));
    try t.expectError(error.UnknownField, e.run(Event,
        \\{"x":1,"type":"message"}
    ));
    try t.expectError(error.UnknownTag, e.run(Event,
        \\{"x":1,"type":"other"}
    ));
    try t.expectError(error.ExpectedString, e.run(Event,
        \\{"type":1,"x":1}
    ));
    try t.expectError(error.Duplicate, e.run(Evidence,
        \\{"payload":[],"type":"codes","t\u0079pe":"labels"}
    ));
    try t.expectError(error.MissingTag, e.run(Evidence,
        \\{"payload":[{"type":"labels"},"\"type\":\"labels\""]}
    ));
}

test "ordinary nested Result payloads share a capture loop across shuffled JSON" {
    const Result = f.types.Result;
    try t.expectEqual(.copy_strings, comptime r.route(Result));
    var e = Example{};
    defer e.work.deinit();
    var late_message = false;
    var seen: [4]bool = @splat(false);
    for (0..160) |seed| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const value = try f.generate(Result, arena.allocator(), .{ .seed = seed, .max_array_length = 3, .escapes = true });
        var writer = std.Io.Writer.Allocating.init(arena.allocator());
        try f.render(value, &writer.writer, .{ .seed = seed + 363, .unicode_escapes = seed % 2 == 0 });
        var log: r.Work.Log = .{};
        const small = value == .message;
        e.work.observer = if (small) &log else null;
        const result = try e.run(Result, writer.written());
        try t.expectEqual(0, e.tr.probes);
        const k = @backingInt(std.meta.activeTag(value));
        seen[k] = true;
        try t.expectEqual(k, e.work.facts()[0]);
        if (small and log.events[0].event == .open) late_message = true;
        @memset(writer.written(), 0xa5);
        @memset(e.work.list.items, 0xcc);
        try t.expectEqualDeep(value, result);
    }
    for (seen) |hit| try t.expect(hit);
    try t.expect(late_message);
    // Unequal lists, nonempty siblings and escaped text with the tag last.
    e.work.observer = null;
    const result = try e.run(Result,
        \\{"employees":[{"name":"A","scores":[-0,1e0],"aliases":["\u0042","C"],"permissions":[5]}],"type":"department"}
    );
    try t.expectEqualSlices(usize, &.{ 3, 1, 3, 1, 2, 2, 8, 1, 3, 1, 1 }, e.work.facts());
    try t.expectEqualStrings("ABC", e.tail[0..e.written]);
    try t.expectEqualStrings("B", result.department.employees[0].aliases[0]);
    try t.expectEqual(0, e.tr.probes);
}

// Only the leaf changes. Every conclusion below is computed from the types.
fn Hierarchy(comptime Leaf: type) type {
    return struct {
        const Employee = struct { name: Text, extra: Leaf };
        const Department = struct { employees: []const Employee };
        const Result = union(enum) { articles: f.types.Publication, department: Department };
    };
}

test "leaf changes propagate up to a parent that can handle them locally" {
    const State = enum { open, done };
    const A = Hierarchy(Text);
    const B = Hierarchy(State);
    inline for (.{ u32, bool, Text, ?Text, []const u16, [2]u32 }) |Leaf| {
        const H = Hierarchy(Leaf);
        try t.expect(comptime r.capabilities(H.Employee).uniform());
        try t.expect(comptime r.capabilities(H.Department).uniform());
        try t.expectEqual(.copy_strings, comptime r.route(H.Result));
    }
    try t.expect(!comptime r.capabilities(B.Employee).uniform());
    try t.expect(!comptime r.capabilities(B.Department).uniform());
    try t.expectEqual(.lookup, comptime r.route(B.Result));
    try t.expect(comptime r.capabilities(f.types.Publication).uniform());
    const start = "{\"employees\":[{\"name\":\"X\",\"extra\":";
    const end = "}],\"type\":\"department\"}";
    var e = Example{};
    defer e.work.deinit();
    const a = try e.run(A.Result, start ++ "\"open\"" ++ end);
    try t.expectEqualStrings("open", a.department.employees[0].extra);
    try t.expectEqualStrings("Xopen", e.tail[0..e.written]);
    try t.expectEqual(0, e.tr.probes);
    const b = try e.run(B.Result, start ++ "\"open\"" ++ end);
    try t.expectEqual(.open, b.department.employees[0].extra);
    try t.expectEqualStrings("X", e.tail[0..e.written]);
    try t.expectEqual(1, e.tr.probes);
    const nullable = try e.run(Hierarchy(?Text).Result, start ++ "null" ++ end);
    try t.expectEqual(null, nullable.department.employees[0].extra);
    try t.expectEqual(0, e.tr.probes);
    const Fixed = Hierarchy([2]u32).Result;
    const fixed = try e.run(Fixed, start ++ "[5,6]" ++ end);
    try t.expectEqual([2]u32{ 5, 6 }, fixed.department.employees[0].extra);
    try t.expectEqualSlices(usize, &.{ 1, 1, 3, 1, 2 }, e.work.facts());
    try t.expectEqual(0, e.tr.probes);
    try t.expectError(error.Arity, e.run(Fixed, start ++ "[5]" ++ end));
    const Nested = Hierarchy(Note).Result;
    try t.expectEqual(.lookup, comptime r.route(Nested));
    const nested = try e.run(Nested, start ++ "{\"message\":\"foo\",\"type\":\"info\"}" ++ end);
    try t.expectEqualStrings("foo", nested.department.employees[0].extra.info.message);
    try t.expectEqual(1, e.tr.probes);
    // A shared outer payload delegates even when a child requires a local lookup.
    const Wrapped = union(enum) { a: Envelope, b: Envelope };
    try t.expectEqual(.shared, comptime r.route(Wrapped));
    const head = "{\"evidence\":";
    const evidence = "{\"payload\":[\"12\"],\"type\":\"codes\"}";
    const wrapper = try e.run(Wrapped, head ++ evidence ++ ",\"next\":\"Z\",\"type\":\"b\"}");
    try t.expectEqual(1, e.tr.probes);
    try t.expectEqual(r.Range{ .start = head.len, .end = head.len + evidence.len }, e.tr.last_probe.?);
    try t.expectEqualStrings("Z", wrapper.b.next);
    try t.expectEqualSlices(usize, &.{ 1, 1, 1, 3, 1 }, e.work.facts());
}

test "enum-only quoted payloads and different fixed records can wait" {
    const Event = union(enum) { codes: struct { items: []const Kind }, other: struct { x: bool, y: u32 } };
    var e = Example{};
    defer e.work.deinit();
    const codes = try e.run(Event,
        \\{"items":["12","34"],"type":"codes"}
    );
    try t.expectEqual(Kind.@"34", codes.codes.items[1]);
    try t.expectEqual(0, e.tr.probes);
    try t.expectEqual(0, e.written);
    const record = try e.run(Event,
        \\{"x":true,"y":2,"type":"other"}
    );
    try t.expect(record.other.x);
    try t.expectEqual(2, record.other.y);
    try t.expectEqualSlices(usize, &.{1}, e.work.facts());
    try t.expectEqual(0, e.tr.probes);
}

test "a first tag needs one ordinal and no pending index" {
    var cells: [1]usize = undefined;
    var e = Example{};
    defer e.work.deinit();
    e.work.fixed = &cells;
    const got = try e.run(f.types.Result,
        \\{"type":"stop"}
    );
    try t.expect(got == .stop);
    try t.expectEqual(1, e.work.peak);
    try t.expectEqualSlices(usize, &.{0}, e.work.facts());
}
