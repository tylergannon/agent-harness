//! Each shape owns its value generator and literal wire rendering. All borrowed
//! slices live in the batch caller's scratch region until the next reset.
const std = @import("std");
const W = std.Io.Writer;
const A = std.mem.Allocator;
const Text = []const u8;
pub const shapes = .{ Small, Review, Batch, Dense, Prose, Matrix, Presence, Pair };

pub const Stream = struct {
    seed: u64,
    pub fn pick(g: *Stream, n: usize) usize {
        g.seed ^= g.seed << 13;
        g.seed ^= g.seed >> 7;
        g.seed ^= g.seed << 17;
        return @intCast(g.seed % n);
    }
    fn coin(g: *Stream) bool {
        return g.pick(2) == 0;
    }
    fn ws(g: *Stream, w: *W) !void {
        try w.writeAll(([_]Text{ "", " ", "\r\n\t", "   " })[g.pick(4)]);
    }
    fn string(g: *Stream, w: *W, s: Text) !void {
        const density = g.pick(5);
        try w.writeByte('"');
        const hex = "0123456789ABCDEF";
        for (s) |b| {
            if (b < 32 or b == '"' or b == '\\' or (b < 128 and g.pick(5) < density)) {
                try w.writeAll(&.{ '\\', 'u', '0', '0', hex[b >> 4], hex[b & 15] });
            } else try w.writeByte(b);
        }
        try w.writeByte('"');
    }
    fn float(g: *Stream, w: *W, x: anytype) !void {
        if (g.coin()) try w.print("{d}", .{x}) else try w.print("{e}", .{x});
    }
    pub fn next(g: *Stream, comptime T: type, a: A, w: *W) !T {
        const value = try T.generate(g, a);
        try g.ws(w);
        try value.render(g, w);
        try g.ws(w);
        return value;
    }
};

pub const Small = struct {
    ok: bool,
    score: i13,
    pub fn generate(g: *Stream, _: A) !Small {
        return .{ .ok = g.coin(), .score = @as(i13, @intCast(g.pick(4096))) - 2048 };
    }
    pub fn render(v: Small, g: *Stream, w: *W) !void {
        const reverse = g.coin();
        try w.writeByte('{');
        if (reverse) try w.print("\"score\":{d},", .{v.score});
        try g.ws(w);
        try w.writeAll(if (v.ok) "\"ok\":true" else "\"ok\":false");
        if (!reverse) try w.print(",\"score\":{d}", .{v.score});
        try w.writeByte('}');
    }
};

pub const Review = struct {
    const Finding = struct { line: u16, message: Text };
    findings: []const Finding,
    summary: Text,
    pub fn generate(g: *Stream, a: A) !Review {
        const rows = try a.alloc(Finding, g.pick(9));
        for (rows) |*row| {
            const words = [_]Text{ "missing case", "境界値", "line\nbreak", "\"name\"", "revisar aquí", "🚲", "" };
            row.* = .{ .line = @intCast(g.pick(65000)), .message = words[g.pick(words.len)] };
        }
        return .{ .findings = rows, .summary = if (rows.len == 0) "ok" else "needs changes" };
    }
    pub fn render(v: Review, g: *Stream, w: *W) !void {
        const first = g.coin();
        try w.writeByte('{');
        if (first) {
            try w.writeAll("\"summary\":");
            try g.string(w, v.summary);
            try w.writeByte(',');
        }
        try w.writeAll("\"findings\":[");
        for (v.findings, 0..) |row, i| {
            if (i != 0) try w.writeByte(',');
            try g.ws(w);
            try w.writeByte('{');
            const reversed = g.coin();
            if (!reversed) try w.print("\"line\":{d},", .{row.line});
            try w.writeAll("\"message\":");
            try g.string(w, row.message);
            if (reversed) try w.print(",\"line\":{d}", .{row.line});
            try w.writeByte('}');
        }
        try w.writeByte(']');
        if (!first) {
            try w.writeAll(",\"summary\":");
            try g.string(w, v.summary);
        }
        try w.writeByte('}');
    }
};

pub const Batch = struct {
    const Entry = union(enum) { count: struct { value: u16, id: u16 }, ratio: struct { value: f32, id: u16 } };
    entries: []const Entry,
    pub fn generate(g: *Stream, a: A) !Batch {
        const items = try a.alloc(Entry, g.pick(15));
        for (items) |*e| {
            const n: u16 = @intCast(g.pick(1000));
            const id: u16 = @intCast(g.pick(65536));
            e.* = if (g.coin()) .{ .count = .{ .id = id, .value = n } } else .{ .ratio = .{ .id = id, .value = @floatFromInt(n) } };
        }
        return .{ .entries = items };
    }
    pub fn render(v: Batch, g: *Stream, w: *W) !void {
        try w.writeAll("{\"entries\":[");
        for (v.entries, 0..) |e, i| {
            if (i != 0) try w.writeByte(',');
            const at = g.pick(3);
            const tag = if (e == .count) "\"type\":\"count\"" else "\"type\":\"ratio\"";
            try w.writeByte('{');
            if (at == 0) {
                try w.writeAll(tag);
                try w.writeByte(',');
            }
            try w.writeAll("\"value\":");
            switch (e) {
                .count => |x| try w.print("{d}", .{x.value}),
                .ratio => |x| if (g.coin()) try g.float(w, x.value) else try w.print("{d}", .{@as(u16, @intFromFloat(x.value))}),
            }
            try w.writeByte(',');
            try g.ws(w);
            if (at == 1) {
                try w.writeAll(tag);
                try w.writeByte(',');
            }
            const id = if (e == .count) e.count.id else e.ratio.id;
            try w.print("\"id\":{d}", .{id});
            if (at == 2) {
                try w.writeByte(',');
                try w.writeAll(tag);
            }
            try w.writeByte('}');
        }
        try w.writeAll("]}");
    }
};

