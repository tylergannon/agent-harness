//! zig test tests.zig
//! Compare first-pass effects on valid, hand-authored structural events.
//! Only individual quoted tokens need lexical decoding.
const std = @import("std");
const t = std.testing;
const Text = []const u8;
const Event = union(enum) {
    object,
    end_object,
    list,
    end_list,
    number,
    boolean,
    nil,
    key: Text,
    string: Text,
};
const Kind = std.meta.Tag(Event);

fn key(comptime body: Text) Event {
    return .{ .key = "\"" ++ body ++ "\"" };
}
fn str(comptime body: Text) Event {
    return .{ .string = "\"" ++ body ++ "\"" };
}

// A plain subtree retains every string value and counts every list.
// All such types share one traversal, even when their fields differ.
const Plain = struct {};
const SkipName = struct {};

fn action(comptime T: type) type {
    switch (@typeInfo(T)) {
        .bool, .int, .float => return Plain,
        .optional => |o| return action(o.child),
        .@"enum" => return SkipName,
        .pointer => |p| {
            if (p.size != .slice) @compileError("expected a slice");
            return if (p.child == u8 or action(p.child) == Plain) Plain else T;
        },
        .@"struct" => |s| {
            for (s.field_types) |Child| {
                if (action(Child) != Plain) return T;
            }
            return Plain;
        },
        else => @compileError("outside this experiment: " ++ @typeName(T)),
    }
}

// Null and scalar numbers/booleans never require a key. For the other
// openings, compare only fields whose action differs from the default.
fn opening(comptime T: type) Kind {
    return switch (@typeInfo(T)) {
        .optional => |o| opening(o.child),
        .@"enum" => .string,
        .pointer => |p| if (p.child == u8) .string else .list,
        .@"struct" => .object,
        .bool => .boolean,
        .int, .float => .number,
        else => @compileError("outside this experiment: " ++ @typeName(T)),
    };
}

fn defaultAction(comptime T: type, comptime kind: Kind) ?type {
    // Favor the shared traversal. Otherwise keep the first matching type
    // and distinguish other complex subtrees conservatively by type identity.
    var first: ?type = null;
    for (@typeInfo(T).@"struct".field_types) |Child| {
        if (opening(Child) != kind) continue;
        if (action(Child) == Plain) return Plain;
        if (first == null) first = action(Child);
    }
    return first;
}

fn decode(quoted: Text, dest: []u8) !Text {
    var scanner = std.json.Scanner.initCompleteInput(t.failing_allocator, quoted);
    defer scanner.deinit();
    var w = std.Io.Writer.fixed(dest);
    while (true) switch (try scanner.next()) {
        .partial_string => |bytes| try w.writeAll(bytes),
        inline .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4 => |bytes| try w.writeAll(&bytes),
        .string => |bytes| {
            try w.writeAll(bytes);
            return w.buffered();
        },
        else => return error.InvalidString,
    };
}

const Mode = enum { full, reduced };
const CaptureError = std.json.Scanner.NextError || std.Io.Writer.Error ||
    error{ InvalidString, UnknownKey, BadOpening };
