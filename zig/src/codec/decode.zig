//! Pass-1 measurement, unified fixed/pass-2 value decoding, and bounded union probing.
const std = @import("std");
const diag = @import("diag.zig");
const meta = @import("meta.zig");
const workspace = @import("workspace.zig");
const cursor = @import("cursor.zig");
const number = @import("number.zig");

const Cursor = cursor.Cursor;
const DecodeError = diag.DecodeError;

pub fn decodeFixedRoot(comptime T: type, input: []const u8, name_buf: []u8, diagnostic: ?*diag.Diagnostic) DecodeError!T {
    var c: Cursor = .{ .input = input, .diag = diagnostic };
    var ctx: workspace.ConstructCtx(u8) = .{
        .facts = &.{},
        .name_buf = name_buf,
        .cursors = .{},
        .probe_remaining = workspace.probeBudget(input.len),
    };
    var out: T = undefined;
    try decodeValue(T, true, null, &c, &ctx, &out);
    try c.finish();
    return out;
}

/// 1-pass zero-alloc fast path when a root union's first key is the discriminator
/// and selects a fixed-shape arm. Never writes `diagnostic` on speculative fallback.
pub fn tryDecodeFixedUnionRoot(comptime T: type, input: []const u8, name_buf: []u8, diagnostic: ?*diag.Diagnostic) DecodeError!?T {
    const u = @typeInfo(T).@"union";
    const um = comptime meta.unionMeta(T);
    var look: Cursor = .{ .input = input, .diag = null };
    if (!look.takeByte('{')) return null;
    if (!tryAdvanceTagFirst(&look, um.discriminator, name_buf)) return null;
    const tag_res = look.readKey(name_buf) catch return null;
    if (tag_res != .ok) return null;

    inline for (u.field_names, u.field_types) |arm_name, Arm| {
        if (cursor.eqlLiteral(arm_name, tag_res.ok)) {
            if (comptime !meta.isFixedShape(Arm)) return null;
            look.diag = diagnostic;
            var ctx: workspace.ConstructCtx(u8) = .{
                .facts = &.{},
                .name_buf = name_buf,
                .cursors = .{},
                .depth = 1,
                .probe_remaining = workspace.probeBudget(input.len),
            };
            var arm_val: Arm = undefined;
            try decodeStructBody(Arm, true, um.discriminator, arm_name, true, &look, &ctx, &arm_val);
            try look.finish();
            return @unionInit(T, arm_name, arm_val);
        }
    }
    return null;
}

pub fn measureRoot(comptime T: type, input: []const u8, ctx: anytype, diagnostic: ?*diag.Diagnostic) DecodeError!void {
    var c: Cursor = .{ .input = input, .diag = diagnostic };
    try measure(T, null, &c, ctx);
    try c.finish();
}

pub fn constructRoot(comptime T: type, input: []const u8, ctx: anytype, diagnostic: ?*diag.Diagnostic) DecodeError!T {
    var c: Cursor = .{ .input = input, .diag = diagnostic };
    var out: T = undefined;
    try decodeValue(T, false, null, &c, ctx, &out);
    try c.finish();
    try ctx.finish();
    return out;
}

fn tryAdvanceTagFirst(c: *Cursor, comptime disc: []const u8, name_buf: []u8) bool {
    var look = c.*;
    look.diag = null;
    const key_res = look.readKey(name_buf) catch return false;
    if (key_res == .ok and cursor.eqlLiteral(disc, key_res.ok) and look.takeByte(':')) {
        c.pos = look.pos;
        return true;
    }
    return false;
}

fn readUnionTag(comptime U: type, comptime disc: []const u8, c: *Cursor, name_buf: []u8) DecodeError!usize {
    var f: diag.Frame = .{ .parent = c.frame, .segment = .{ .field = disc } };
    c.frame = &f;
    defer c.frame = f.parent;
    _ = try c.peek();
    const tag_start = c.pos;
    const tag_res = try c.readKey(name_buf);
    if (tag_res != .ok) return c.fail(error.UnknownTag, tag_start);
    inline for (@typeInfo(U).@"union".field_names, 0..) |name, k| {
        if (cursor.eqlLiteral(name, tag_res.ok)) return k;
    }
    return c.fail(error.UnknownTag, tag_start);
}