pub const Dense = struct {
    values: []const f64,
    pub fn generate(g: *Stream, a: A) !Dense {
        const values = try a.alloc(f64, 32 + g.pick(97));
        for (values) |*x| x.* = switch (g.pick(16)) {
            0 => -0.0,
            1 => 5e-324,
            else => @as(f64, @floatFromInt(g.pick(1000000))) / 32.0 - 5000.0,
        };
        return .{ .values = values };
    }
    pub fn render(v: Dense, g: *Stream, w: *W) !void {
        try w.writeAll("{\"values\":[");
        for (v.values, 0..) |x, i| {
            if (i != 0) try w.writeByte(',');
            try g.float(w, x);
        }
        try w.writeAll("]}");
    }
};

pub const Prose = struct {
    text: Text,
    pub fn generate(g: *Stream, a: A) !Prose {
        const paragraph = "a\"b\\c\n水 💬 café ";
        const s = try a.alloc(u8, paragraph.len * (1 + g.pick(48)));
        var i: usize = 0;
        while (i < s.len) : (i += paragraph.len) @memcpy(s[i..][0..paragraph.len], paragraph);
        return .{ .text = s };
    }
    pub fn render(v: Prose, g: *Stream, w: *W) !void {
        try w.writeAll("{\"text\":");
        try g.string(w, v.text);
        try w.writeByte('}');
    }
};

const Matrix = struct {
    rows: []const []const i16,
    // Vary the enclosing object depth independently of both list lengths.
    view: ?struct { axes: struct { origin: struct { x: i16 } } },
    pub fn generate(g: *Stream, a: A) !Matrix {
        const rows = try a.alloc([]const i16, g.pick(7));
        for (rows) |*row| {
            const items = try a.alloc(i16, g.pick(8));
            for (items) |*x| x.* = @as(i16, @intCast(g.pick(30000))) - 15000;
            row.* = items;
        }
        return .{
            .rows = rows,
            .view = if (g.coin()) .{ .axes = .{ .origin = .{ .x = @intCast(g.pick(100)) } } } else null,
        };
    }
    pub fn render(v: Matrix, g: *Stream, w: *W) !void {
        try w.writeAll("{\"rows\":[");
        for (v.rows, 0..) |row, i| {
            if (i != 0) try w.writeByte(',');
            try w.writeByte('[');
            for (row, 0..) |x, j| {
                if (j != 0) try w.writeByte(',');
                try g.ws(w);
                try w.print("{d}", .{x});
            }
            try w.writeByte(']');
        }
        try w.writeAll("],\"view\":");
        if (v.view) |view| {
            try w.writeAll("{\"axes\":{\"origin\":{\"x\":");
            try w.print("{d}", .{view.axes.origin.x});
            try w.writeAll("}}}");
        } else try w.writeAll("null");
        try w.writeByte('}');
    }
};

const Presence = struct {
    note: ?Text,
    flag: ?bool,
    pub const json_schema = .{ .fields = .{ .note = .{ .required = false } } };
    pub fn generate(g: *Stream, _: A) !Presence {
        return .{ .note = if (g.coin()) null else "pájaro", .flag = if (g.coin()) null else g.coin() };
    }
    pub fn render(v: Presence, g: *Stream, w: *W) !void {
        try w.writeAll("{\"flag\":");
        if (v.flag) |b| try w.writeAll(if (b) "true" else "false") else try w.writeAll("null");
        if (v.note) |s| {
            try w.writeAll(",\"note\":");
            try g.string(w, s);
        } else if (g.coin()) try w.writeAll(",\"note\":null");
        try w.writeByte('}');
    }
};

const Pair = struct {
    points: [2]f32,
    label: enum { near, far },
    pub fn generate(g: *Stream, _: A) !Pair {
        return .{ .points = .{ if (g.coin()) -0.0 else 0.125, @as(f32, @floatFromInt(g.pick(10000))) / 7.0 }, .label = if (g.coin()) .near else .far };
    }
    pub fn render(v: Pair, g: *Stream, w: *W) !void {
        try w.writeAll("{\"points\":[");
        try g.float(w, v.points[0]);
        try w.writeByte(',');
        try g.float(w, v.points[1]);
        try w.writeAll("],\"label\":");
        try g.string(w, if (v.label == .near) "near" else "far");
        try w.writeByte('}');
    }
};
