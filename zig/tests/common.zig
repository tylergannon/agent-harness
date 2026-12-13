const std = @import("std");
const t = std.testing;
const json = std.json;
const Codec = @import("agent_harness").Codec;
pub const Text = []const u8;

fn same(a: json.Value, b: json.Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    switch (a) {
        .object => |obj| {
            if (obj.count() != b.object.count()) return false;
            for (obj.keys(), obj.values()) |k, v| {
                if (!same(v, b.object.get(k) orelse return false)) return false;
            }
        },
        .array => |arr| {
            if (arr.items.len != b.array.items.len) return false;
            for (arr.items, b.array.items) |x, y| if (!same(x, y)) return false;
        },
        .string => |s| return std.mem.eql(u8, s, b.string),
        .number_string => |s| return std.mem.eql(u8, s, b.number_string),
        .bool => |v| return v == b.bool,
        .null => {},
        else => unreachable,
    }
    return true;
}

pub fn compare(expected: Text, actual: Text) !void {
    const options: json.ParseOptions = .{ .parse_numbers = false, .duplicate_field_behavior = .@"error" };
    const a = try json.parseFromSlice(json.Value, t.allocator, expected, options);
    defer a.deinit();
    const b = try json.parseFromSlice(json.Value, t.allocator, actual, options);
    defer b.deinit();
    if (!same(a.value, b.value)) return error.DifferentJson;
}

test "structural comparison preserves descriptions, array order, exact numbers and duplicate rejection" {
    const a = "{\"description\":\"d\",\"n\":[1,2]}";
    try compare(a, "{ \"n\":[1,2],\"description\":\"d\" }");
    try t.expectError(error.DifferentJson, compare(a, "{\"description\":\"d\",\"n\":[2,1]}"));
    try t.expectError(error.DifferentJson, compare(a, "{\"description\":\"e\",\"n\":[1,2]}"));
    try t.expectError(error.DuplicateField, compare("{}", "{\"a\":1,\"a\":1}"));
    try t.expectError(error.DifferentJson, compare("9007199254740992", "9007199254740993"));
}

pub fn schema(comptime T: type, expected: Text) !void {
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var w: json.Stringify = .{ .writer = &out.writer };
    try Codec(T).writeSchema(&w);
    errdefer std.debug.print("schema for {s}: {s}\n", .{ @typeName(T), out.written() });
    try compare(expected, out.written());
}

pub fn encoded(comptime T: type, v: T, expected: Text) !void {
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var w: json.Stringify = .{ .writer = &out.writer };
    try Codec(T).encode(&w, v);
    try compare(expected, out.written());
}

pub fn roundTrip(comptime T: type, input: Text, expected: Text) !void {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const v = try Codec(T).decode(arena.allocator(), t.allocator, input);
    try encoded(T, v, expected);
}

pub fn reject(comptime T: type, input: Text, err: anyerror) !void {
    try t.expectError(err, Codec(T).decode(t.allocator, t.allocator, input));
}
