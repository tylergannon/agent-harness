//! A two-pass reader for one declaration. The scanner owns only its nesting
//! stack. The five cells are the entire ordered handoff between passes.
const std = @import("std");
const t = std.testing;
const strings = @import("strings.zig");
const Scanner = std.json.Scanner;
const Text = []const u8;
const Finding = struct { line: u32, message: Text };
const NoteBody = struct { message: Text };
const Note = union(enum) { info: NoteBody, warning: NoteBody };
const Code = enum { @"12", @"34", @"56" };
const Evidence = union(enum) {
    labels: struct { payload: []const Text },
    codes: struct { payload: []const Code },
};
const Report = struct {
    title: Text,
    revision: u32,
    findings: []const Finding,
    recommendations: []const Finding,
    note: Note,
    evidence: Evidence,
};
const Storage = @import("layout.zig").Layout(Report);
const Plan = struct {
    cells: [5]usize = undefined,
    budget: Storage.Budget = .{},
};

fn name(s: *Scanner, comptime E: type) !E {
    var buf: [32]u8 = undefined;
    const len = try strings.read(s, &buf);
    return std.meta.stringToEnum(E, buf[0..len]) orelse error.UnknownName;
}

// Every field in these fixtures is required. The scanner handles delimiters.
fn Object(comptime Keys: type) type {
    return struct {
        seen: usize = 0,
        fn begin(s: *Scanner) !@This() {
            if (try s.next() != .object_begin) return error.ExpectedObject;
            return .{};
        }
        fn next(self: *@This(), s: *Scanner) !?Keys {
            if (try s.peekNextTokenType() == .object_end) {
                _ = try s.next();
                if (@popCount(self.seen) != @typeInfo(Keys).@"enum".field_names.len) return error.Missing;
                return null;
            }
            const key = try name(s, Keys);
            const bit = @as(usize, 1) << @backingInt(key);
            if (self.seen & bit != 0) return error.Duplicate;
            self.seen |= bit;
            return key;
        }
    };
}

const Walk = struct {
    s: *Scanner,
    plan: *Plan,
    layout: ?*Storage,
    pos: usize = 0,

    fn slot(w: *Walk) !*usize {
        if (w.pos == w.plan.cells.len) return error.Inconsistent;
        w.pos += 1;
        return &w.plan.cells[w.pos - 1];
    }

    fn retained(w: *Walk) !Text {
        if (w.layout) |l| return strings.take(w.s, &l.text);
        const n = try strings.read(w.s, null);
        w.plan.budget.text = try std.math.add(usize, w.plan.budget.text, n);
        return "";
    }

    fn number(w: *Walk) !u32 {
        const token = try w.s.next();
        if (token != .number) return error.ExpectedNumber;
        return if (w.layout != null) try std.fmt.parseUnsigned(u32, token.number, 10) else 0;
    }

    fn findings(w: *Walk) ![]const Finding {
        if (try w.s.next() != .array_begin) return error.ExpectedList;
        const count = try w.slot();
        const run = if (w.layout) |l| try l.claim(Finding, count.*) else null;
        var n: usize = 0;
        while (try w.s.peekNextTokenType() != .array_end) : (n += 1) {
            var fields = try Object(enum { line, message }).begin(w.s);
            if (run) |rows| if (n >= rows.len) return error.Inconsistent;
            while (try fields.next(w.s)) |key| switch (key) {
                .line => {
                    const line = try w.number();
                    if (run) |rows| rows[n].line = line;
                },
                .message => {
                    const message = try w.retained();
                    if (run) |rows| rows[n].message = message;
                },
            };
        }
        _ = try w.s.next();
        if (run) |rows| {
            if (n != rows.len) return error.Inconsistent;
            return rows;
        }
        count.* = n;
        try w.plan.budget.count(Finding, n);
        return &.{};
    }

    fn note(w: *Walk) !Note {
        const ordinal = try w.slot();
        var fields = try Object(enum { message, type }).begin(w.s);
        var tag: std.meta.Tag(Note) = undefined;
        var body: NoteBody = undefined;
        while (try fields.next(w.s)) |key| switch (key) {
            .message => body.message = try w.retained(),
            .type => tag = try name(w.s, std.meta.Tag(Note)),
        };
        if (w.layout == null) ordinal.* = @backingInt(tag);
        if (ordinal.* != @backingInt(tag)) return error.Inconsistent;
        return switch (tag) {
            .info => .{ .info = body },
            .warning => .{ .warning = body },
        };
    }

    fn evidence(w: *Walk, result: *Evidence) !void {
        const ordinal = try w.slot();
        var fields = try Object(enum { type, payload }).begin(w.s);
        var tag: std.meta.Tag(Evidence) = undefined;
        var candidates: usize = 0;
        var n: usize = 0;
        while (try fields.next(w.s)) |key| switch (key) {
            .type => tag = try name(w.s, std.meta.Tag(Evidence)),
            .payload => {
                if (try w.s.next() != .array_begin) return error.ExpectedList;
                const count = try w.slot();
                if (w.layout) |l| {
                    // The actual discriminator may still be ahead of us.
                    switch (ordinal.*) {
                        0 => {
                            const labels = try l.claim(Text, count.*);
                            for (labels) |*label| label.* = try w.retained();
                            result.* = .{ .labels = .{ .payload = labels } };
                        },
                        1 => {
                            const codes = try l.claim(Code, count.*);
                            for (codes) |*code| code.* = try name(w.s, Code);
                            result.* = .{ .codes = .{ .payload = codes } };
                        },
                        else => return error.Inconsistent,
                    }
                } else {
                    // Both alternatives contain strings. Hold only a subtotal
                    // until the tag tells us whether these bytes will survive.
                    while (try w.s.peekNextTokenType() != .array_end) : (n += 1) {
                        candidates = try std.math.add(usize, candidates, try strings.read(w.s, null));
                    }
                    count.* = n;
                }
                if (try w.s.next() != .array_end) return error.ExpectedEnd;
            },
        };
        if (w.layout != null) {
            if (ordinal.* != @backingInt(tag)) return error.Inconsistent;
            return;
        }
        ordinal.* = @backingInt(tag);
        const b = &w.plan.budget;
        switch (tag) {
            .labels => {
                try b.count(Text, n);
                b.text = try std.math.add(usize, b.text, candidates);
            },
            .codes => try b.count(Code, n),
        }
    }

    fn root(w: *Walk, report: *Report) !void {
        var fields = try Object(enum { title, revision, findings, recommendations, note, evidence }).begin(w.s);
        while (try fields.next(w.s)) |key| switch (key) {
            .title => report.title = try w.retained(),
            .revision => report.revision = try w.number(),
            .findings => report.findings = try w.findings(),
            .recommendations => report.recommendations = try w.findings(),
            .note => report.note = try w.note(),
            .evidence => try w.evidence(&report.evidence),
        };
        if (try w.s.next() != .end_of_document or w.pos != w.plan.cells.len) return error.Inconsistent;
    }
};