/// Bounded local union discriminator probe (starts right after `{`).
/// Enforces full top-level `,`/`:` punctuation, `max_depth - ctx.depth`, and `probe_budget`,
/// stopping immediately upon finding the first valid discriminator.
fn probeUnion(comptime U: type, c: *Cursor, ctx: anytype) DecodeError!usize {
    const um = comptime meta.unionMeta(U);
    const remaining_depth = diag.max_depth - ctx.depth;
    var look = c.*;
    var first = true;
    while (true) {
        const loop_start = look.pos;
        const ch = try look.peek();
        if (ch == '}') return look.failAt(error.MissingKey, look.pos, .{ .field = um.discriminator });
        if (!first) {
            if (ch != ',') return look.fail(error.Syntax, look.pos);
            look.pos += 1;
        }
        first = false;
        const key_res = try look.readKey(ctx.name_buf);
        try look.consumeByte(':');
        try ctx.spendProbe(look.pos - loop_start);
        if (key_res == .ok and cursor.eqlLiteral(um.discriminator, key_res.ok)) {
            const val_start = look.pos;
            const k = try readUnionTag(U, um.discriminator, &look, ctx.name_buf);
            try ctx.spendProbe(look.pos - val_start);
            return k;
        }
        try look.skipValue(ctx, remaining_depth);
    }
}

fn selectUnionArm(comptime U: type, comptime disc: []const u8, c: *Cursor, ctx: anytype, after_brace: usize) DecodeError!struct { k: usize, tag_first: bool } {
    if (tryAdvanceTagFirst(c, disc, ctx.name_buf)) {
        return .{ .k = try readUnionTag(U, disc, c, ctx.name_buf), .tag_first = true };
    }
    c.pos = after_brace;
    const found = try probeUnion(U, c, ctx);
    c.pos = after_brace;
    return .{ .k = found, .tag_first = false };
}