const Capture = struct {
    events: []const Event,
    pos: usize = 0,
    facts: [64]usize = undefined,
    used: usize = 0,
    text: [256]u8 = undefined,
    written: usize = 0,
    // Observers only. Record which occurrences survived even for equal strings.
    retained: [32]usize = undefined,
    strings: usize = 0,
    decoded_keys: usize = 0,
    comparisons: [64]Text = undefined,
    checks: usize = 0,

    fn matches(c: *Capture, name: Text, comptime candidate: Text) bool {
        c.comparisons[c.checks] = candidate;
        c.checks += 1;
        return std.mem.eql(u8, name, candidate);
    }

    fn readKey(c: *Capture, raw: Text, buf: []u8) !Text {
        c.decoded_keys += 1;
        return decode(raw, buf);
    }

    fn retain(c: *Capture) !void {
        const raw = c.events[c.pos].string;
        const body = try decode(raw, c.text[c.written..]);
        c.facts[c.used..][0..2].* = .{ raw.len, body.len };
        c.used += 2;
        c.written += body.len;
        c.retained[c.strings] = c.pos;
        c.strings += 1;
        c.pos += 1;
    }

    // Only the reference resolves a field identity for every key. The reduced
    // path decodes a key lazily, once, if this opening has competing actions.
    fn member(c: *Capture, comptime T: type, comptime mode: Mode, raw: Text) CaptureError!void {
        const s = @typeInfo(T).@"struct";
        var buf: [64]u8 = undefined;
        if (mode == .full) {
            const name = try c.readKey(raw, &buf);
            inline for (s.field_names, s.field_types) |candidate, Child| {
                if (c.matches(name, candidate)) return c.walk(Child, .full);
            }
            return error.UnknownKey;
        }

        switch (c.events[c.pos]) {
            .nil, .number, .boolean => c.pos += 1,
            inline .string, .list, .object => |_, kind| {
                const fallback = (comptime defaultAction(T, kind)) orelse return error.BadOpening;
                var name: ?Text = null;
                inline for (s.field_names, s.field_types) |candidate, Child| {
                    if (comptime opening(Child) == kind and action(Child) != fallback) {
                        if (name == null) name = try c.readKey(raw, &buf);
                        if (c.matches(name.?, candidate)) return c.walk(action(Child), .reduced);
                    }
                }
                return c.walk(fallback, .reduced);
            },
            else => return error.BadOpening,
        }
    }

    fn walk(c: *Capture, comptime T: type, comptime mode: Mode) CaptureError!void {
        if (c.events[c.pos] == .nil) {
            c.pos += 1;
            return;
        }
        if (T == Plain) {
            switch (c.events[c.pos]) {
                .object => return c.record(Plain, mode),
                .list => return c.list(Plain, mode),
                .string => return c.retain(),
                .number, .boolean => c.pos += 1,
                else => return error.BadOpening,
            }
            return;
        }
        if (T == SkipName) {
            c.pos += 1;
            return;
        }
        switch (@typeInfo(T)) {
            .optional => |o| return c.walk(o.child, mode),
            .bool, .int, .float, .@"enum" => c.pos += 1,
            .@"struct" => return c.record(T, mode),
            .pointer => |p| {
                if (p.child == u8) return c.retain();
                return c.list(if (mode == .full) p.child else action(p.child), mode);
            },
            else => @compileError("unexpected fixture type"),
        }
    }

    fn record(c: *Capture, comptime T: type, comptime mode: Mode) !void {
        c.pos += 1;
        while (c.events[c.pos] != .end_object) {
            const raw = c.events[c.pos].key;
            c.pos += 1;
            if (T == Plain) try c.walk(Plain, mode) else try c.member(T, mode, raw);
        }
        c.pos += 1;
    }

    fn list(c: *Capture, comptime Child: type, comptime mode: Mode) !void {
        c.pos += 1;
        const slot = c.used;
        c.used += 1;
        var count: usize = 0;
        while (c.events[c.pos] != .end_list) : (count += 1) try c.walk(Child, mode);
        c.facts[slot] = count;
        c.pos += 1;
    }
};

fn run(comptime T: type, comptime mode: Mode, events: []const Event) !Capture {
    var c = Capture{ .events = events };
    try c.walk(if (mode == .full) T else action(T), mode);
    try t.expectEqual(events.len, c.pos);
    return c;
}

fn compare(comptime T: type, events: []const Event) !Capture {
    const ref = try run(T, .full, events);
    const got = try run(T, .reduced, events);
    var keys: usize = 0;
    for (events) |event| {
        if (event == .key) keys += 1;
    }
    try t.expectEqual(keys, ref.decoded_keys);
    try t.expectEqualSlices(usize, ref.facts[0..ref.used], got.facts[0..got.used]);
    try t.expectEqualStrings(ref.text[0..ref.written], got.text[0..got.written]);
    try t.expectEqualSlices(usize, ref.retained[0..ref.strings], got.retained[0..got.strings]);
    return got;
}

const Employee = struct { name: Text, scores: []const f64, active: bool };
const Product = struct { description: ?Text, price: u32 };
const Status = enum { open, done };

test "unrelated nested records share a traversal with zero key reads" {
    const Catalog = struct { staff: []const Employee, items: []const []const Product };
    try t.expect(action(Catalog) == Plain);
    const got = try compare(Catalog, &.{
        .object,
        key("items"),
        .list,
        .list,
        .end_list,
        .list,
        .object,
        key("price"),
        .number,
        key("description"),
        .nil,
        .end_object,
        .object,
        key("description"),
        str("A\\u0042"),
        key("price"),
        .number,
        .end_object,
        .end_list,
        .end_list,
        key("staff"),
        .list,
        .object,
        key("active"),
        .boolean,
        key("scores"),
        .list,
        .number,
        .number,
        .end_list,
        key("name"),
        str(""),
        .end_object,
        .end_list,
        .end_object,
    });
    try t.expectEqual(0, got.decoded_keys);
    try t.expectEqual(0, got.checks);
    try t.expectEqualStrings("AB", got.text[0..got.written]);
    try t.expectEqualSlices(usize, &.{ 2, 0, 2, 9, 2, 1, 2, 2, 0 }, got.facts[0..got.used]);
}

