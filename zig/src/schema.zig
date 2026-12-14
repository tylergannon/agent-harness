const std = @import("std");
const W = std.Io.Writer;
const facts = @import("facts.zig");
const Shape = facts.Shape;
const q = facts.quoted;
const Str = []const u8;
const Tag = struct { key: Str, name: Str };

fn object(comptime T: type, w: *W, comptime tag: ?Tag) W.Error!void {
    try w.writeAll(comptime "\"type\":\"object\",\"properties\":{");
    if (tag) |t| try w.writeAll(comptime q(t.key) ++ ":{\"const\":" ++ q(t.name) ++ "}");
    inline for (Shape(T).fields, 0..) |f, i| {
        try w.writeAll(comptime (if (i == 0 and tag == null) "" else ",") ++ f.token);
        try schema(f.T, w, f.description, null);
    }
    try w.writeAll(comptime "},\"required\":[");
    if (tag) |t| try w.writeAll(comptime q(t.key));
    comptime var comma = tag != null;
    inline for (Shape(T).fields) |f| if (f.required) {
        try w.writeAll(comptime (if (comma) "," else "") ++ q(f.name));
        comma = true;
    };
    try w.writeAll(comptime "],\"additionalProperties\":false");
}

pub fn write(comptime T: type, w: *W) W.Error!void {
    return schema(T, w, null, null);
}
fn schema(comptime T: type, w: *W, comptime description: ?Str, comptime tag: ?Tag) W.Error!void {
    const F = Shape(T);
    try w.writeByte('{');
    const desc: ?Str = description orelse F.description;
    if (desc) |s| try w.writeAll(comptime "\"description\":" ++ q(s) ++ ",");
    switch (F.kind) {
        .boolean => try w.writeAll(comptime "\"type\":\"boolean\""),
        .integer => try w.print("\"type\":\"integer\",\"minimum\":{d},\"maximum\":{d}", .{ std.math.minInt(T), std.math.maxInt(T) }),
        .float => try w.writeAll(comptime "\"type\":\"number\""),
        .text => try w.writeAll(comptime "\"type\":\"string\""),
        .enumeration => {
            try w.writeAll(comptime "\"type\":\"string\",\"enum\":[");
            inline for (F.names, 0..) |name, i| try w.writeAll(comptime (if (i == 0) "" else ",") ++ q(name));
            try w.writeByte(']');
        },
        .optional => {
            try w.writeAll(comptime "\"anyOf\":[");
            try write(F.child, w);
            try w.writeAll(comptime ",{\"type\":\"null\"}]");
        },
        .array, .list => {
            try w.writeAll(comptime "\"type\":\"array\",\"items\":");
            try write(F.child, w);
            if (F.kind == .array) try w.print(",\"minItems\":{d},\"maxItems\":{d}", .{ F.length, F.length });
        },
        .record => try object(T, w, tag),
        .tagged => {
            try w.writeAll(comptime "\"oneOf\":[");
            inline for (F.fields, 0..) |f, i| {
                if (i != 0) try w.writeByte(',');
                try schema(f.T, w, null, .{ .key = F.tag, .name = f.name });
            }
            try w.writeByte(']');
        },
    }
    try w.writeByte('}');
}