fn measure(comptime T: type, comptime max_items: ?usize, c: *Cursor, ctx: anytype) DecodeError!void {
    switch (@typeInfo(T)) {
        .bool, .int, .float => try c.skipScalarToken(),
        .@"enum" => try c.stringBoundary(),
        .optional => |o| if (!c.takeNull()) try measure(o.child, max_items, c, ctx),
        .pointer => |p| {
            if (comptime meta.isText(T)) {
                try ctx.buckets.addText(try c.measureString());
                return;
            }
            if (ctx.depth >= diag.max_depth) return error.DepthLimit;
            const E = p.child;
            if (comptime max_items == null and meta.isFlatScalar(E)) {
                const n = try c.countNumericArray();
                try ctx.append(n);
                try ctx.buckets.add(E, n);
                return;
            }
            if (comptime max_items == null and meta.isFixedStructForSimd(E)) {
                const n = try c.countNestedArray(diag.max_depth - ctx.depth);
                try ctx.append(n);
                try ctx.buckets.add(E, n);
                return;
            }
            try c.consumeByte('[');
            ctx.depth += 1;
            defer ctx.depth -= 1;
            const slot = try ctx.open();
            var n: usize = 0;
            while (!c.takeByte(']')) : (n += 1) {
                if (n != 0) try c.consumeByte(',');
                if (try c.peek() == ']') return c.fail(error.Syntax, c.pos);
                if (comptime max_items != null) {
                    if (n >= max_items.?) return c.failAt(error.MaxItemsExceeded, c.pos, .{ .index = n });
                }
                var f: diag.Frame = .{ .parent = c.frame, .segment = .{ .index = n } };
                c.frame = &f;
                defer c.frame = f.parent;
                try measure(E, null, c, ctx);
            }
            try ctx.patch(slot, n);
            try ctx.buckets.add(E, n);
        },
        .array => |a| {
            if (ctx.depth >= diag.max_depth) return error.DepthLimit;
            try c.consumeByte('[');
            ctx.depth += 1;
            defer ctx.depth -= 1;
            var n: usize = 0;
            while (!c.takeByte(']')) : (n += 1) {
                if (n != 0) try c.consumeByte(',');
                if (try c.peek() == ']') return c.fail(error.Syntax, c.pos);
                if (n >= a.len) return c.failAt(error.InvalidLength, c.pos, .{ .index = n });
                var f: diag.Frame = .{ .parent = c.frame, .segment = .{ .index = n } };
                c.frame = &f;
                defer c.frame = f.parent;
                try measure(a.child, null, c, ctx);
            }
            if (n != a.len) return c.fail(error.InvalidLength, c.pos - 1);
        },
        .@"struct" => {
            if (ctx.depth >= diag.max_depth) return error.DepthLimit;
            try c.consumeByte('{');
            ctx.depth += 1;
            defer ctx.depth -= 1;
            if (comptime meta.isMap(T)) {
                try measureMapBody(T, c, ctx);
            } else {
                try measureStructBody(T, null, false, c, ctx);
            }
        },
        .@"union" => |u| {
            if (ctx.depth >= diag.max_depth) return error.DepthLimit;
            const um = comptime meta.unionMeta(T);
            try c.consumeByte('{');
            ctx.depth += 1;
            defer ctx.depth -= 1;
            const sel = try selectUnionArm(T, um.discriminator, c, ctx, c.pos);
            try ctx.append(sel.k);
            inline for (u.field_types, 0..) |Arm, arm_i| {
                if (sel.k == arm_i) {
                    try measureStructBody(Arm, um.discriminator, sel.tag_first, c, ctx);
                    return;
                }
            }
            unreachable;
        },
        else => unreachable,
    }
}

fn checkRequired(comptime sm: meta.StructMeta, comptime Mask: type, comptime Shift: type, seen: Mask, close_pos: usize, c: *const Cursor) DecodeError!void {
    const req_mask: Mask = comptime blk: {
        var m: Mask = 0;
        for (sm.fields, 0..) |fm, i| if (fm.required) {
            m |= @as(Mask, 1) << @as(Shift, i);
        };
        break :blk m;
    };
    if ((seen & req_mask) != req_mask) {
        inline for (sm.fields, 0..) |fm, i| {
            if (comptime fm.required) {
                if (seen & (@as(Mask, 1) << @as(Shift, i)) == 0) {
                    return c.failAt(error.MissingKey, close_pos, .{ .field = fm.name });
                }
            }
        }
    }
}

fn measureMapBody(comptime M: type, c: *Cursor, ctx: anytype) DecodeError!void {
    const slot = try ctx.open();
    var n: usize = 0;
    while (!c.takeByte('}')) : (n += 1) {
        if (n != 0) try c.consumeByte(',');
        const ch = try c.peek();
        if (ch == '}') return c.fail(error.Syntax, c.pos);
        const key_start = c.pos;
        if (ch != '"') return c.fail(error.Syntax, key_start);
        if (n >= M.max_entries) return c.failAt(error.MaxItemsExceeded, key_start, .{ .index = n });
        var f: diag.Frame = .{ .parent = c.frame, .segment = .{ .index = n } };
        c.frame = &f;
        defer c.frame = f.parent;
        const key_len = try c.measureString();
        try ctx.buckets.addText(key_len);
        try c.consumeByte(':');
        try measure(M.Value, null, c, ctx);
    }
    try ctx.patch(slot, n);
    try ctx.buckets.add(M.Entry, n);
}