const Scratch = struct {
    nesting: [1024]u8 = undefined,
    plan: Plan = .{},

    fn visit(self: *Scratch, input: Text, storage: ?*Storage, result: *Report) !void {
        var fba = std.heap.FixedBufferAllocator.init(&self.nesting);
        var scanner = Scanner.initCompleteInput(fba.allocator(), input);
        defer scanner.deinit();
        var walk = Walk{ .s = &scanner, .layout = storage, .plan = &self.plan };
        try walk.root(result);
    }

    /// All backing memory belongs to the caller. A failure during construction
    /// can leave the allocation outstanding. Only successful calls return T.
    fn decode(self: *Scratch, allocator: std.mem.Allocator, input: Text) !Report {
        self.plan = .{};
        var result: Report = undefined;
        try self.visit(input, null, &result);
        var layout = try self.plan.budget.allocate(allocator);
        try self.visit(input, &layout, &result);
        try layout.finish();
        return result;
    }
};

const labels_input =
    \\{"recommendations":[{"line":7,"message":"ab"}],"note":{"message":"\u0063d","type":"warning"},"evidence":{"payload":["12","34"],"type":"labels"},"findings":[{"message":"ef","line":8}],"title":"gh","revision":1}
;
const codes_input =
    \\{"recommendations":[{"line":7,"message":"ab"}],"note":{"message":"\u0063d","type":"warning"},"evidence":{"payload":["12","34"],"type":"codes"},"findings":[{"message":"ef","line":8}],"title":"gh","revision":1}
;

fn checkReport(r: Report, labels: bool) !void {
    try t.expectEqualStrings("gh", r.title);
    try t.expectEqual(1, r.revision);
    try t.expectEqualDeep(@as([]const Finding, &.{.{ .line = 7, .message = "ab" }}), r.recommendations);
    try t.expectEqualDeep(@as([]const Finding, &.{.{ .line = 8, .message = "ef" }}), r.findings);
    try t.expect(r.note == .warning);
    try t.expectEqualStrings("cd", r.note.warning.message);
    if (labels) {
        try t.expect(r.evidence == .labels);
        try t.expectEqualDeep(@as([]const Text, &.{ "12", "34" }), r.evidence.labels.payload);
    } else {
        try t.expect(r.evidence == .codes);
        try t.expectEqualSlices(Code, &.{ .@"12", .@"34" }, r.evidence.codes.payload);
    }
}

