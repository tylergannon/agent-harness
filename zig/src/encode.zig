const std = @import("std");
const W = std.Io.Writer;
const facts = @import("facts.zig");
const Shape = facts.Shape;
pub const Error = W.Error || error{ InvalidText, NonFinite };

fn string(w: *W, s: []const u8) Error!void {
    if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidText;
    try w.writeByte('"');
    var start: usize = 0;
    for (s, 0..) |b, i| {
        if (b >= 32 and b != '"' and b != '\\') continue;
        try w.writeAll(s[start..i]);
        const hex = "0123456789abcdef";
        switch (b) {
            '"', '\\' => try w.writeAll(&.{ '\\', b }),
            else => try w.writeAll(&.{ '\\', 'u', '0', '0', hex[b >> 4], hex[b & 15] }),
        }
        start = i + 1;
    }
    try w.writeAll(s[start..]);
    try w.writeByte('"');
}

fn fields(comptime T: type, w: *W, v: *const T, tagged: bool) Error!void {
    var comma = tagged;
    inline for (Shape(T).fields) |f| {
        const p = &@field(v, f.name);
        if (f.required or p.* != null) {
            if (comma) try w.writeAll("," ++ f.token) else try w.writeAll(f.token);
            comma = true;
            try write(f.T, w, p);
        }
    }
    try w.writeByte('}');
}

pub fn write(comptime T: type, w: *W, v: *const T) Error!void {
    const F = Shape(T);
    switch (F.kind) {
        .boolean => try w.writeAll(if (v.*) "true" else "false"),
        .integer => try w.print("{d}", .{v.*}),
        .float => {
            if (!std.math.isFinite(v.*)) return error.NonFinite;
            if (v.* == 0) {
                const bits: @Int(.unsigned, @bitSizeOf(T)) = @bitCast(v.*);
                try w.writeAll(if (bits == 0) "0" else "-0");
            } else try w.print("{e}", .{v.*});
        },
        .text => try string(w, v.*),
        .enumeration => inline for (F.names) |name| {
            if (v.* == @field(T, name)) return w.writeAll(comptime facts.quoted(name));
        },
        .optional => if (v.*) |*p| try write(F.child, w, p) else try w.writeAll("null"),
        .array, .list => {
            try w.writeByte('[');
            const items = if (F.kind == .array) v else v.*;
            for (items, 0..) |*item, i| {
                if (i != 0) try w.writeByte(',');
                try write(F.child, w, item);
            }
            try w.writeByte(']');
        },
        .record => {
            try w.writeByte('{');
            try fields(T, w, v, false);
        },
        .tagged => inline for (F.fields) |f| {
            if (v.* == @field(F.Tag, f.name)) {
                try w.writeAll(comptime "{" ++ facts.quoted(F.tag) ++ ":" ++ facts.quoted(f.name));
                return fields(f.T, w, &@field(v, f.name), true);
            }
        },
    }
}
