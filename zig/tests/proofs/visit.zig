//! Shared grammar with independently callable effects. The producer has no
//! typed destination. The consumer takes a supplied prefix and frozen text,
//! has no workspace and cannot invoke the producer.
const std = @import("std");
const Cursor = @import("../../src/cursor.zig");
const facts = @import("../../src/facts.zig");
const Shape = facts.Shape;
const node = @import("../../src/node.zig");
const key = @import("../../src/key.zig");
const diag = @import("../../src/diag.zig");
const common = @import("bounds.zig").common;
const s = @import("workspace.zig");
const text = @import("text.zig");
const Rows = @import("layout.zig").Rows;
const Error = text.Error;
const t = std.testing;

pub const Event = struct {
    kind: enum { open, patch, tag, omit, pair, count, claim, bind },
    source: usize,
    slot: usize,
    width: usize,
    value: usize,
    address: usize = 0,
    path: [16]diag.Segment = undefined,
    depth: usize = 0,
};
pub const Trace = struct {
    events: []Event,
    n: usize = 0,
    fn push(self: *Trace, c: Cursor, e: Event) Error!void {
        if (self.n == self.events.len) return error.Invariant;
        var item = e;
        var p = c.path;
        while (p) |f| : (p = f.parent) {
            if (item.depth == item.path.len) return error.Invariant;
            item.path[item.depth] = f.segment;
            item.depth += 1;
        }
        std.mem.reverse(diag.Segment, item.path[0..item.depth]);
        self.events[self.n] = item;
        self.n += 1;
    }
};

