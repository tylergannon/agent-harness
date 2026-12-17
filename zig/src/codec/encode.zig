//! Declaration-order JSON encoder with strict UTF-8, finiteness, and depth checks.
const std = @import("std");
const diag = @import("diag.zig");
const meta = @import("meta.zig");

const EncodeError = diag.EncodeError;

pub fn encode(comptime T: type, writer: *std.Io.Writer, value: T) EncodeError!void {
    try encodeValue(T, writer, value, 0);
}

pub fn writeJsonString(writer: *std.Io.Writer, s: []const u8) EncodeError!void {
    if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidText;
    try writeValidatedJsonString(writer, s);
}

pub fn writeValidatedJsonString(writer: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    try writer.writeByte('"');
    var start: usize = 0;
    for (s, 0..) |ch, i| {
        const esc: ?[]const u8 = switch (ch) {
            '"' => "\\\"",
            '\\' => "\\\\",
            0x08 => "\\b",
            0x0c => "\\f",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            else => null,
        };
        if (esc) |seq| {
            if (i > start) try writer.writeAll(s[start..i]);
            try writer.writeAll(seq);
            start = i + 1;
        } else if (ch < 0x20) {
            if (i > start) try writer.writeAll(s[start..i]);
            const hex = "0123456789abcdef";
            try writer.writeAll(&[_]u8{ '\\', 'u', '0', '0', hex[ch >> 4], hex[ch & 0x0f] });
            start = i + 1;
        }
    }
    if (start < s.len) try writer.writeAll(s[start..]);
    try writer.writeByte('"');
}

fn encodeStructFields(comptime S: type, writer: *std.Io.Writer, value: S, depth: usize, first_in: bool) EncodeError!void {
    comptime @setEvalBranchQuota(200_000);
    const sm = comptime meta.structMeta(S);
    const s = @typeInfo(S).@"struct";
    var first = first_in;
    inline for (s.field_names, s.field_types, 0..) |fname, F, i| {
        const fval = @field(value, fname);
        const emit = if (comptime !sm.fields[i].required) fval != null else true;
        if (emit) {
            if (!first) try writer.writeByte(',');
            first = false;
            try writeValidatedJsonString(writer, fname);
            try writer.writeByte(':');
            try encodeValue(F, writer, fval, depth);
        }
    }
}

fn encodeValue(comptime T: type, writer: *std.Io.Writer, value: T, depth: usize) EncodeError!void {
    switch (@typeInfo(T)) {
        .bool => try writer.writeAll(if (value) "true" else "false"),
        .int => try writer.print("{d}", .{value}),
        .float => {
            if (!std.math.isFinite(value)) return error.NonFinite;
            const a = @abs(value);
            if (a == 0.0 or (a >= 1e-4 and a < 1e15)) try writer.print("{d}", .{value}) else try writer.print("{e}", .{value});
        },
        .@"enum" => try writeValidatedJsonString(writer, @tagName(value)),
        .optional => |o| if (value) |v| try encodeValue(o.child, writer, v, depth) else try writer.writeAll("null"),
        .pointer => |p| {
            if (comptime meta.isText(T)) return writeJsonString(writer, value);
            if (depth >= diag.max_depth) return error.DepthLimit;
            try writer.writeByte('[');
            for (value, 0..) |item, i| {
                if (i != 0) try writer.writeByte(',');
                try encodeValue(p.child, writer, item, depth + 1);
            }
            try writer.writeByte(']');
        },
        .array => |a| {
            if (depth >= diag.max_depth) return error.DepthLimit;
            try writer.writeByte('[');
            for (value, 0..) |item, i| {
                if (i != 0) try writer.writeByte(',');
                try encodeValue(a.child, writer, item, depth + 1);
            }
            try writer.writeByte(']');
        },
        .@"struct" => {
            if (depth >= diag.max_depth) return error.DepthLimit;
            if (comptime meta.isMap(T)) {
                if (value.entries.len > T.max_entries) return error.MaxItemsExceeded;
                for (value.entries, 0..) |entry, i| {
                    if (!std.unicode.utf8ValidateSlice(entry.key)) return error.InvalidText;
                    for (value.entries[0..i]) |prev| {
                        if (prev.key.len == entry.key.len and std.mem.eql(u8, prev.key, entry.key)) {
                            return error.DuplicateKey;
                        }
                    }
                }
                try writer.writeByte('{');
                for (value.entries, 0..) |entry, i| {
                    if (i != 0) try writer.writeByte(',');
                    try writeValidatedJsonString(writer, entry.key);
                    try writer.writeByte(':');
                    try encodeValue(T.Value, writer, entry.value, depth + 1);
                }
                try writer.writeByte('}');
                return;
            }
            try writer.writeByte('{');
            try encodeStructFields(T, writer, value, depth + 1, true);
            try writer.writeByte('}');
        },
        .@"union" => {
            if (depth >= diag.max_depth) return error.DepthLimit;
            const um = comptime meta.unionMeta(T);
            try writer.writeByte('{');
            try writeValidatedJsonString(writer, um.discriminator);
            try writer.writeByte(':');
            switch (value) {
                inline else => |payload, tag| {
                    try writeValidatedJsonString(writer, @tagName(tag));
                    try encodeStructFields(@TypeOf(payload), writer, payload, depth + 1, false);
                },
            }
            try writer.writeByte('}');
        },
        else => unreachable,
    }
}
