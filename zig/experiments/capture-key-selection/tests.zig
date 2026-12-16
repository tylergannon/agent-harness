//! Capture on complete, valid fixture documents. No intermediate event list.
const std = @import("std");
const f = @import("fixtures");
const t = std.testing;
const Text = []const u8;
const Scanner = std.json.Scanner;

// On this subset only an enum makes retaining all quoted values unsafe.
// All arrays here are variable lists. Reject unsupported shapes at compile time.
fn plain(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .bool, .int, .float => true,
        .@"enum" => false,
        .optional => |o| plain(o.child),
        .pointer => |p| if (p.size == .slice) plain(p.child) else @compileError("expected slice"),
        .@"struct" => |s| blk: {
            for (s.field_types) |C| if (!plain(C)) break :blk false;
            break :blk true;
        },
        else => @compileError(@typeName(T)),
    };
}

fn underlying(comptime T: type) type {
    return if (@typeInfo(T) == .optional) @typeInfo(T).optional.child else T;
}

fn hasText(comptime T: type) bool {
    for (@typeInfo(T).@"struct".field_types) |C| if (underlying(C) == Text) return true;
    return false;
}

const Effect = struct {
    offset: usize,
    value: union(enum) { count: usize, text: struct { quoted: usize, decoded: usize } },
};

const Log = struct {
    effects: [256]Effect = undefined,
    n: usize = 0,
    text: [2048]u8 = undefined,
    end: usize = 0,
    keys: usize = 0,
    comparisons: usize = 0,

    fn reserve(l: *Log) !*Effect {
        if (l.n == l.effects.len) return error.Full;
        defer l.n += 1;
        return &l.effects[l.n];
    }
};

fn string(s: *Scanner, dest: []u8) !Text {
    var w = std.Io.Writer.fixed(dest);
    while (true) switch (try s.next()) {
        .partial_string => |b| try w.writeAll(b),
        inline .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4 => |b| try w.writeAll(&b),
        .string => |b| {
            try w.writeAll(b);
            return w.buffered();
        },
        else => return error.ExpectedString,
    };
}

const Mode = enum { full, reduced };
// void means that the source opening alone determines every remaining effect.
fn visit(comptime T: type, comptime mode: Mode, s: *Scanner, l: *Log) anyerror!void {
    const kind = try s.peekNextTokenType();
    if (kind == .null) return s.skipValue();
    if (comptime T != void and mode == .reduced and plain(T)) return visit(void, mode, s, l);
    if (@typeInfo(T) == .optional) return visit(@typeInfo(T).optional.child, mode, s, l);
    const start = s.cursor;
    if (T == void or @typeInfo(T) == .@"struct") {
        if (kind == .object_begin) {
            _ = try s.next();
            members: while (try s.peekNextTokenType() != .object_end) {
                const key_start = s.cursor;
                try s.skipValue();
                const raw = s.input[key_start..s.cursor];
                if (T != void) {
                    const schema = @typeInfo(T).@"struct";
                    const token = try s.peekNextTokenType();
                    if (mode == .reduced) switch (token) {
                        .number, .true, .false, .null => {
                            try s.skipValue();
                            continue :members;
                        },
                        .string => if (comptime !hasText(T)) {
                            try s.skipValue(); // only enum names can be quoted here
                            continue :members;
                        },
                        else => {},
                    };
                    var buf: [64]u8 = undefined;
                    var key: ?Text = null;
                    inline for (schema.field_names, schema.field_types) |name, C| candidate: {
                        if (comptime mode == .reduced and plain(C)) continue;
                        if (mode == .reduced) switch (@typeInfo(underlying(C))) {
                            .@"enum" => if (token != .string) break :candidate,
                            .pointer => if (token != .array_begin) break :candidate,
                            .@"struct" => if (token != .object_begin) break :candidate,
                            else => {},
                        };
                        if (key == null) {
                            var ks = Scanner.initCompleteInput(t.failing_allocator, raw);
                            defer ks.deinit();
                            key = try string(&ks, &buf);
                            l.keys += 1;
                        }
                        l.comparisons += 1;
                        if (std.mem.eql(u8, name, key.?)) {
                            try visit(C, mode, s, l);
                            continue :members;
                        }
                    }
                    if (mode == .full) return error.UnknownKey;
                }
                try visit(void, mode, s, l);
            }
            _ = try s.next();
            return;
        }
    }
    if (T == void or (@typeInfo(T) == .pointer and T != Text)) {
        if (kind == .array_begin) {
            const slot = try l.reserve();
            _ = try s.next();
            var count: usize = 0;
            while (try s.peekNextTokenType() != .array_end) : (count += 1)
                try visit(if (T == void) void else @typeInfo(T).pointer.child, mode, s, l);
            _ = try s.next();
            slot.* = .{ .offset = start, .value = .{ .count = count } };
            return;
        }
    }
    if ((T == void or T == Text) and kind == .string) {
        const body = try string(s, l.text[l.end..]);
        (try l.reserve()).* = .{ .offset = start, .value = .{ .text = .{ .quoted = s.cursor - start, .decoded = body.len } } };
        l.end += body.len;
        return;
    }
    try s.skipValue();
}

