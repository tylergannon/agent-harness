//! A deliberately narrow control for fixtures.types.Report. Validate and
//! measure first, request one exact block, then construct from immutable JSON.
const std = @import("std");
const types = @import("fixtures").types;
const Runs = @import("runs.zig");
const Group = types.Group;
const Text = []const u8;
const Scanner = std.json.Scanner;

const Plan = struct {
    groups: usize = 0,
    counts: [32]usize = undefined, // the experiment's explicit scratch limit
    native: usize = 0,
    text: usize = 0,

    fn charge(p: *Plan, comptime E: type, n: usize) !void {
        const bytes = try std.math.mul(usize, n, @sizeOf(E));
        p.native = try std.math.add(usize, p.native, bytes);
    }
};

const Output = struct { rows: Runs, names: Runs };

pub const Answer = struct {
    block: []align(@alignOf(Group)) u8,
    value: types.Report,
};

pub fn decode(input: Text, target: std.mem.Allocator, order: enum { text_first, text_last }) !Answer {
    var plan: Plan = .{};
    _ = try visit(input, &plan, null);

    // All Group rows precede all u32 runs. The first row needs alignment,
    // and every later score run already starts on a u32 boundary.
    const gap = if (order == .text_first and plan.groups != 0)
        (0 -% plan.text) % @alignOf(Group)
    else
        0;
    const size = try std.math.add(usize, try std.math.add(usize, plan.native, plan.text), gap);
    const block = try target.alignedAlloc(u8, .of(Group), size);
    errdefer target.free(block);
    const rows_at = if (order == .text_first) plan.text + gap else 0;
    const names_at = if (order == .text_first) 0 else plan.native;
    var out = Output{
        .rows = .{ .bytes = block[rows_at..][0..plan.native] },
        .names = .{ .bytes = block[names_at..][0..plan.text] },
    };
    const value = try visit(input, &plan, &out);
    if (out.rows.used != plan.native or out.names.used != plan.text) return error.BadPlan;
    return .{ .block = block, .value = value };
}

fn string(s: *Scanner, sink: ?*Runs) !usize {
    var n: usize = 0;
    while (true) {
        const token = try s.next();
        const bytes: Text = switch (token) {
            .partial_string, .string => |v| v,
            inline .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4 => |*v| v,
            else => return error.ExpectedString,
        };
        if (sink) |r| @memcpy(try r.claim(u8, bytes.len), bytes);
        n = try std.math.add(usize, n, bytes.len);
        if (token == .string) return n;
    }
}

fn key(s: *Scanner, comptime Keys: type) !Keys {
    var buf: [6]u8 = undefined;
    var tmp = Runs{ .bytes = &buf };
    const n = string(s, &tmp) catch |err| switch (err) {
        error.DestinationFull => return error.UnknownKey,
        else => return err,
    };
    return std.meta.stringToEnum(Keys, buf[0..n]) orelse error.UnknownKey;
}

// Scanner checks JSON grammar, including leading zeroes. Compare canonical
// decimal digits in pass one so pass two alone converts the value.
fn checkScore(raw: Text) !void {
    if (std.mem.eql(u8, raw, "-0")) return;
    for (raw) |b| if (!std.ascii.isDigit(b)) return error.BadScore;
    const max = "4294967295";
    if (raw.len > max.len or (raw.len == max.len and std.mem.order(u8, raw, max) == .gt))
        return error.BadScore;
}

fn scores(s: *Scanner, p: *Plan, i: usize, output: ?*Output) ![]const u32 {
    if (try s.next() != .array_begin) return error.ExpectedArray;
    const dest = if (output) |out| try out.rows.claim(u32, p.counts[i]) else null;
    var n: usize = 0;
    while (try s.peekNextTokenType() != .array_end) : (n += 1) {
        const token = try s.next();
        if (token != .number) return error.BadScore;
        const raw = token.number;
        if (dest) |items| {
            if (n >= items.len) return error.BadPlan;
            items[n] = if (raw[0] == '-') 0 else try std.fmt.parseUnsigned(u32, raw, 10);
        } else try checkScore(raw);
    }
    _ = try s.next();
    if (dest) |items| {
        if (n != items.len) return error.BadPlan;
        return items;
    }
    p.counts[i] = n;
    try p.charge(u32, n);
    return &.{};
}

fn visit(input: Text, p: *Plan, output: ?*Output) !types.Report {
    // The only valid nesting is object / array / object / array.
    var stack: [1]u8 = undefined;
    var scratch = std.heap.FixedBufferAllocator.init(&stack);
    var s = Scanner.initCompleteInput(scratch.allocator(), input);
    defer s.deinit();
    try s.stack.bytes.ensureTotalCapacityPrecise(1);
    if (try s.next() != .object_begin) return error.ExpectedObject;
    _ = try key(&s, enum { groups });
    if (try s.next() != .array_begin) return error.ExpectedArray;
    const rows = if (output) |out| try out.rows.claim(Group, p.groups) else null;
    var i: usize = 0;
    while (try s.peekNextTokenType() != .array_end) : (i += 1) {
        if (i == p.counts.len) return error.PlanFull;
        if (rows != null and i >= p.groups) return error.BadPlan;
        if (try s.next() != .object_begin) return error.ExpectedObject;
        var name: ?Text = null;
        var list: ?[]const u32 = null;
        while (try s.peekNextTokenType() != .object_end) {
            switch (try key(&s, enum { name, scores })) {
                .name => {
                    if (name != null) return error.Duplicate;
                    if (output) |out| {
                        const start = out.names.used;
                        _ = try string(&s, &out.names);
                        name = out.names.bytes[start..out.names.used];
                    } else {
                        p.text = try std.math.add(usize, p.text, try string(&s, null));
                        name = "";
                    }
                },
                .scores => {
                    if (list != null) return error.Duplicate;
                    list = try scores(&s, p, i, output);
                },
            }
        }
        _ = try s.next();
        if (name == null or list == null) return error.Missing;
        if (rows) |items| items[i] = .{ .name = name.?, .scores = list.? };
    }
    _ = try s.next();
    if (try s.next() != .object_end or try s.next() != .end_of_document) return error.Trailing;
    if (rows) |items| {
        if (i != items.len) return error.BadPlan;
        return .{ .groups = items };
    }
    p.groups = i;
    try p.charge(Group, i);
    return .{ .groups = &.{} };
}
