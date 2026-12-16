//! Consume Scanner fragments without assembling an intermediate string.
//! Null output measures. A real output slice receives each fragment once.
const std = @import("std");
const t = std.testing;
const Scanner = std.json.Scanner;
const Text = []const u8;
const Lists = @import("layout.zig").Layout([]const Text);

pub fn read(s: *Scanner, output: ?[]u8) !usize {
    return readObserved(s, output, null);
}

// The observer follows the actual stores, independent of the slice bindings.
fn readObserved(s: *Scanner, output: ?[]u8, next: ?*usize) !usize {
    var used: usize = 0;
    while (true) {
        const token = try s.next();
        const bytes: Text = switch (token) {
            .partial_string, .string => |v| v,
            inline .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4 => |*v| v,
            else => return error.ExpectedString,
        };
        const end = try std.math.add(usize, used, bytes.len);
        if (output) |out| {
            if (end > out.len) return error.ShortText;
            const destination = out[used..end];
            if (next) |address| {
                if (@intFromPtr(destination.ptr) != address.*) return error.NonSequentialWrite;
                address.* += destination.len;
            }
            @memcpy(destination, bytes);
        }
        used = end;
        if (token == .string) return used;
    }
}

pub fn take(s: *Scanner, tail: *[]u8) !Text {
    return takeObserved(s, tail, null);
}

fn takeObserved(s: *Scanner, tail: *[]u8, next: ?*usize) !Text {
    const n = try readObserved(s, tail.*, next);
    const result = tail.*[0..n];
    tail.* = tail.*[n..];
    return result;
}

const Plan = struct {
    count: usize,
    budget: Lists.Budget,
};

fn measure(input: Text) !Plan {
    var scratch: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&scratch);
    var s = Scanner.initCompleteInput(fba.allocator(), input);
    defer s.deinit();
    if (try s.next() != .array_begin) return error.ExpectedList;
    var plan: Plan = .{ .count = 0, .budget = .{} };
    while (try s.peekNextTokenType() != .array_end) {
        plan.budget.text = try std.math.add(usize, plan.budget.text, try read(&s, null));
        plan.count += 1;
    }
    if (try s.next() != .array_end or try s.next() != .end_of_document) return error.ExpectedEnd;
    try plan.budget.count(Text, plan.count);
    return plan;
}

fn construct(input: Text, count: usize, layout: *Lists) ![]const Text {
    var scratch: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&scratch);
    var s = Scanner.initCompleteInput(fba.allocator(), input);
    defer s.deinit();
    if (try s.next() != .array_begin) return error.ExpectedList;
    const rows = try layout.claim(Text, count);
    var next = @intFromPtr(layout.text.ptr);
    for (rows) |*row| row.* = try takeObserved(&s, &layout.text, &next);
    try t.expectEqual(@intFromPtr(layout.block.ptr) + layout.block.len, next);
    if (try s.next() != .array_end or try s.next() != .end_of_document) return error.ExpectedEnd;
    try layout.finish();
    return rows;
}

test "10,000 strings use one ordered count, one native total and one text total" {
    const long: [255]u8 = @splat('a');
    const wire =
        \\"","a","é","\"\\","\u0000","\u00E9","\u20ac","\uD83D\uDE00","ab\ncd","
    ++ long ++ "\\u0062\"";
    const expected = [_]Text{ "", "a", "é", "\"\\", "\x00", "é", "€", "😀", "ab\ncd", long ++ "b" };
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(t.allocator);
    try input.append(t.allocator, '[');
    for (0..1000) |i| {
        if (i != 0) try input.append(t.allocator, ',');
        try input.appendSlice(t.allocator, wire);
    }
    try input.append(t.allocator, ']');
    const plan = try measure(input.items);
    try t.expectEqual(10_000, plan.count);
    try t.expectEqual(276_000, plan.budget.text);
    try t.expectEqual(3 * @sizeOf(usize), @sizeOf(Plan));
    var layout = try plan.budget.allocate(t.allocator);
    defer t.allocator.free(layout.block);
    const rows = try construct(input.items, plan.count, &layout);
    @memset(input.items, 0xaa);
    var pos: usize = 10_000 * @sizeOf(Text);
    for (rows, 0..) |row, i| {
        const want = expected[i % expected.len];
        try t.expectEqual(@intFromPtr(layout.block.ptr) + pos, @intFromPtr(row.ptr));
        try t.expectEqualStrings(want, row);
        pos += want.len;
    }
    try t.expectEqual(layout.block.len, pos);
}

test "reject invalid UTF-8, escapes, lone surrogates and truncation" {
    for ([_]Text{ "[\"\xc0\x80\"]", "[\"\\q\"]", "[\"\\uD800\"]", "[\"\\uDC00\"]", "[\"abc" }) |bad| {
        if (measure(bad)) |_| return error.AcceptedInvalidString else |err| try t.expect(err == error.SyntaxError or err == error.UnexpectedEndOfInput);
    }
}

test "a short text tail cannot overwrite a guard byte" {
    const input = "[\"a\\u20ac\"]";
    const plan = try measure(input);
    var layout = try plan.budget.allocate(t.allocator);
    defer t.allocator.free(layout.block);
    layout.text[3] = 0x55;
    layout.text = layout.text[0..3];
    try t.expectError(error.ShortText, construct(input, plan.count, &layout));
    try t.expectEqual(0x55, layout.block[layout.block.len - 1]);
}