fn measureStructBody(comptime S: type, comptime disc_key: ?[]const u8, tag_already_seen: bool, c: *Cursor, ctx: anytype) DecodeError!void {
    comptime @setEvalBranchQuota(200_000);
    const sm = comptime meta.structMeta(S);
    const s = @typeInfo(S).@"struct";
    const has_tag = disc_key != null;
    const bit_count = s.field_names.len + @intFromBool(has_tag);
    const Mask = if (bit_count == 0) u0 else @Int(.unsigned, bit_count);
    const Shift = if (bit_count == 0) u0 else std.math.Log2Int(Mask);

    var seen: Mask = 0;
    if (comptime has_tag) {
        if (tag_already_seen) seen |= @as(Mask, 1) << @as(Shift, s.field_names.len);
    }
    var need_comma = tag_already_seen;

    members: while (!c.takeByte('}')) {
        if (need_comma) try c.consumeByte(',');
        need_comma = true;
        _ = try c.peek();
        const key_start = c.pos;
        const key_res = try c.readKey(ctx.name_buf);
        if (key_res != .ok) return c.fail(error.UnknownKey, key_start);
        try c.consumeByte(':');

        if (comptime has_tag) {
            if (cursor.eqlLiteral(disc_key.?, key_res.ok)) {
                const tag_bit = @as(Mask, 1) << @as(Shift, s.field_names.len);
                if (seen & tag_bit != 0) return c.failAt(error.DuplicateKey, key_start, .{ .field = disc_key.? });
                seen |= tag_bit;
                var f: diag.Frame = .{ .parent = c.frame, .segment = .{ .field = disc_key.? } };
                c.frame = &f;
                defer c.frame = f.parent;
                try c.stringBoundary();
                continue :members;
            }
        }
        inline for (s.field_names, s.field_types, 0..) |fname, F, i| {
            if (cursor.eqlLiteral(fname, key_res.ok)) {
                const bit = @as(Mask, 1) << @as(Shift, i);
                if (seen & bit != 0) return c.failAt(error.DuplicateKey, key_start, .{ .field = fname });
                seen |= bit;
                var f: diag.Frame = .{ .parent = c.frame, .segment = .{ .field = fname } };
                c.frame = &f;
                defer c.frame = f.parent;
                try measure(F, sm.fields[i].max_items, c, ctx);
                continue :members;
            }
        }
        return c.fail(error.UnknownKey, key_start);
    }

    const close_pos = c.pos - 1;
    if (comptime has_tag) {
        if (seen & (@as(Mask, 1) << @as(Shift, s.field_names.len)) == 0) {
            return c.failAt(error.MissingKey, close_pos, .{ .field = disc_key.? });
        }
    }
    if (comptime bit_count > 0) try checkRequired(sm, Mask, Shift, seen, close_pos, c);
}