test "worked report consumes five facts and one exact allocation, including late evidence" {
    var scratch: Scratch = .{};
    for ([_]bool{ true, false }) |labels| {
        const input: Text = if (labels) labels_input else codes_input;
        const size: usize = if (labels) 92 else 58;
        var bytes: [92]u8 align(8) = undefined;
        var fba = std.heap.FixedBufferAllocator.init(bytes[0..size]);
        var counter = t.FailingAllocator.init(fba.allocator(), .{ .fail_index = 1, .resize_fail_index = 0 });
        const r = try scratch.decode(counter.allocator(), input);
        try checkReport(r, labels);
        try t.expectEqual(1, counter.allocations);
        try t.expectEqual(size, counter.allocated_bytes);
        try t.expectEqual(size, fba.end_index);
        try t.expectEqualSlices(usize, &.{ 1, 1, @intFromBool(!labels), 2, 1 }, &scratch.plan.cells);
        const base = @intFromPtr(&bytes);
        try t.expectEqual(base, @intFromPtr(r.recommendations.ptr));
        if (labels) {
            try t.expectEqual(base + 24, @intFromPtr(r.evidence.labels.payload.ptr));
            try t.expectEqual(base + 56, @intFromPtr(r.findings.ptr));
            try t.expectEqualStrings("abcd1234efgh", bytes[80..92]);
        } else {
            try t.expectEqual(base + 48, @intFromPtr(r.evidence.codes.payload.ptr));
            try t.expectEqual(base + 24, @intFromPtr(r.findings.ptr));
            try t.expectEqualStrings("abcdefgh", bytes[50..58]);
        }
        var short = std.heap.FixedBufferAllocator.init(bytes[0 .. size - 1]);
        try t.expectError(error.OutOfMemory, scratch.decode(short.allocator(), input));
    }
}

test "all 720 root orders, both tag positions independently, both meanings" {
    var scratch: Scratch = .{};
    var input: [256]u8 = undefined;
    var bytes: [92]u8 align(8) = undefined;
    for (0..720) |permutation| {
        var order = [_]usize{ 0, 1, 2, 3, 4, 5 };
        var k = permutation;
        for (0..order.len) |i| {
            const left = order.len - i;
            const j = i + k % left;
            if (i != j) std.mem.swap(usize, &order[i], &order[j]);
            k /= left;
        }
        for (0..8) |bits| {
            const labels = bits & 1 == 0;
            const tag: Text = if (labels) "\"type\":\"labels\"" else "\"type\":\"codes\"";
            const payload = "\"payload\":[\"12\",\"34\"]";
            var w = std.Io.Writer.fixed(&input);
            try w.writeByte('{');
            for (order, 0..) |field, i| {
                if (i != 0) try w.writeByte(',');
                switch (field) {
                    0 => try w.writeAll("\"recommendations\":[{\"line\":7,\"message\":\"ab\"}]"),
                    1 => try w.writeAll(if (bits & 2 == 0)
                        "\"note\":{\"message\":\"\\u0063d\",\"type\":\"warning\"}"
                    else
                        "\"note\":{\"type\":\"warning\",\"message\":\"\\u0063d\"}"),
                    2 => {
                        try w.writeAll("\"evidence\":{");
                        try w.writeAll(if (bits & 4 == 0) tag else payload);
                        try w.writeByte(',');
                        try w.writeAll(if (bits & 4 == 0) payload else tag);
                        try w.writeByte('}');
                    },
                    3 => try w.writeAll("\"findings\":[{\"message\":\"ef\",\"line\":8}]"),
                    4 => try w.writeAll("\"title\":\"gh\""),
                    5 => try w.writeAll("\"revision\":1"),
                    else => unreachable,
                }
            }
            try w.writeByte('}');
            var fba = std.heap.FixedBufferAllocator.init(&bytes);
            const r = try scratch.decode(fba.allocator(), w.buffered());
            try checkReport(r, labels);
            const base = @intFromPtr(&bytes);
            var row = base;
            var text = base + @as(usize, if (labels) 80 else 50);
            var cells: [5]usize = undefined;
            var pos: usize = 0;
            // Independent expectations from the fixture, in rendered order.
            for (order) |field| switch (field) {
                0, 3 => {
                    const list = if (field == 0) r.recommendations else r.findings;
                    try t.expectEqual(row, @intFromPtr(list.ptr));
                    try t.expectEqual(text, @intFromPtr(list[0].message.ptr));
                    row += 24;
                    text += 2;
                    cells[pos] = 1;
                    pos += 1;
                },
                1 => {
                    try t.expectEqual(text, @intFromPtr(r.note.warning.message.ptr));
                    text += 2;
                    cells[pos] = 1;
                    pos += 1;
                },
                2 => {
                    if (labels) {
                        try t.expectEqual(row, @intFromPtr(r.evidence.labels.payload.ptr));
                        row += 32;
                        for (r.evidence.labels.payload) |label| {
                            try t.expectEqual(text, @intFromPtr(label.ptr));
                            text += 2;
                        }
                    } else try t.expectEqual(base + 48, @intFromPtr(r.evidence.codes.payload.ptr));
                    cells[pos] = @intFromBool(!labels);
                    cells[pos + 1] = 2;
                    pos += 2;
                },
                4 => {
                    try t.expectEqual(text, @intFromPtr(r.title.ptr));
                    text += 2;
                },
                else => {},
            };
            try t.expectEqualSlices(usize, &cells, &scratch.plan.cells);
            try t.expectEqual(text - base, fba.end_index);
        }
    }
}