const Phase = enum { capture, replay };
pub fn Visit(comptime Root: type, comptime phase: Phase) type {
    facts.validate(Root);
    const producing = phase == .capture;
    return struct {
        const Self = @This();
        work: if (producing) *s.Work else void = if (producing) undefined else {},
        sink: if (producing) text.Sink else void = if (producing) undefined else {},
        reader: if (producing) void else s.Reader = if (producing) {} else undefined,
        frozen: if (producing) void else text.Frozen = if (producing) {} else undefined,
        widths: if (producing) void else s.Widths = if (producing) {} else .{},
        rows: Rows(Root) = .{},
        omit_first: bool = false,
        trace: ?*Trace = null,
        probes: usize = 0,
        probe_bytes: usize = 0,
        claims: usize = 0,

        pub fn producer(w: *s.Work, tail: []u8) Self {
            return .{ .work = w, .sink = .{ .tail = tail } };
        }
        pub fn consumer(prefix: []const u8, pool: []u8, w: s.Widths, rows: Rows(Root)) Self {
            return .{ .reader = .{ .bytes = prefix }, .frozen = .{ .pool = pool }, .widths = w, .rows = rows };
        }
        fn log(self: *Self, c: Cursor, e: Event) Error!void {
            if (self.trace) |trace| try trace.push(c, e);
        }
        pub fn capture(self: *Self, input: []const u8) Error![]const u8 {
            errdefer self.work.abort();
            var c: Cursor = .{ .input = input };
            try self.value(Root, &c, {});
            try c.finish();
            return self.work.seal();
        }
        pub fn replay(self: *Self, input: []const u8) Error!Root {
            var c: Cursor = .{ .input = input };
            var result: Root = undefined;
            self.value(Root, &c, &result) catch return error.Invariant;
            c.finish() catch return error.Invariant;
            if (self.reader.pos != self.reader.bytes.len or self.frozen.pos != self.frozen.pool.len) return error.Invariant;
            try self.rows.finish();
            return result;
        }
        fn Dest(comptime T: type) type {
            return if (producing) void else *T;
        }
        fn child(self: *Self, comptime T: type, c: *Cursor, out: Dest(T), seg: diag.Segment) Error!void {
            var frame: diag.Frame = undefined;
            c.push(&frame, seg);
            defer c.path = frame.parent;
            try self.value(T, c, out);
        }
        fn value(self: *Self, comptime T: type, c: *Cursor, out: Dest(T)) Error!void {
            const F = Shape(T);
            c.ws();
            const start = c.pos;
            switch (F.kind) {
                .boolean, .integer, .float, .enumeration => try node.read(T, if (producing) .measure else .decode, c, {}, 0, out),
                .optional => {
                    if (c.peek() == 'n') {
                        try c.literal("null");
                        if (!producing) out.* = null;
                    } else {
                        var v: F.child = undefined;
                        try self.value(F.child, c, if (producing) {} else &v);
                        if (!producing) out.* = v;
                    }
                },
                .record => {
                    try c.need('{');
                    try self.members(T, c, out, void, .{});
                },
                .tagged => try self.tagged(T, c, out),
                .array => {
                    try c.need('[');
                    var i: usize = 0;
                    while (try c.more(i == 0, ']')) : (i += 1) {
                        if (i == F.length) return error.InvalidLength;
                        if (F.length != 0) try self.child(F.child, c, if (producing) {} else &out[i], .{ .index = i });
                    }
                    if (i != F.length) return error.InvalidLength;
                },
                .list => {
                    try c.need('[');
                    if (producing) {
                        const slot = try self.reserve(c.*, start, self.work.widths.count);
                        var n: usize = 0;
                        while (try c.more(n == 0, ']')) {
                            try self.child(F.child, c, {}, .{ .index = n });
                            n = try s.add(n, 1);
                        }
                        try self.patch(c.*, start, slot, n);
                        try self.rows.count(F.child, n);
                    } else {
                        const w = self.widths.count;
                        const n = try self.reader.take(w);
                        const slot = self.reader.last.?;
                        try self.log(c.*, .{ .kind = .count, .source = start, .slot = slot, .width = w.size(), .value = n });
                        const run = try self.rows.claim(F.child, n);
                        self.claims += 1;
                        try self.log(c.*, .{ .kind = .claim, .source = start, .slot = slot, .width = @sizeOf(F.child), .value = n, .address = @intFromPtr(run.ptr) });
                        for (run, 0..) |*v, i| {
                            if (!try c.more(i == 0, ']')) return error.Invariant;
                            try self.child(F.child, c, v, .{ .index = i });
                        }
                        if (try c.more(n == 0, ']')) return error.Invariant;
                        out.* = run;
                    }
                },
                .text => if (producing) {
                    const old = self.sink.used;

                    try self.sink.capture(c, self.work);
                    try self.log(c.*, .{ .kind = .pair, .source = start, .slot = self.work.last_store.?, .width = self.work.widths.pair(), .value = self.sink.used - old, .address = @intFromPtr(self.sink.tail.ptr + old) });
                } else {
                    const v = try self.frozen.bind(c, &self.reader, self.widths);
                    out.* = v;
                    try self.log(c.*, .{ .kind = .bind, .source = start, .slot = self.frozen.pair_slot.?, .width = self.widths.pair(), .value = v.len, .address = @intFromPtr(v.ptr) });
                },
            }
        }
        fn reserve(self: *Self, c: Cursor, start: usize, w: s.Width) Error!s.Slot {
            const slot = try self.work.open(w);
            try self.log(c, .{ .kind = .open, .source = start, .slot = slot.at, .width = w.size(), .value = slot.depth });
            return slot;
        }
        fn patch(self: *Self, c: Cursor, start: usize, slot: s.Slot, n: usize) Error!void {
            try self.work.resolve(slot, n);
            try self.log(c, .{ .kind = .patch, .source = start, .slot = self.work.last_patch.?, .width = slot.width.size(), .value = n });
        }
        const Tag = struct { open: usize = 0, seen: bool = false, id: usize = 0, pending: ?s.Slot = null };
        fn members(self: *Self, comptime T: type, c: *Cursor, out: Dest(T), comptime U: type, tag: Tag) Error!void {
            const F = Shape(T);
            var keys: key.Members(T, if (U == void) null else Shape(U).tag) = .{};
            if (U != void and tag.seen) try keys.mark(c, F.fields.len, c.pos);
            if (!producing) inline for (F.fields) |f| if (!f.required) {
                @field(out, f.name) = null;
            };
            while (try c.more(keys.seen == 0, '}')) {
                const id = try keys.next(c);
                if (U != void and id == F.fields.len) {
                    const actual = try node.select(U, c);
                    if (producing and tag.pending != null) {
                        try self.patch(c.*, tag.open, tag.pending.?, actual);
                    } else if (actual != tag.id) return error.Invariant;
                    continue;
                }
                inline for (F.fields, 0..) |f, i| {
                    if (id == i) {
                        try self.child(f.T, c, if (producing) {} else &@field(out, f.name), .{ .field = f.name });
                        break;
                    }
                }
            }
            try keys.finish(c);
        }
        fn tagged(self: *Self, comptime U: type, c: *Cursor, out: Dest(U)) Error!void {
            const F = Shape(U);
            const open = c.pos;
            const w = (if (producing) self.work.widths else self.widths).ordinal(F.fields.len);
            var body = c.*;
            try body.need('{');
            body.ws();
            // A miss leaves the member at its original offset.
            const first = body.peek() == '"' and try key.match(&body, F.tag);
            var tag: Tag = .{ .open = open, .seen = first };
            if (first) {
                try key.colon(&body);
                tag.id = try node.select(U, &body);
            }
            var end: ?usize = null;
            if (first and self.omit_first) {
                try self.log(c.*, .{ .kind = .omit, .source = open, .slot = if (producing) self.work.left else self.reader.pos, .width = 0, .value = tag.id });
            } else if (producing) {
                if (!first and comptime common(U)) {
                    tag.pending = try self.reserve(c.*, open, w);
                    try self.members(F.fields[0].T, &body, {}, U, tag);
                    c.pos = body.pos;
                    return;
                }
                if (!first) {
                    self.probes += 1;
                    const span = try node.probe(U, c.*);
                    self.probe_bytes += span.end - open;
                    var at = c.bounded(span.site, span.end);
                    tag.id = try node.select(U, &at);
                    body = c.bounded(open + 1, span.end);
                    end = span.end;
                }
                try self.work.append(w, tag.id);
                try self.log(c.*, .{ .kind = .tag, .source = open, .slot = self.work.last_store.?, .width = w.size(), .value = tag.id });
            } else {
                const saved = try self.reader.take(w);
                try self.log(c.*, .{ .kind = .tag, .source = open, .slot = self.reader.last.?, .width = w.size(), .value = saved });
                if (saved >= F.fields.len or (first and saved != tag.id)) return error.Invariant;
                tag.id = saved;
            }
            inline for (F.fields, 0..) |f, i| {
                if (i == tag.id) {
                    if (!producing) out.* = @unionInit(U, f.name, undefined);
                    try self.members(f.T, &body, if (producing) {} else &@field(out, f.name), U, tag);
                    if (end != null and body.pos != end.?) return error.Invariant;
                    c.pos = body.pos;
                    return;
                }
            }
            return error.Invariant;
        }
    };
}