test "same values, opposite meanings: erasing the keys loses information" {
    const Answer = struct { status: Status, detail: Text };
    const a = [_]Event{ .object, key("status"), str("open"), key("detail"), str("done"), .end_object };
    const b = [_]Event{ .object, key("detail"), str("open"), key("status"), str("done"), .end_object };
    const first = try compare(Answer, &a);
    const second = try compare(Answer, &b);
    try t.expectEqualStrings("done", first.text[0..first.written]);
    try t.expectEqualStrings("open", second.text[0..second.written]);
    for ([_][]const Event{ &a, &b }) |events| {
        // Force the unsound shortcut on purpose.
        const blind = try run(Plain, .reduced, events);
        try t.expectEqual(0, blind.checks);
        try t.expectEqualStrings("opendone", blind.text[0..blind.written]);
    }
}

test "all 24 orders, literal and escaped status, nullable enum" {
    const Answer = struct { title: Text, detail: Text, status: ?Status, revision: u32 };
    for (0..24) |rank| {
        var order = [_]usize{ 0, 1, 2, 3 };
        var k = rank;
        for (0..order.len) |i| {
            const left = order.len - i;
            const j = i + k % left;
            std.mem.swap(usize, &order[i], &order[j]);
            k /= left;
        }
        for ([_]Event{ key("status"), key("st\\u0061tus") }) |status_key| {
            for ([_]Event{ str("open"), .nil }) |status| {
                const fields = [_][2]Event{
                    .{ key("title"), str("open") },
                    .{ key("detail"), str("done") },
                    .{ status_key, status },
                    .{ key("revision"), .number },
                };
                var events: [10]Event = undefined;
                events[0] = .object;
                for (order, 0..) |field, i| events[1 + i * 2 ..][0..2].* = fields[field];
                events[9] = .end_object;
                const got = try compare(Answer, &events);
                try t.expectEqual(@as(usize, if (status == .nil) 2 else 3), got.decoded_keys);
                try t.expectEqual(got.decoded_keys, got.checks);
                for (got.comparisons[0..got.checks]) |name| try t.expectEqualStrings("status", name);
                try t.expectEqualSlices(usize, &.{ 6, 4, 6, 4 }, got.facts[0..got.used]);
            }
        }
    }
}

test "only a list with different descendant effects needs a separate action" {
    const Report = struct { staff: []const Employee, items: []const Product, states: []const Status };
    const got = try compare(Report, &.{
        .object,
        key("items"),
        .list,
        .object,
        key("price"),
        .number,
        key("description"),
        str("done"),
        .end_object,
        .end_list,
        key("states"),
        .list,
        str("open"),
        str("done"),
        .end_list,
        key("staff"),
        .list,
        .object,
        key("name"),
        str("Ada"),
        key("scores"),
        .list,
        .end_list,
        key("active"),
        .boolean,
        .end_object,
        .end_list,
        .end_object,
    });
    try t.expectEqual(3, got.decoded_keys);
    try t.expectEqual(3, got.checks);
    for (got.comparisons[0..got.checks]) |name| try t.expectEqualStrings("states", name);
    try t.expectEqualStrings("doneAda", got.text[0..got.written]);
    try t.expectEqualSlices(usize, &.{ 1, 6, 4, 2, 1, 5, 3, 0 }, got.facts[0..got.used]);
}

test "disjoint opening tokens suffice even with an enum" {
    const Row = struct { status: Status, labels: []const Text };
    const got = try compare(Row, &.{
        .object, key("labels"), .list, str("done"), .end_list, key("status"), str("open"), .end_object,
    });
    try t.expectEqual(0, got.decoded_keys);
    try t.expectEqual(0, got.checks);
    try t.expectEqualStrings("done", got.text[0..got.written]);
}

test "identical object openings can require opposite child decisions" {
    const Pair = struct {
        left: struct { a: Text, b: Status },
        right: struct { a: Status, b: Text },
    };
    const payload = [_]Event{ .object, key("a"), str("open"), key("b"), str("done"), .end_object };
    const events = [_]Event{ .object, key("right") } ++ payload ++
        [_]Event{key("left")} ++ payload ++ [_]Event{.end_object};
    const got = try compare(Pair, &events);
    try t.expectEqualStrings("doneopen", got.text[0..got.written]);
    const expected = [_]Text{ "right", "a", "a", "right", "b", "b" };
    try t.expectEqual(expected.len, got.checks);
    for (expected, got.comparisons[0..got.checks]) |want, actual| try t.expectEqualStrings(want, actual);
}
