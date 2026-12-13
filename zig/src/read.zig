const std = @import("std");
const shape = @import("shape.zig");
const json = std.json;
const Allocator = std.mem.Allocator;
const Text = []const u8;

/// Only schema names, array indices and byte positions. No input or arena borrows.
pub const Diagnostic = struct {
    pub const Segment = union(enum) { field: Text, index: usize };
    byte_offset: ?usize = null,
    segments: [shape.max_depth]Segment = undefined,
    start: usize = shape.max_depth,

    pub fn path(self: *const Diagnostic) []const Segment {
        return self.segments[self.start..];
    }

    // A single segment per JSON container, collected as the failure unwinds.
    fn prepend(self: *Diagnostic, segment: Segment) void {
        self.start -= 1;
        self.segments[self.start] = segment;
    }
};

fn preflight(scratch: Allocator, input: Text, diagnostic: ?*Diagnostic) !void {
    if (input.len > 1 << 20) return error.InputTooLong;
    var scan = json.Scanner.initCompleteInput(scratch, input);
    defer scan.deinit();
    errdefer if (diagnostic) |d| {
        d.byte_offset = scan.cursor;
    };
    var count: usize = 0;
    while (true) {
        switch (try scan.next()) {
            .end_of_document => break,
            .partial_number, .partial_string, .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4 => continue,
            else => {},
        }
        count += 1;
        if (count > 65536) return error.TooManyTokens;
        if (scan.stackHeight() > shape.max_depth) return error.TooDeep;
    }
}

pub fn decode(comptime T: type, result: Allocator, scratch: Allocator, input: Text, diagnostic: ?*Diagnostic) !T {
    if (diagnostic) |d| d.* = .{};
    try preflight(scratch, input, diagnostic);
    const tree = try json.parseFromSlice(json.Value, scratch, input, .{
        .parse_numbers = false,
        .duplicate_field_behavior = .@"error",
    });
    defer tree.deinit();
    return read(T, result, tree.value, false, diagnostic);
}

// Only used on failure, with fully initialized children of this call.
fn release(comptime T: type, a: Allocator, v: T) void {
    if (T == Text) return a.free(v);
    switch (@typeInfo(T)) {
        .optional => |o| if (v) |x| release(o.child, a, x),
        .pointer => |p| {
            for (v) |x| release(p.child, a, x);
            a.free(v);
        },
        .@"union" => switch (v) {
            inline else => |x| release(@TypeOf(x), a, x),
        },
        .@"struct" => |s| inline for (s.field_names, s.field_types) |name, F| release(F, a, @field(v, name)),
        else => {},
    }
}

fn read(comptime T: type, a: Allocator, v: json.Value, comptime tagged: bool, diagnostic: ?*Diagnostic) !T {
    if (T == Text) return if (v == .string) a.dupe(u8, v.string) else error.WrongType;
    switch (@typeInfo(T)) {
        .bool => return if (v == .bool) v.bool else error.WrongType,
        .int => |i| {
            if (v != .number_string) return error.WrongType;
            if (std.mem.findAny(u8, v.number_string, ".eE") != null) return error.ExpectedInteger;
            if (i.signedness == .unsigned and v.number_string[0] == '-')
                return if (std.mem.eql(u8, v.number_string, "-0")) 0 else error.Overflow;
            return std.fmt.parseInt(T, v.number_string, 10);
        },
        .float => {
            if (v != .number_string) return error.WrongType;
            const n = try std.fmt.parseFloat(T, v.number_string);
            if (!std.math.isFinite(n)) return error.Overflow;
            return n;
        },
        .@"enum" => {
            if (v != .string) return error.WrongType;
            return std.meta.stringToEnum(T, v.string) orelse error.UnknownTag;
        },
        .optional => |o| return if (v == .null) null else try read(o.child, a, v, false, diagnostic),
        .pointer => |p| {
            if (v != .array) return error.WrongType;
            const out = try a.alloc(p.child, v.array.items.len);
            var initialized: usize = 0;
            errdefer {
                for (out[0..initialized]) |x| release(p.child, a, x);
                a.free(out);
            }
            for (out, v.array.items) |*slot, item| {
                errdefer if (diagnostic) |d| d.prepend(.{ .index = initialized });
                slot.* = try read(p.child, a, item, false, diagnostic);
                initialized += 1;
            }
            return out;
        },
        .@"union" => |u| {
            if (v != .object) return error.WrongType;
            const tag = v.object.get(comptime shape.discriminator(T)) orelse return error.MissingTag;
            if (tag != .string) return error.WrongType;
            inline for (u.field_names, u.field_types) |name, F| {
                if (std.mem.eql(u8, name, tag.string)) return @unionInit(T, name, try read(F, a, v, true, diagnostic));
            }
            return error.UnknownTag;
        },
        .@"struct" => |s| {
            if (v != .object) return error.WrongType;
            var out: T = undefined;
            var initialized: usize = 0;
            errdefer inline for (s.field_names, s.field_types, 0..) |name, F, i| {
                if (i < initialized) release(F, a, @field(out, name));
            };
            var consumed: usize = @intFromBool(tagged);
            inline for (s.field_names, s.field_types) |name, F| {
                errdefer if (diagnostic) |d| d.prepend(.{ .field = name });
                if (v.object.get(name)) |child| {
                    @field(out, name) = try read(F, a, child, false, diagnostic);
                    consumed += 1;
                } else if (comptime shape.field(T, name).required) {
                    return error.MissingField;
                } else @field(out, name) = null;
                initialized += 1;
            }
            if (consumed != v.object.count()) return error.UnknownField;
            return out;
        },
        else => unreachable,
    }
}
