//! Closed JSON Schema writer with `$defs`/`$ref` for recursive types and `SchemaOptions`.
const std = @import("std");
const meta = @import("meta.zig");
const encode = @import("encode.zig");

const WriterError = std.Io.Writer.Error;

pub fn writeSchema(comptime T: type, comptime info: meta.TypeInfo, writer: *std.Io.Writer, options: meta.SchemaOptions) WriterError!void {
    try writer.writeByte('{');
    if (comptime info.defName(T)) |name| {
        try writer.writeAll("\"$ref\":\"#/$defs/");
        try writer.writeAll(name);
        try writer.writeByte('"');
    } else {
        try writeSchemaBody(T, info, null, null, writer, options);
    }
    if (comptime info.defs.len > 0) {
        try writer.writeAll(",\"$defs\":{");
        inline for (info.defs, 0..) |entry, i| {
            if (i != 0) try writer.writeByte(',');
            try encode.writeValidatedJsonString(writer, entry.name);
            try writer.writeAll(":{");
            try writeSchemaBody(entry.Type, info, null, null, writer, options);
            try writer.writeByte('}');
        }
        try writer.writeByte('}');
    }
    try writer.writeByte('}');
}

fn writeDesc(writer: *std.Io.Writer, comptime desc: ?[]const u8) WriterError!void {
    if (comptime desc) |d| {
        try writer.writeAll("\"description\":");
        try encode.writeValidatedJsonString(writer, d);
        try writer.writeByte(',');
    }
}

fn writeNode(comptime T: type, comptime info: meta.TypeInfo, comptime field_desc: ?[]const u8, comptime max_items: ?usize, writer: *std.Io.Writer, options: meta.SchemaOptions) WriterError!void {
    try writer.writeByte('{');
    if (comptime info.defName(T)) |name| {
        try writer.writeAll("\"$ref\":\"#/$defs/");
        try writer.writeAll(name);
        try writer.writeByte('"');
        if (comptime field_desc) |d| {
            try writer.writeAll(",\"description\":");
            try encode.writeValidatedJsonString(writer, d);
        }
    } else {
        try writeSchemaBody(T, info, field_desc, max_items, writer, options);
    }
    try writer.writeByte('}');
}

fn writeStructBody(comptime S: type, comptime info: meta.TypeInfo, comptime disc_key: ?[]const u8, comptime disc_val: ?[]const u8, comptime extra_desc: ?[]const u8, writer: *std.Io.Writer, options: meta.SchemaOptions) WriterError!void {
    comptime @setEvalBranchQuota(200_000);
    const sm = comptime meta.structMeta(S);
    const s = @typeInfo(S).@"struct";
    try writeDesc(writer, extra_desc orelse sm.description);
    try writer.writeAll("\"type\":\"object\",\"properties\":{");
    var first_prop = true;
    if (comptime disc_key) |dk| {
        try encode.writeValidatedJsonString(writer, dk);
        try writer.writeAll(":{\"type\":\"string\",\"const\":");
        try encode.writeValidatedJsonString(writer, disc_val.?);
        try writer.writeByte('}');
        first_prop = false;
    }
    inline for (s.field_names, s.field_types, 0..) |fname, F, i| {
        if (!first_prop) try writer.writeByte(',');
        first_prop = false;
        try encode.writeValidatedJsonString(writer, fname);
        try writer.writeByte(':');
        try writeNode(F, info, sm.fields[i].description, sm.fields[i].max_items, writer, options);
    }
    try writer.writeAll("},\"required\":[");
    var first_req = true;
    if (comptime disc_key) |dk| {
        try encode.writeValidatedJsonString(writer, dk);
        first_req = false;
    }
    inline for (sm.fields) |fm| {
        if (comptime fm.required) {
            if (!first_req) try writer.writeByte(',');
            first_req = false;
            try encode.writeValidatedJsonString(writer, fm.name);
        }
    }
    try writer.writeAll("],\"additionalProperties\":false");
}

fn writeSchemaBody(comptime T: type, comptime info: meta.TypeInfo, comptime field_desc: ?[]const u8, comptime max_items: ?usize, writer: *std.Io.Writer, options: meta.SchemaOptions) WriterError!void {
    switch (@typeInfo(T)) {
        .bool => {
            try writeDesc(writer, field_desc);
            try writer.writeAll("\"type\":\"boolean\"");
        },
        .int => {
            try writeDesc(writer, field_desc);
            try writer.print("\"type\":\"integer\",\"minimum\":{d},\"maximum\":{d}", .{ std.math.minInt(T), std.math.maxInt(T) });
        },
        .float => {
            try writeDesc(writer, field_desc);
            try writer.writeAll("\"type\":\"number\"");
        },
        .@"enum" => |e| {
            try writeDesc(writer, field_desc orelse comptime meta.enumMeta(T).description);
            try writer.writeAll("\"type\":\"string\",\"enum\":[");
            inline for (e.field_names, 0..) |ename, i| {
                if (i != 0) try writer.writeByte(',');
                try encode.writeValidatedJsonString(writer, ename);
            }
            try writer.writeByte(']');
        },
        .optional => |o| {
            try writeDesc(writer, field_desc);
            try writer.writeAll("\"anyOf\":[");
            try writeNode(o.child, info, null, max_items, writer, options);
            try writer.writeAll(",{\"type\":\"null\"}]");
        },
        .pointer => |p| {
            try writeDesc(writer, field_desc);
            if (comptime meta.isText(T)) {
                try writer.writeAll("\"type\":\"string\"");
                return;
            }
            try writer.writeAll("\"type\":\"array\",\"items\":");
            try writeNode(p.child, info, null, null, writer, options);
            if (comptime max_items) |lim| {
                if (options.emit_max_items) try writer.print(",\"maxItems\":{d}", .{lim});
            }
        },
        .array => |a| {
            try writeDesc(writer, field_desc);
            try writer.writeAll("\"type\":\"array\",\"items\":");
            try writeNode(a.child, info, null, null, writer, options);
            try writer.print(",\"minItems\":{d},\"maxItems\":{d}", .{ a.len, a.len });
        },
        .@"struct" => {
            if (comptime meta.isMap(T)) {
                try writeDesc(writer, field_desc);
                try writer.writeAll("\"type\":\"object\",\"additionalProperties\":");
                try writeNode(T.Value, info, null, null, writer, options);
            } else {
                try writeStructBody(T, info, null, null, field_desc, writer, options);
            }
        },
        .@"union" => |u| {
            const um = comptime meta.unionMeta(T);
            try writeDesc(writer, field_desc orelse um.description);
            try writer.writeAll("\"oneOf\":[");
            inline for (u.field_names, u.field_types, 0..) |arm_name, Arm, i| {
                if (i != 0) try writer.writeByte(',');
                try writer.writeByte('{');
                try writeStructBody(Arm, info, um.discriminator, arm_name, null, writer, options);
                try writer.writeByte('}');
            }
            try writer.writeByte(']');
        },
        else => unreachable,
    }
}