fn capture(comptime T: type, comptime mode: Mode, json: Text) !Log {
    var s = Scanner.initCompleteInput(t.allocator, json);
    defer s.deinit();
    var log: Log = .{};
    try visit(T, mode, &s, &log);
    try t.expect(try s.next() == .end_of_document);
    return log;
}

const State = enum { open, done };
const Ticket = struct { title: Text, detail: Text, status: State, revision: u32 };

test "real JSON, reordered fields and escaped keys agree with full lookup" {
    inline for (.{ f.types.Person, f.types.Employee, f.types.Company, f.types.Committee, Ticket }) |T| {
        for (0..64) |seed| {
            var arena = std.heap.ArenaAllocator.init(t.allocator);
            defer arena.deinit();
            const doc = try f.emit(T, arena.allocator(), .{ .seed = seed, .escapes = seed & 1 != 0, .unicode_escapes = seed & 2 != 0, .max_array_length = 4 });
            const ref = try capture(T, .full, doc.json);
            const got = try capture(T, .reduced, doc.json);
            try t.expect(ref.keys > 0);
            try t.expectEqualDeep(ref.effects[0..ref.n], got.effects[0..got.n]);
            try t.expectEqualStrings(ref.text[0..ref.end], got.text[0..got.end]);
            try t.expectEqual(@as(usize, if (T == Ticket) 3 else 0), got.keys);
            try t.expectEqual(got.keys, got.comparisons);
        }
    }
}

test "skipping all key decisions would retain the enum too" {
    const json =
        \\{"st\u0061tus":"open","title":"done","detail":"\u0061","revision":1}
    ;
    const got = try capture(Ticket, .reduced, json);
    try t.expectEqualStrings("donea", got.text[0..got.end]);
    try t.expectEqual(2, got.n);
    try t.expectEqual(8, got.effects[1].value.text.quoted);
    const blind = try capture(void, .reduced, json);
    try t.expectEqualStrings("opendonea", blind.text[0..blind.end]);
}

fn demonstrate(comptime T: type, input: Text, comparisons: usize, text: Text) !void {
    const full = try capture(T, .full, input);
    const got = try capture(T, .reduced, input);
    try t.expectEqualDeep(full.effects[0..full.n], got.effects[0..got.n]);
    try t.expectEqualStrings(text, got.text[0..got.end]);
    try t.expectEqualStrings(full.text[0..full.end], got.text[0..got.end]);
    try t.expectEqual(comparisons, got.comparisons);
}

test "only compare names for values needing different actions" {
    const Mixed = struct { revision: i32, active: bool, status: ?State, title: Text };
    try demonstrate(Mixed,
        \\{"revision":2,"active":false,"status":null,"title":"done"}
    , 1, "done");
    try demonstrate(Mixed,
        \\{"active":true,"st\u0061tus":"done","title":"open","revision":2}
    , 2, "open");
    try demonstrate(struct { status: ?State, labels: []const Text },
        \\{"status":"done","labels":["A","B"]}
    , 0, "AB");
    try demonstrate(struct { states: []const State, names: []const Text, other: []const Text, ok: bool },
        \\{"names":["A","B"],"states":["open","done"],"ok":true,"other":["C"]}
    , 3, "ABC");
    try demonstrate(struct { n: u32, ok: bool },
        \\{"n":3,"ok":false}
    , 0, "");
}