const Body = struct { before: []const u8, after: []const u8 };
const Choice = union(enum(u8)) { ok: Body = 7, warning: Body = 40 };
test "escaped first, middle and last common tag, sparse enum mapped to local index" {
    const wires = [_][]const u8{
        \\{"t\u0079pe":"warning","before":"a","after":"b"}
        ,
        \\{"before":"a","type":"warning","after":"b"}
        ,
        \\{"before":"a","after":"b","type":"warning"}
        ,
    };
    var buf: [64]u8 = undefined;
    var data: [2]u8 = undefined;
    for (wires, 0..) |wire, i| for ([_]bool{ false, true }) |omit| {
        var work = s.Work.fixed(&buf, .{});
        var p = Visit(Choice, .capture).producer(&work, &data);
        p.omit_first = omit;
        const bytes = try p.capture(wire);
        try t.expectEqual(0, p.probes);
        try t.expectEqualStrings("ab", &data);
        const skip = omit and i == 0;
        try t.expectEqual(if (skip) @as(usize, 32) else if (i == 2) @as(usize, 48) else 40, work.peak);
        const expected = [_]u64{ 1, 3, 1, 3, 1 };
        try t.expectEqualSlices(u8, std.mem.sliceAsBytes(expected[@intFromBool(skip)..]), bytes);
        var rows: Rows(Choice) = .{};
        try rows.place(&data, 2);
        var r = Visit(Choice, .replay).consumer(std.mem.sliceAsBytes(expected[@intFromBool(skip)..]), &data, .{}, rows);
        r.omit_first = omit;
        const result = try r.replay(wire);
        try t.expectEqualStrings("a", result.warning.before);
        try t.expectEqualStrings("b", result.warning.after);
    };
}
