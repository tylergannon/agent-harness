const std = @import("std");
const shape = @import("shape.zig");
const Json = std.json.Stringify;
const Text = []const u8;
const Tag = struct { key: Text, name: Text };

pub fn checkOptions(w: *Json) !void {
    if (w.options.emit_strings_as_arrays or w.options.emit_nonportable_numbers_as_strings)
        return error.IncompatibleWriter;
}

fn prop(w: *Json, key: Text, v: anytype) !void {
    try w.objectField(key);
    try w.write(v);
}

fn scalar(comptime T: type) ?Text {
    if (T == Text) return "string";
    return switch (@typeInfo(T)) {
        .int => "integer",
        .float => "number",
        .bool => "boolean",
        else => null,
    };
}

pub fn schema(comptime T: type, w: *Json, comptime doc: ?Text, comptime tag: ?Tag) Json.Error!void {
    try w.beginObject();
    const nullable = @typeInfo(T) == .optional;
    const Child = if (nullable) @typeInfo(T).optional.child else T;
    const is_union = @typeInfo(Child) == .@"union";
    const primitive = comptime scalar(Child);
    // For nullable objects, pass the field override to the non-null branch.
    if (!nullable or is_union or primitive != null) {
        const description: ?Text = comptime doc orelse shape.description(Child);
        if (description) |d| try prop(w, "description", d);
    }
    if (primitive) |kind| {
        if (nullable) try prop(w, "type", [_]Text{ kind, "null" }) else try prop(w, "type", kind);
    } else if (nullable or is_union) {
        try w.objectField("anyOf");
        try w.beginArray();
        if (is_union) {
            const u = @typeInfo(Child).@"union";
            inline for (u.field_names, u.field_types) |name, F|
                try schema(F, w, null, .{ .key = shape.discriminator(Child), .name = name });
        } else try schema(Child, w, doc, null);
        if (nullable) try w.write(.{ .type = "null" });
        try w.endArray();
    } else switch (@typeInfo(T)) {
        .pointer => |p| {
            try prop(w, "type", "array");
            try w.objectField("items");
            try schema(p.child, w, null, null);
        },
        .@"enum" => |e| {
            try prop(w, "type", "string");
            try prop(w, "enum", e.field_names);
        },
        .@"struct" => |s| {
            try prop(w, "type", "object");
            try w.objectField("properties");
            try w.beginObject();
            if (tag) |t| try prop(w, t.key, .{ .type = "string", .@"const" = t.name });
            inline for (s.field_names, s.field_types) |name, F| {
                try w.objectField(name);
                try schema(F, w, shape.field(T, name).description, null);
            }
            try w.endObject();
            try w.objectField("required");
            try w.beginArray();
            if (tag) |t| try w.write(t.key);
            inline for (s.field_names) |name| {
                if (comptime shape.field(T, name).required) try w.write(name);
            }
            try w.endArray();
            try prop(w, "additionalProperties", false);
        },
        else => unreachable,
    }
    try w.endObject();
}

pub fn value(comptime T: type, w: *Json, v: T, comptime tag: ?Tag) !void {
    if (T == Text) {
        if (!std.unicode.utf8ValidateSlice(v)) return error.InvalidUtf8;
        return w.write(v);
    }
    switch (@typeInfo(T)) {
        .int, .bool => try w.write(v),
        .float => {
            if (!std.math.isFinite(v)) return error.NonFinite;
            // Stringify.write widens f32 to f64 before formatting.
            try w.print("{d}", .{v});
        },
        .@"enum" => try w.write(@tagName(v)),
        .optional => |o| if (v) |x| try value(o.child, w, x, null) else try w.write(null),
        .pointer => |p| {
            try w.beginArray();
            for (v) |x| try value(p.child, w, x, null);
            try w.endArray();
        },
        .@"union" => switch (v) {
            inline else => |payload, k| try value(@TypeOf(payload), w, payload, .{ .key = shape.discriminator(T), .name = @tagName(k) }),
        },
        .@"struct" => |s| {
            try w.beginObject();
            if (tag) |t| try prop(w, t.key, t.name);
            inline for (s.field_names, s.field_types) |name, F| {
                const x = @field(v, name);
                if (comptime shape.field(T, name).required) {
                    try w.objectField(name);
                    try value(F, w, x, null);
                } else if (x) |present| {
                    try w.objectField(name);
                    try value(@TypeOf(present), w, present, null);
                }
            }
            try w.endObject();
        },
        else => unreachable,
    }
}