test "late failure consumes capacity, preserves earlier answers and permits reuse" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var counter = t.FailingAllocator.init(arena.allocator(), .{});
    var scratch: Scratch = .{};
    var input = labels_input.*;
    const first = try scratch.decode(counter.allocator(), &input);
    @memset(&input, 0xaa);
    var wrong = codes_input.*;
    @memcpy(wrong[122..124], "99");
    try t.expectError(error.UnknownName, scratch.decode(counter.allocator(), &wrong));
    try t.expectEqual(92 + 58, counter.allocated_bytes);
    // The final number fails after every native row and every string was written.
    const late = codes_input[0 .. codes_input.len - 2] ++ "4294967296}";
    try t.expectError(error.Overflow, scratch.decode(counter.allocator(), late));
    try t.expectEqual(92 + 58 + 58, counter.allocated_bytes);
    var fail = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    try t.expectError(error.OutOfMemory, scratch.decode(fail.allocator(), codes_input));
    const second = try scratch.decode(counter.allocator(), codes_input);
    @memset(std.mem.asBytes(&scratch), 0xcc);
    try checkReport(first, true);
    try checkReport(second, false);
    const encoded = try std.json.Stringify.valueAlloc(t.allocator, first, .{});
    defer t.allocator.free(encoded);
    try t.expect(std.mem.indexOf(u8, encoded, "\"payload\":[\"12\",\"34\"]") != null);
    try t.expect(std.mem.indexOf(u8, encoded, "\"message\":\"cd\"") != null);
}

test "external padding belongs to the allocator, not the result" {
    var bytes: [100]u8 align(8) = @splat(0xaa);
    var scratch: Scratch = .{};
    for (0..8) |residue| {
        const start: usize = if (residue == 0) 0 else 8;
        var fba = std.heap.FixedBufferAllocator.init(bytes[residue .. start + 92]);
        var counter = t.FailingAllocator.init(fba.allocator(), .{});
        const r = try scratch.decode(counter.allocator(), labels_input);
        try t.expectEqual(92, counter.allocated_bytes);
        try t.expectEqual(start - residue + 92, fba.end_index);
        try t.expectEqual(@intFromPtr(&bytes) + start, @intFromPtr(r.recommendations.ptr));
        try checkReport(r, true);
    }
}

test "empty runs and empty text need no result allocation" {
    const input =
        \\{"title":"","revision":0,"findings":[],"recommendations":[],
        \\ "note":{"type":"info","message":""},"evidence":{"payload":[],"type":"labels"}}
    ;
    var scratch: Scratch = .{};
    var fail = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    const r = try scratch.decode(fail.allocator(), input);
    try t.expect(!fail.has_induced_failure);
    try t.expectEqualSlices(usize, &.{ 0, 0, 0, 0, 0 }, &scratch.plan.cells);
    try t.expectEqual(0, r.title.len + r.note.info.message.len + r.evidence.labels.payload.len + r.findings.len + r.recommendations.len);
}

test "counts and byte totals follow actual unequal runs and escaped labels" {
    const input =
        \\{"title":"A","revision":10,"findings":[{"line":2,"message":"one"},{"line":3,"message":"two"}],
        \\ "recommendations":[],"note":{"message":"B","type":"info"},
        \\ "evidence":{"payload":["\u0031","99",""],"type":"labels"}}
    ;
    var scratch: Scratch = .{};
    var bytes: [107]u8 align(8) = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&bytes);
    const r = try scratch.decode(fba.allocator(), input);
    try t.expectEqualSlices(usize, &.{ 2, 0, 0, 0, 3 }, &scratch.plan.cells);
    try t.expectEqual(107, fba.end_index);
    try t.expectEqualStrings("AonetwoB199", bytes[96..]);
    try t.expectEqualStrings("two", r.findings[1].message);
    try t.expectEqualDeep(@as([]const Text, &.{ "1", "99", "" }), r.evidence.labels.payload);
}