fn decodeValue(comptime T: type, comptime fixed_only: bool, comptime max_items: ?usize, c: *Cursor, ctx: anytype, out: *T) DecodeError!void {
    switch (@typeInfo(T)) {
        .bool => out.* = try c.readBool(),
        .int => {
            const tok = try c.readRawNumber();
            out.* = number.parseInt(T, tok.raw) catch |err| return c.fail(err, tok.start);
        },
        .float => {
            const tok = try c.readRawNumber();
            out.* = number.parseFloat(T, tok.raw) catch |err| return c.fail(err, tok.start);
        },
        .@"enum" => |e| {
            _ = try c.peek();
            const start = c.pos;
            const res = try c.readKey(ctx.name_buf);
            if (res != .ok) return c.fail(error.UnknownEnum, start);
            inline for (e.field_names) |ename| {
                if (cursor.eqlLiteral(ename, res.ok)) {
                    out.* = @field(T, ename);
                    return;
                }
            }
            return c.fail(error.UnknownEnum, start);
        },
        .optional => |o| {
            if (c.takeNull()) {
                out.* = null;
                return;
            }
            var tmp: o.child = undefined;
            try decodeValue(o.child, fixed_only, max_items, c, ctx, &tmp);
            out.* = tmp;
        },
        .pointer => |p| {
            if (comptime fixed_only) unreachable;
            if (comptime meta.isText(T)) {
                const decoded = try c.deliverString(ctx.cursors.text);
                ctx.cursors.text = ctx.cursors.text[decoded.len..];
                out.* = decoded;
                return;
            }
            if (ctx.depth >= diag.max_depth) return error.DepthLimit;
            try c.consumeByte('[');
            ctx.depth += 1;
            defer ctx.depth -= 1;
            const rows = try ctx.cursors.claim(p.child, try ctx.readFact());
            var i: usize = 0;
            while (!c.takeByte(']')) : (i += 1) {
                if (i != 0) try c.consumeByte(',');
                if (try c.peek() == ']') return c.fail(error.Syntax, c.pos);
                if (i >= rows.len) return c.failAt(error.Syntax, c.pos, .{ .index = i });
                var f: diag.Frame = .{ .parent = c.frame, .segment = .{ .index = i } };
                c.frame = &f;
                defer c.frame = f.parent;
                try decodeValue(p.child, false, null, c, ctx, &rows[i]);
            }
            if (i != rows.len) return c.fail(error.Syntax, c.pos - 1);
            out.* = rows;
        },
        .array => |a| {
            if (ctx.depth >= diag.max_depth) return error.DepthLimit;
            try c.consumeByte('[');
            ctx.depth += 1;
            defer ctx.depth -= 1;
            var i: usize = 0;
            while (!c.takeByte(']')) : (i += 1) {
                if (i != 0) try c.consumeByte(',');
                if (try c.peek() == ']') return c.fail(error.Syntax, c.pos);
                if (i >= a.len) return c.failAt(error.InvalidLength, c.pos, .{ .index = i });
                var f: diag.Frame = .{ .parent = c.frame, .segment = .{ .index = i } };
                c.frame = &f;
                defer c.frame = f.parent;
                try decodeValue(a.child, fixed_only, null, c, ctx, &out.*[i]);
            }
            if (i != a.len) return c.fail(error.InvalidLength, c.pos - 1);
        },
        .@"struct" => {
            if (ctx.depth >= diag.max_depth) return error.DepthLimit;
            try c.consumeByte('{');
            ctx.depth += 1;
            defer ctx.depth -= 1;
            if (comptime meta.isMap(T)) {
                if (comptime fixed_only) unreachable;
                try decodeMapBody(T, c, ctx, out);
            } else {
                try decodeStructBody(T, fixed_only, null, null, false, c, ctx, out);
            }
        },
        .@"union" => |u| {
            if (ctx.depth >= diag.max_depth) return error.DepthLimit;
            const um = comptime meta.unionMeta(T);
            try c.consumeByte('{');
            ctx.depth += 1;
            defer ctx.depth -= 1;
            const sel = if (comptime fixed_only)
                try selectUnionArm(T, um.discriminator, c, ctx, c.pos)
            else
                .{ .k = try ctx.readFact(), .tag_first = false };
            if (sel.k >= u.field_names.len) return error.Inconsistent;
            inline for (u.field_names, u.field_types, 0..) |arm_name, Arm, arm_i| {
                if (sel.k == arm_i) {
                    out.* = @unionInit(T, arm_name, undefined);
                    try decodeStructBody(Arm, fixed_only, um.discriminator, arm_name, sel.tag_first, c, ctx, &@field(out.*, arm_name));
                    return;
                }
            }
            unreachable;
        },
        else => unreachable,
    }
}

fn decodeMapBody(comptime M: type, c: *Cursor, ctx: anytype, out: *M) DecodeError!void {
    const count = try ctx.readFact();
    if (count > M.max_entries) return error.Inconsistent;
    const entries = try ctx.cursors.claim(M.Entry, count);
    var i: usize = 0;
    while (!c.takeByte('}')) : (i += 1) {
        if (i != 0) try c.consumeByte(',');
        const ch = try c.peek();
        if (ch == '}') return c.fail(error.Syntax, c.pos);
        if (i >= entries.len) return error.Inconsistent;
        const key_start = c.pos;
        var f: diag.Frame = .{ .parent = c.frame, .segment = .{ .index = i } };
        c.frame = &f;
        defer c.frame = f.parent;
        const key = try c.deliverString(ctx.cursors.text);
        ctx.cursors.text = ctx.cursors.text[key.len..];
        for (entries[0..i]) |prev| {
            if (prev.key.len == key.len and std.mem.eql(u8, prev.key, key)) {
                return c.fail(error.DuplicateKey, key_start);
            }
        }
        try c.consumeByte(':');
        entries[i].key = key;
        try decodeValue(M.Value, false, null, c, ctx, &entries[i].value);
    }
    if (i != entries.len) return error.Inconsistent;
    out.* = .{ .entries = entries };
}

fn decodeStructBody(
    comptime S: type,
    comptime fixed_only: bool,
    comptime disc_key: ?[]const u8,
    comptime expected_tag: ?[]const u8,
    tag_already_seen: bool,
    c: *Cursor,
    ctx: anytype,
    out: *S,
) DecodeError!void {
    comptime @setEvalBranchQuota(200_000);
    const sm = comptime meta.structMeta(S);
    const s = @typeInfo(S).@"struct";
    const has_tag = disc_key != null;
    const bit_count = s.field_names.len + @intFromBool(has_tag);
    const Mask = if (bit_count == 0) u0 else @Int(.unsigned, bit_count);
    const Shift = if (bit_count == 0) u0 else std.math.Log2Int(Mask);

    var seen: Mask = 0;
    if (comptime has_tag) {
        if (tag_already_seen) seen |= @as(Mask, 1) << @as(Shift, s.field_names.len);
    }
    var need_comma = tag_already_seen;

    members: while (!c.takeByte('}')) {
        if (need_comma) try c.consumeByte(',');
        need_comma = true;
        _ = try c.peek();
        const key_start = c.pos;
        const key_res = try c.readKey(ctx.name_buf);
        if (key_res != .ok) return c.fail(error.UnknownKey, key_start);
        try c.consumeByte(':');

        if (comptime has_tag) {
            if (cursor.eqlLiteral(disc_key.?, key_res.ok)) {
                const tag_bit = @as(Mask, 1) << @as(Shift, s.field_names.len);
                if (seen & tag_bit != 0) return c.failAt(error.DuplicateKey, key_start, .{ .field = disc_key.? });
                seen |= tag_bit;
                var f: diag.Frame = .{ .parent = c.frame, .segment = .{ .field = disc_key.? } };
                c.frame = &f;
                defer c.frame = f.parent;
                const tag_res = try c.readKey(ctx.name_buf);
                if (tag_res != .ok or !cursor.eqlLiteral(expected_tag.?, tag_res.ok)) return error.Inconsistent;
                continue :members;
            }
        }
        inline for (s.field_names, s.field_types, 0..) |fname, F, i| {
            if (cursor.eqlLiteral(fname, key_res.ok)) {
                const bit = @as(Mask, 1) << @as(Shift, i);
                if (seen & bit != 0) return c.failAt(error.DuplicateKey, key_start, .{ .field = fname });
                seen |= bit;
                var f: diag.Frame = .{ .parent = c.frame, .segment = .{ .field = fname } };
                c.frame = &f;
                defer c.frame = f.parent;
                try decodeValue(F, fixed_only, sm.fields[i].max_items, c, ctx, &@field(out.*, fname));
                continue :members;
            }
        }
        return c.fail(error.UnknownKey, key_start);
    }

    const close_pos = c.pos - 1;
    if (comptime has_tag) {
        if (seen & (@as(Mask, 1) << @as(Shift, s.field_names.len)) == 0) {
            return c.failAt(error.MissingKey, close_pos, .{ .field = disc_key.? });
        }
    }
    if (comptime bit_count > 0) {
        try checkRequired(sm, Mask, Shift, seen, close_pos, c);
        inline for (sm.fields, 0..) |fm, i| {
            if (comptime !fm.required) {
                if (seen & (@as(Mask, 1) << @as(Shift, i)) == 0) @field(out.*, fm.name) = null;
            }
        }
    }
}
