//! Pass-1 measurement, unified fixed/pass-2 value decoding, 1-pass text-only fast path,
//! and bounded union probing.
//!
//! Attributions:
//! - Predictive `next_field` whole-token key matching (`"\"field\":"`) and combined
//!   `firstItem`/`nextItem` container loops adapted from `lalinsky/json.zig` (`443bd1c3`,
//!   `src/decode.zig:L473-L493`, `L1170-L1196`).
//! - Comptime `Cursor(track_diag)` specialization + leaf `diag.Frame` elision eliminates
//!   diagnostic pointer and frame-linking overhead when `diagnostic == null` and on all
//!   happy-path leaf values.
const std = @import("std");
const diag = @import("diag.zig");
const meta = @import("meta.zig");
const workspace = @import("workspace.zig");
const cursor = @import("cursor.zig");
const number = @import("number.zig");

const Cursor = cursor.Cursor;
const DecodeError = diag.DecodeError;

fn escapedJsonBody(comptime name: []const u8) []const u8 {
    return comptime blk: {
        var out: []const u8 = "";
        for (name) |ch| {
            out = out ++ switch (ch) {
                '"' => "\\\"",
                '\\' => "\\\\",
                0x08 => "\\b",
                0x0c => "\\f",
                '\n' => "\\n",
                '\r' => "\\r",
                '\t' => "\\t",
                0x00...0x07, 0x0b, 0x0e...0x1f => std.fmt.comptimePrint("\\u{x:0>4}", .{ch}),
                else => &[_]u8{ch},
            };
        }
        break :blk out;
    };
}

fn comptimeFieldToken(comptime name: []const u8) []const u8 {
    return comptime "\"" ++ escapedJsonBody(name) ++ "\":";
}

fn comptimeCommaFieldToken(comptime name: []const u8) []const u8 {
    return comptime ",\"" ++ escapedJsonBody(name) ++ "\":";
}

fn comptimeStringToken(comptime name: []const u8) []const u8 {
    return comptime "\"" ++ escapedJsonBody(name) ++ "\"";
}

const straight_line_max_fields: usize = 16;

fn prefixMask(comptime Mask: type, comptime Shift: type, comptime count: usize, comptime extra_bit: ?usize) Mask {
    return comptime blk: {
        var m: Mask = 0;
        for (0..count) |j| m |= @as(Mask, 1) << @as(Shift, j);
        if (extra_bit) |eb| m |= @as(Mask, 1) << @as(Shift, eb);
        break :blk m;
    };
}

fn nameLenRange(comptime names: []const [:0]const u8) struct { min: usize, max: usize } {
    var min_len: usize = std.math.maxInt(usize);
    var max_len: usize = 0;
    for (names) |n| {
        if (n.len < min_len) min_len = n.len;
        if (n.len > max_len) max_len = n.len;
    }
    return .{ .min = min_len, .max = max_len };
}

fn indicesWithLen(comptime names: []const [:0]const u8, comptime target_len: usize) []const usize {
    var count: usize = 0;
    for (names) |n| {
        if (n.len == target_len) count += 1;
    }
    var buf: [count]usize = undefined;
    var k: usize = 0;
    for (names, 0..) |n, i| {
        if (n.len == target_len) {
            buf[k] = i;
            k += 1;
        }
    }
    const frozen = buf;
    return &frozen;
}

/// Matches `key` (exact comptime length `len`) against candidate indices `matching` into `names`.
/// - Small buckets (`<= 4`): inline `eqlComptimeBytes` checks.
/// - `> 4` keys with `len <= 8`: switches on the packed `@Int(.unsigned, len * 8)` word via a
///   comptime non-exhaustive `@Enum`, lowering to a jump table or binary search (O(1)–O(log N)).
/// - `> 4` keys with `len > 8`: picks the most discriminating 8-byte window at comptime,
///   switches on that `u64` word, and verifies the full key with `eqlComptimeBytes`.
inline fn packBytes(comptime Word: type, comptime n: usize, bytes: []const u8) Word {
    return @bitCast(bytes[0..n].*);
}

inline fn matchLenBucket(
    comptime names: []const [:0]const u8,
    comptime len: usize,
    comptime matching: []const usize,
    key: *const [len]u8,
) ?usize {
    comptime @setEvalBranchQuota(2_000_000);
    if (comptime matching.len == 0) return null;
    if (comptime matching.len <= 4) {
        inline for (matching) |idx| {
            if (cursor.eqlComptimeBytes(names[idx], key)) return idx;
        }
        return null;
    }

    if (comptime len <= 8) {
        const Word = @Int(.unsigned, len * 8);
        const words: [matching.len]Word = comptime blk: {
            var arr: [matching.len]Word = undefined;
            for (matching, 0..) |idx, i| {
                arr[i] = packBytes(Word, len, names[idx]);
            }
            break :blk arr;
        };
        const KeyEnum = comptime blk: {
            var enum_names: [matching.len][]const u8 = undefined;
            for (0..matching.len) |i| {
                enum_names[i] = std.fmt.comptimePrint("k{d}", .{i});
            }
            break :blk @Enum(Word, .nonexhaustive, &enum_names, &words);
        };
        const key_word: Word = @bitCast(key.*);
        return switch (@as(KeyEnum, @fromBackingInt(@intCast(key_word)))) {
            _ => null,
            inline else => |tag| comptime blk: {
                const raw: Word = @backingInt(tag);
                for (words, 0..) |w, i| {
                    if (w == raw) break :blk matching[i];
                }
                unreachable;
            },
        };
    }

    const win = comptime blk: {
        var best_off: usize = len - 8;
        var best_distinct: usize = 0;
        var best_max_bucket: usize = matching.len + 1;

        // Probe the trailing 8-byte window first (distinguishes common-prefix keys immediately),
        // then remaining offsets 0..len-8.
        var step: usize = 0;
        const total_offsets = len - 7;
        while (step < total_offsets) : (step += 1) {
            const off: usize = if (step == 0) len - 8 else step - 1;
            var unique: [matching.len]u64 = undefined;
            var counts: [matching.len]usize = undefined;
            var n_unique: usize = 0;
            var max_bucket: usize = 0;
            for (matching) |idx| {
                const name_bytes: []const u8 = names[idx];
                const w: u64 = packBytes(u64, 8, name_bytes[off..]);
                var found: ?usize = null;
                for (0..n_unique) |u| {
                    if (unique[u] == w) {
                        found = u;
                        break;
                    }
                }
                if (found) |u| {
                    counts[u] += 1;
                    if (counts[u] > max_bucket) max_bucket = counts[u];
                } else {
                    unique[n_unique] = w;
                    counts[n_unique] = 1;
                    if (1 > max_bucket) max_bucket = 1;
                    n_unique += 1;
                }
            }
            if (n_unique > best_distinct or (n_unique == best_distinct and max_bucket < best_max_bucket)) {
                best_distinct = n_unique;
                best_max_bucket = max_bucket;
                best_off = off;
                if (n_unique == matching.len) break;
            }
        }

        var unique_words: [best_distinct]u64 = undefined;
        var n_unique: usize = 0;
        for (matching) |idx| {
            const name_bytes: []const u8 = names[idx];
            const w: u64 = packBytes(u64, 8, name_bytes[best_off..]);
            var seen_w = false;
            for (0..n_unique) |u| {
                if (unique_words[u] == w) {
                    seen_w = true;
                    break;
                }
            }
            if (!seen_w) {
                unique_words[n_unique] = w;
                n_unique += 1;
            }
        }
        const frozen_words = unique_words;
        break :blk .{ .off = best_off, .words = frozen_words };
    };

    const WinEnum = comptime blk: {
        var enum_names: [win.words.len][]const u8 = undefined;
        for (0..win.words.len) |i| {
            enum_names[i] = std.fmt.comptimePrint("w{d}", .{i});
        }
        break :blk @Enum(u64, .nonexhaustive, &enum_names, &win.words);
    };
    const key_win: u64 = @bitCast(key[win.off..][0..8].*);
    return switch (@as(WinEnum, @fromBackingInt(@intCast(key_win)))) {
        _ => null,
        inline else => |tag| blk: {
            const target_word: u64 = comptime @backingInt(tag);
            const group = comptime gblk: {
                var cnt: usize = 0;
                for (matching) |idx| {
                    const name_bytes: []const u8 = names[idx];
                    if (packBytes(u64, 8, name_bytes[win.off..]) == target_word) cnt += 1;
                }
                var arr: [cnt]usize = undefined;
                var k: usize = 0;
                for (matching) |idx| {
                    const name_bytes: []const u8 = names[idx];
                    if (packBytes(u64, 8, name_bytes[win.off..]) == target_word) {
                        arr[k] = idx;
                        k += 1;
                    }
                }
                const frozen = arr;
                break :gblk &frozen;
            };
            inline for (group) |idx| {
                if (cursor.eqlComptimeBytes(names[idx], key)) break :blk idx;
            }
            break :blk null;
        },
    };
}

inline fn matchNameIndex(comptime names: []const [:0]const u8, key: []const u8) ?usize {
    const range = comptime nameLenRange(names);
    if (key.len >= range.min and key.len <= range.max) {
        switch (key.len) {
            inline range.min...range.max => |len| {
                const matching = comptime indicesWithLen(names, len);
                if (comptime matching.len > 0) {
                    return matchLenBucket(names, len, matching, key[0..len]);
                }
            },
            else => unreachable,
        }
    }
    return null;
}

/// Attaches a leaf segment (`field` or `index`) on the cold `WireError` path without
/// pushing/popping a `diag.Frame` on the happy path. Leaves `ResourceError` untouched.
fn attachLeafDiag(c: anytype, err: DecodeError, seg: diag.Segment) DecodeError {
    @branchHint(.cold);
    const C = @TypeOf(c.*);
    if (comptime !C.tracks_diag) return err;
    return switch (err) {
        error.OutOfMemory,
        error.PlanFull,
        error.DepthLimit,
        error.ProbeLimit,
        error.SizeOverflow,
        error.Inconsistent,
        => err,
        else => |we| c.failAt(we, c.diag.offset, seg),
    };
}

inline fn makeCursor(comptime track_diag: bool, input: []const u8, d: if (track_diag) *diag.Diagnostic else void) Cursor(track_diag) {
    if (comptime track_diag) {
        return .{ .input = input, .diag = d };
    }
    return .{ .input = input };
}

pub fn decodeFixedRoot(comptime T: type, input: []const u8, name_buf: []u8, diagnostic: ?*diag.Diagnostic) DecodeError!T {
    if (diagnostic) |d| {
        return decodeFixedRootImpl(T, true, input, name_buf, d);
    }
    return decodeFixedRootImpl(T, false, input, name_buf, {});
}

fn decodeFixedRootImpl(comptime T: type, comptime track_diag: bool, input: []const u8, name_buf: []u8, d: if (track_diag) *diag.Diagnostic else void) DecodeError!T {
    var c = makeCursor(track_diag, input, d);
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
    var look: Cursor(false) = .{ .input = input };
    if (!look.takeByte('{')) return null;

    var matched_k: ?usize = null;
    look.skipWs();
    if (look.tryToken(comptime comptimeFieldToken(um.discriminator))) {
        look.skipWs();
        inline for (u.field_names, 0..) |arm_name, k| {
            if (look.tryToken(comptime comptimeStringToken(arm_name))) {
                matched_k = k;
                break;
            }
        }
        if (matched_k == null) {
            const tag_res = look.readKey(name_buf) catch return null;
            if (tag_res != .ok) return null;
            inline for (u.field_names, 0..) |arm_name, k| {
                if (cursor.eqlLiteral(arm_name, tag_res.ok)) {
                    matched_k = k;
                    break;
                }
            }
        }
    } else {
        if (!tryAdvanceTagFirst(&look, um.discriminator, name_buf)) return null;
        const tag_res = look.readKey(name_buf) catch return null;
        if (tag_res != .ok) return null;
        inline for (u.field_names, 0..) |arm_name, k| {
            if (cursor.eqlLiteral(arm_name, tag_res.ok)) {
                matched_k = k;
                break;
            }
        }
    }

    const k = matched_k orelse return null;
    inline for (u.field_names, u.field_types, 0..) |arm_name, Arm, arm_i| {
        if (k == arm_i) {
            if (comptime !meta.isFixedShape(Arm)) return null;
            if (diagnostic) |d| {
                return try finishFixedUnionArm(T, Arm, arm_name, um.discriminator, true, input, look.pos, name_buf, d);
            }
            return try finishFixedUnionArm(T, Arm, arm_name, um.discriminator, false, input, look.pos, name_buf, {});
        }
    }
    return null;
}

fn finishFixedUnionArm(
    comptime T: type,
    comptime Arm: type,
    comptime arm_name: []const u8,
    comptime disc: []const u8,
    comptime track_diag: bool,
    input: []const u8,
    pos: usize,
    name_buf: []u8,
    d: if (track_diag) *diag.Diagnostic else void,
) DecodeError!T {
    var c = makeCursor(track_diag, input, d);
    c.pos = pos;
    var ctx: workspace.ConstructCtx(u8) = .{
        .facts = &.{},
        .name_buf = name_buf,
        .cursors = .{},
        .depth = 1,
        .probe_remaining = workspace.probeBudget(input.len),
    };
    var arm_val: Arm = undefined;
    try decodeStructBody(Arm, true, disc, arm_name, true, &c, &ctx, &arm_val);
    try c.finish();
    return @unionInit(T, arm_name, arm_val);
}

/// 1-pass exact-allocation fast path for structs with 1..=meta.max_text_only_fields
/// retained text fields (`[]const u8`/`[]u8`/`?[]const u8`/`?[]u8`) and fixed-shape remaining fields.
/// Parses scalars/enums directly into `out`, validates & records string spans on stack,
/// verifies `finish()` before allocating, then performs 0 allocs (if total text == 0) or
/// 1 exact aligned allocation and copies/unescapes only the recorded spans.
pub fn decodeTextOnlyRoot(
    comptime T: type,
    result_allocator: std.mem.Allocator,
    input: []const u8,
    name_buf: []u8,
    diagnostic: ?*diag.Diagnostic,
) DecodeError!T {
    if (diagnostic) |d| {
        return decodeTextOnlyRootImpl(T, true, result_allocator, input, name_buf, d);
    }
    return decodeTextOnlyRootImpl(T, false, result_allocator, input, name_buf, {});
}

fn decodeTextOnlyRootImpl(
    comptime T: type,
    comptime track_diag: bool,
    result_allocator: std.mem.Allocator,
    input: []const u8,
    name_buf: []u8,
    d: if (track_diag) *diag.Diagnostic else void,
) DecodeError!T {
    comptime @setEvalBranchQuota(500_000);
    const sm = comptime meta.structMeta(T);
    const s = @typeInfo(T).@"struct";
    const text_count = comptime meta.textOnlyFieldCount(T).?;
    const text_slots: [s.field_names.len]?usize = comptime blk: {
        var slots: [s.field_names.len]?usize = @splat(null);
        var next_slot: usize = 0;
        for (s.field_types, 0..) |F, i| {
            if (meta.isText(F) or meta.isOptionalText(F)) {
                slots[i] = next_slot;
                next_slot += 1;
            }
        }
        break :blk slots;
    };

    const bit_count = s.field_names.len;
    const Mask = if (bit_count == 0) u0 else @Int(.unsigned, bit_count);
    const Shift = if (bit_count == 0) u0 else std.math.Log2Int(Mask);

    var c = makeCursor(track_diag, input, d);
    var ctx: workspace.ConstructCtx(u8) = .{
        .facts = &.{},
        .name_buf = name_buf,
        .cursors = .{},
        .depth = 1,
        .probe_remaining = workspace.probeBudget(input.len),
    };
    var out: T = undefined;
    var spans: [text_count]cursor.TextSpan = @splat(.{});
    var total_text: usize = 0;
    var seen: Mask = 0;
    var next_field: usize = 0;

    try c.consumeByte('{');
    const fast_done = if (comptime s.field_names.len > 0 and s.field_names.len <= straight_line_max_fields) fast: {
        const Bail = struct { k: usize, seen: Mask };
        const bail: ?Bail = scan: {
            inline for (0..s.field_names.len) |k| {
                const tok = comptime if (k == 0) comptimeFieldToken(s.field_names[0]) else comptimeCommaFieldToken(s.field_names[k]);
                if (!c.tryToken(tok)) break :scan .{ .k = k, .seen = prefixMask(Mask, Shift, k, null) };
                try decodeTextOnlyField(T, k, text_slots[k], &c, &ctx, &out, &spans, &total_text);
            }
            if (c.pos < c.input.len and c.input[c.pos] == '}') {
                @branchHint(.likely);
                c.pos += 1;
                break :scan null;
            }
            break :scan .{ .k = s.field_names.len, .seen = prefixMask(Mask, Shift, s.field_names.len, null) };
        };
        if (bail) |b| {
            seen = b.seen;
            next_field = b.k;
            break :fast false;
        }
        break :fast true;
    } else false;

    if (!fast_done) {
        var more = if (next_field > 0) try c.nextItem('}') else try c.firstItem('}');
        members: while (more) : (more = try c.nextItem('}')) {
            const key_start = c.pos;

            if (comptime s.field_names.len <= 32) {
                if (next_field < s.field_names.len) {
                    switch (next_field) {
                        inline 0...(s.field_names.len - 1) => |idx| {
                            const fname = s.field_names[idx];
                            if (c.tryToken(comptime comptimeFieldToken(fname))) {
                                const bit = @as(Mask, 1) << @as(Shift, idx);
                                if (seen & bit != 0) return c.failAt(error.DuplicateKey, key_start, .{ .field = fname });
                                seen |= bit;
                                next_field = idx + 1;
                                try decodeTextOnlyField(T, idx, text_slots[idx], &c, &ctx, &out, &spans, &total_text);
                                continue :members;
                            }
                        },
                        else => unreachable,
                    }
                }

                const key_res = try c.readKeyColon(ctx.name_buf);
                if (key_res != .ok) return c.fail(error.UnknownKey, key_start);
                const key = key_res.ok;

                const range = comptime nameLenRange(s.field_names);
                if (key.len >= range.min and key.len <= range.max) {
                    switch (key.len) {
                        inline range.min...range.max => |len| {
                            const matching = comptime indicesWithLen(s.field_names, len);
                            if (comptime matching.len > 0 and matching.len <= 4) {
                                inline for (matching) |idx| {
                                    const fname = s.field_names[idx];
                                    if (cursor.eqlComptimeBytes(fname, key[0..len])) {
                                        const bit = @as(Mask, 1) << @as(Shift, idx);
                                        if (seen & bit != 0) return c.failAt(error.DuplicateKey, key_start, .{ .field = fname });
                                        seen |= bit;
                                        // Disable further speculative tryToken on shuffled objects (avoids repeated mispredicts).
                                        next_field = s.field_names.len;
                                        try decodeTextOnlyField(T, idx, text_slots[idx], &c, &ctx, &out, &spans, &total_text);
                                        continue :members;
                                    }
                                }
                            } else if (comptime matching.len > 4) {
                                if (matchLenBucket(s.field_names, len, matching, key[0..len])) |matched| {
                                    switch (matched) {
                                        inline 0...(s.field_names.len - 1) => |idx| {
                                            const fname = s.field_names[idx];
                                            const bit = @as(Mask, 1) << @as(Shift, idx);
                                            if (seen & bit != 0) return c.failAt(error.DuplicateKey, key_start, .{ .field = fname });
                                            seen |= bit;
                                            next_field = s.field_names.len;
                                            try decodeTextOnlyField(T, idx, text_slots[idx], &c, &ctx, &out, &spans, &total_text);
                                            continue :members;
                                        },
                                        else => unreachable,
                                    }
                                }
                            }
                        },
                        else => unreachable,
                    }
                }
                return c.fail(error.UnknownKey, key_start);
            } else {
                var via_token = false;
                const matched_idx: usize = blk: {
                    if (next_field < s.field_names.len) {
                        switch (next_field) {
                            inline 0...(s.field_names.len - 1) => |idx| {
                                if (c.tryToken(comptime comptimeFieldToken(s.field_names[idx]))) {
                                    via_token = true;
                                    break :blk idx;
                                }
                            },
                            else => unreachable,
                        }
                    }
                    const key_res = try c.readKeyColon(ctx.name_buf);
                    if (key_res != .ok) return c.fail(error.UnknownKey, key_start);
                    if (matchNameIndex(s.field_names, key_res.ok)) |idx| break :blk idx;
                    return c.fail(error.UnknownKey, key_start);
                };
                switch (matched_idx) {
                    inline 0...(s.field_names.len - 1) => |idx| {
                        const fname = s.field_names[idx];
                        const bit = @as(Mask, 1) << @as(Shift, idx);
                        if (seen & bit != 0) return c.failAt(error.DuplicateKey, key_start, .{ .field = fname });
                        seen |= bit;
                        next_field = if (via_token) idx + 1 else s.field_names.len;
                        try decodeTextOnlyField(T, idx, text_slots[idx], &c, &ctx, &out, &spans, &total_text);
                    },
                    else => unreachable,
                }
            }
        }

        const close_pos = c.pos - 1;
        try checkRequired(sm, Mask, Shift, seen, close_pos, &c);
        inline for (sm.fields, 0..) |fm, i| {
            if (comptime !fm.required) {
                if (seen & (@as(Mask, 1) << @as(Shift, i)) == 0) @field(out, fm.name) = null;
            }
        }
    }
    try c.finish();

    if (total_text == 0) {
        inline for (s.field_names, 0..) |fname, i| {
            if (comptime text_slots[i]) |slot_idx| {
                if (spans[slot_idx].present) {
                    @field(out, fname) = @as([]u8, &.{});
                }
            }
        }
        return out;
    }

    const block = result_allocator.alignedAlloc(u8, .fromByteUnits(1), total_text) catch return error.OutOfMemory;
    var off: usize = 0;
    inline for (s.field_names, 0..) |fname, i| {
        if (comptime text_slots[i]) |slot_idx| {
            const sp = spans[slot_idx];
            if (sp.present) {
                const dst = block[off..][0..sp.decoded_len];
                off += sp.decoded_len;
                if (!sp.has_escapes) {
                    @memcpy(dst, input[sp.start..sp.end]);
                } else {
                    cursor.unescapeValidated(input[sp.start..sp.end], dst);
                }
                @field(out, fname) = dst;
            }
        }
    }
    return out;
}

inline fn decodeTextOnlyField(
    comptime S: type,
    comptime idx: usize,
    comptime slot_opt: ?usize,
    c: anytype,
    ctx: anytype,
    out: *S,
    spans: anytype,
    total_text: *usize,
) DecodeError!void {
    const s = @typeInfo(S).@"struct";
    const fname = s.field_names[idx];
    const F = s.field_types[idx];
    if (comptime slot_opt) |slot_idx| {
        if (comptime meta.isOptionalText(F)) {
            if (c.takeNull()) {
                @field(out.*, fname) = null;
                return;
            }
        }
        const sp = c.scanTextSpan() catch |err| return attachLeafDiag(c, err, .{ .field = fname });
        total_text.* = std.math.add(usize, total_text.*, sp.decoded_len) catch return error.SizeOverflow;
        spans.*[slot_idx] = sp;
    } else {
        try decodeFieldValue(F, true, null, fname, c, ctx, &@field(out.*, fname));
    }
}

pub fn measureRoot(comptime T: type, input: []const u8, ctx: anytype, diagnostic: ?*diag.Diagnostic) DecodeError!void {
    if (diagnostic) |d| {
        var c = makeCursor(true, input, d);
        try measure(T, null, &c, ctx);
        try c.finish();
        return;
    }
    var c = makeCursor(false, input, {});
    try measure(T, null, &c, ctx);
    try c.finish();
}

pub fn constructRoot(comptime T: type, comptime active_buckets: u7, input: []const u8, ctx: anytype, diagnostic: ?*diag.Diagnostic) DecodeError!T {
    if (diagnostic) |d| {
        var c = makeCursor(true, input, d);
        var out: T = undefined;
        try decodeValue(T, false, null, &c, ctx, &out);
        try c.finish();
        try finishConstruct(active_buckets, ctx);
        return out;
    }
    var c = makeCursor(false, input, {});
    var out: T = undefined;
    try decodeValue(T, false, null, &c, ctx, &out);
    try c.finish();
    try finishConstruct(active_buckets, ctx);
    return out;
}

inline fn finishConstruct(comptime active_buckets: u7, ctx: anytype) diag.ResourceError!void {
    if (ctx.fact_pos != ctx.facts.len) return error.Inconsistent;
    inline for (0..7) |k| {
        if (comptime (active_buckets & (@as(u7, 1) << @intCast(k))) != 0) {
            if (ctx.cursors.runs[k].len != 0) return error.Inconsistent;
        }
    }
    if (ctx.cursors.text.len != 0) return error.Inconsistent;
}

fn tryAdvanceTagFirst(c: anytype, comptime disc: []const u8, name_buf: []u8) bool {
    var look: Cursor(false) = .{ .input = c.input, .pos = c.pos };
    const key_res = look.readKey(name_buf) catch return false;
    if (key_res == .ok and cursor.eqlLiteral(disc, key_res.ok) and look.takeByte(':')) {
        c.pos = look.pos;
        return true;
    }
    return false;
}

fn readUnionTag(comptime U: type, comptime disc: []const u8, c: anytype, name_buf: []u8) DecodeError!usize {
    const u = @typeInfo(U).@"union";
    _ = c.peek() catch |err| return attachLeafDiag(c, err, .{ .field = disc });
    const tag_start = c.pos;
    const tag_res = c.readKey(name_buf) catch |err| return attachLeafDiag(c, err, .{ .field = disc });
    if (tag_res != .ok) return c.failAt(error.UnknownTag, tag_start, .{ .field = disc });
    if (matchNameIndex(u.field_names, tag_res.ok)) |k| return k;
    return c.failAt(error.UnknownTag, tag_start, .{ .field = disc });
}

/// Bounded local union discriminator probe (starts right after `{`).
/// Enforces full top-level `,`/`:` punctuation, `max_depth - ctx.depth`, and `probe_budget`,
/// stopping immediately upon finding the first valid discriminator.
fn probeUnion(comptime U: type, c: anytype, ctx: anytype) DecodeError!usize {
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

fn selectUnionArm(comptime U: type, comptime disc: []const u8, c: anytype, ctx: anytype, after_brace: usize) DecodeError!struct { k: usize, tag_first: bool } {
    const u = @typeInfo(U).@"union";
    c.skipWs();
    if (c.tryToken(comptime comptimeFieldToken(disc))) {
        c.skipWs();
        inline for (u.field_names, 0..) |arm_name, k| {
            if (c.tryToken(comptime comptimeStringToken(arm_name))) {
                return .{ .k = k, .tag_first = true };
            }
        }
        return .{ .k = try readUnionTag(U, disc, c, ctx.name_buf), .tag_first = true };
    }
    if (tryAdvanceTagFirst(c, disc, ctx.name_buf)) {
        return .{ .k = try readUnionTag(U, disc, c, ctx.name_buf), .tag_first = true };
    }
    c.pos = after_brace;
    const found = try probeUnion(U, c, ctx);
    c.pos = after_brace;
    return .{ .k = found, .tag_first = false };
}

inline fn measureFieldValueFast(comptime F: type, comptime max_items: ?usize, comptime fname: []const u8, c: anytype, ctx: anytype) DecodeError!void {
    if (comptime meta.isText(F)) {
        const slen = c.measureString() catch |err| return attachLeafDiag(c, err, .{ .field = fname });
        return ctx.buckets.addText(slen);
    }
    if (comptime meta.isOptionalText(F)) {
        if (c.takeNull()) return;
        const slen = c.measureString() catch |err| return attachLeafDiag(c, err, .{ .field = fname });
        return ctx.buckets.addText(slen);
    }
    if (comptime meta.isFlatScalar(F)) {
        return c.skipScalarToken() catch |err| attachLeafDiag(c, err, .{ .field = fname });
    }
    if (comptime @typeInfo(F) == .pointer) {
        if (ctx.depth < diag.max_depth and c.tryToken("[]")) {
            return ctx.append(0);
        }
    }
    return measureFieldValue(F, max_items, fname, c, ctx);
}

inline fn measureFieldValue(comptime F: type, comptime max_items: ?usize, comptime fname: []const u8, c: anytype, ctx: anytype) DecodeError!void {
    const C = @TypeOf(c.*);
    if (comptime !C.tracks_diag) {
        return measure(F, max_items, c, ctx);
    }
    if (comptime meta.isLeaf(F)) {
        return measure(F, max_items, c, ctx) catch |err| attachLeafDiag(c, err, .{ .field = fname });
    }
    var f: diag.Frame = .{ .parent = c.frame, .segment = .{ .field = fname } };
    c.frame = &f;
    defer c.frame = f.parent;
    return measure(F, max_items, c, ctx);
}

inline fn measureIndexValue(comptime E: type, idx: usize, c: anytype, ctx: anytype) DecodeError!void {
    const C = @TypeOf(c.*);
    if (comptime !C.tracks_diag) {
        return measure(E, null, c, ctx);
    }
    if (comptime meta.isLeaf(E)) {
        return measure(E, null, c, ctx) catch |err| attachLeafDiag(c, err, .{ .index = idx });
    }
    var f: diag.Frame = .{ .parent = c.frame, .segment = .{ .index = idx } };
    c.frame = &f;
    defer c.frame = f.parent;
    return measure(E, null, c, ctx);
}

fn measure(comptime T: type, comptime max_items: ?usize, c: anytype, ctx: anytype) DecodeError!void {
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
            if (comptime meta.isText(E)) {
                try c.consumeByte('[');
                if (c.pos < c.input.len and c.input[c.pos] == ']') {
                    c.pos += 1;
                    try ctx.append(0);
                    return;
                }
                const slot = try ctx.open();
                var n: usize = 0;
                var text_sum: usize = 0;
                var more = try c.firstItem(']');
                while (more) : ({
                    n += 1;
                    more = try c.nextItem(']');
                }) {
                    if (comptime max_items != null) {
                        if (n >= max_items.?) return c.failAt(error.MaxItemsExceeded, c.pos, .{ .index = n });
                    }
                    const slen = c.measureString() catch |err| return attachLeafDiag(c, err, .{ .index = n });
                    text_sum = std.math.add(usize, text_sum, slen) catch return error.SizeOverflow;
                }
                try ctx.patch(slot, n);
                try ctx.buckets.add(E, n);
                try ctx.buckets.addText(text_sum);
                return;
            }
            try c.consumeByte('[');
            if (c.pos < c.input.len and c.input[c.pos] == ']') {
                c.pos += 1;
                try ctx.append(0);
                return;
            }
            ctx.depth += 1;
            defer ctx.depth -= 1;
            const slot = try ctx.open();
            var n: usize = 0;
            var more = if (c.pos < c.input.len and c.input[c.pos] > ' ') true else try c.firstItem(']');
            while (more) : ({
                n += 1;
                more = try c.nextItem(']');
            }) {
                if (comptime max_items != null) {
                    if (n >= max_items.?) return c.failAt(error.MaxItemsExceeded, c.pos, .{ .index = n });
                }
                try measureIndexValue(E, n, c, ctx);
            }
            try ctx.patch(slot, n);
            try ctx.buckets.add(E, n);
        },
        .array => |a| {
            if (ctx.depth >= diag.max_depth) return error.DepthLimit;
            try c.consumeByte('[');
            if (comptime a.len > 0 and meta.isFlatScalar(a.child)) {
                if (try c.peek() == ']') return c.fail(error.InvalidLength, c.pos);
                for (0..a.len) |i| {
                    if (i != 0) {
                        if (c.pos < c.input.len and c.input[c.pos] == ',') {
                            @branchHint(.likely);
                            const np = c.pos + 1;
                            if (np < c.input.len and c.input[np] > ' ' and c.input[np] != ']') {
                                @branchHint(.likely);
                                c.pos = np;
                            } else {
                                c.pos = np;
                                if (try c.peek() == ']') return c.fail(error.Syntax, c.pos);
                            }
                        } else {
                            const sep = try c.peek();
                            if (sep == ']') return c.fail(error.InvalidLength, c.pos);
                            if (sep != ',') return c.fail(error.Syntax, c.pos);
                            c.pos += 1;
                            if (try c.peek() == ']') return c.fail(error.Syntax, c.pos);
                        }
                    }
                    c.skipScalarToken() catch |err| return attachLeafDiag(c, err, .{ .index = i });
                }
                if (c.pos < c.input.len and c.input[c.pos] == ']') {
                    @branchHint(.likely);
                    c.pos += 1;
                    return;
                }
                const end_ch = try c.peek();
                if (end_ch == ']') {
                    @branchHint(.likely);
                    c.pos += 1;
                    return;
                }
                if (end_ch == ',') {
                    c.pos += 1;
                    if (try c.peek() == ']') return c.fail(error.Syntax, c.pos);
                    return c.failAt(error.InvalidLength, c.pos, .{ .index = a.len });
                }
                return c.fail(error.Syntax, c.pos);
            }
            ctx.depth += 1;
            defer ctx.depth -= 1;
            var n: usize = 0;
            var more = try c.firstItem(']');
            while (more) : ({
                n += 1;
                more = try c.nextItem(']');
            }) {
                if (n >= a.len) return c.failAt(error.InvalidLength, c.pos, .{ .index = n });
                try measureIndexValue(a.child, n, c, ctx);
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

fn checkRequired(comptime sm: meta.StructMeta, comptime Mask: type, comptime Shift: type, seen: Mask, close_pos: usize, c: anytype) DecodeError!void {
    const req_mask: Mask = comptime blk: {
        var m: Mask = 0;
        for (sm.fields, 0..) |fm, i| if (fm.required) {
            m |= @as(Mask, 1) << @as(Shift, i);
        };
        break :blk m;
    };
    if ((seen & req_mask) != req_mask) {
        @branchHint(.cold);
        inline for (sm.fields, 0..) |fm, i| {
            if (comptime fm.required) {
                if (seen & (@as(Mask, 1) << @as(Shift, i)) == 0) {
                    return c.failAt(error.MissingKey, close_pos, .{ .field = fm.name });
                }
            }
        }
    }
}

fn measureMapBody(comptime M: type, c: anytype, ctx: anytype) DecodeError!void {
    const C = @TypeOf(c.*);
    const slot = try ctx.open();
    var n: usize = 0;
    var more = try c.firstItem('}');
    while (more) : ({
        n += 1;
        more = try c.nextItem('}');
    }) {
        const key_start = c.pos;
        if (c.input[key_start] != '"') return c.fail(error.Syntax, key_start);
        if (n >= M.max_entries) return c.failAt(error.MaxItemsExceeded, key_start, .{ .index = n });
        if (comptime C.tracks_diag) {
            var f: diag.Frame = .{ .parent = c.frame, .segment = .{ .index = n } };
            c.frame = &f;
            defer c.frame = f.parent;
            const key_len = try c.measureString();
            try ctx.buckets.addText(key_len);
            try c.consumeByte(':');
            try measure(M.Value, null, c, ctx);
        } else {
            const key_len = try c.measureString();
            try ctx.buckets.addText(key_len);
            try c.consumeByte(':');
            try measure(M.Value, null, c, ctx);
        }
    }
    try ctx.patch(slot, n);
    try ctx.buckets.add(M.Entry, n);
}

fn measureStructBody(comptime S: type, comptime disc_key: ?[]const u8, tag_already_seen: bool, c: anytype, ctx: anytype) DecodeError!void {
    comptime @setEvalBranchQuota(500_000);
    const sm = comptime meta.structMeta(S);
    const s = @typeInfo(S).@"struct";
    const has_tag = disc_key != null;
    const bit_count = s.field_names.len + @intFromBool(has_tag);
    const Mask = if (bit_count == 0) u0 else @Int(.unsigned, bit_count);
    const Shift = if (bit_count == 0) u0 else std.math.Log2Int(Mask);

    if (comptime s.field_names.len > 0 and s.field_names.len <= straight_line_max_fields) {
        const tag_bit_idx: ?usize = if (has_tag) s.field_names.len else null;
        if (!has_tag or tag_already_seen) {
            @branchHint(.likely);
            inline for (0..s.field_names.len) |k| {
                const tok = comptime if (k == 0 and !has_tag)
                    comptimeFieldToken(s.field_names[0])
                else
                    comptimeCommaFieldToken(s.field_names[k]);
                if (!c.tryToken(tok)) {
                    const seen_init = comptime prefixMask(Mask, Shift, k, tag_bit_idx);
                    const need_comma = (k > 0) or has_tag;
                    // On whitespace/pretty JSON (or after comma before ws), keep `next_field = k` so
                    // `tryToken` still matches after `firstItem`/`nextItem` skips whitespace.
                    // On minified out-of-order JSON, disable speculative `tryToken` immediately.
                    const likely_ws = c.pos < c.input.len and (c.input[c.pos] <= ' ' or (need_comma and c.input[c.pos] == ',' and c.pos + 1 < c.input.len and c.input[c.pos + 1] <= ' '));
                    const next_f = if (likely_ws) k else s.field_names.len;
                    return measureStructBodySlow(S, disc_key, Mask, Shift, seen_init, next_f, need_comma, c, ctx);
                }
                try measureFieldValueFast(s.field_types[k], sm.fields[k].max_items, s.field_names[k], c, ctx);
            }
            if (c.pos < c.input.len and c.input[c.pos] == '}') {
                @branchHint(.likely);
                c.pos += 1;
                return;
            }
            const full_seen = comptime prefixMask(Mask, Shift, s.field_names.len, tag_bit_idx);
            return measureStructBodySlow(S, disc_key, Mask, Shift, full_seen, s.field_names.len, true, c, ctx);
        }
        return measureStructBodySlow(S, disc_key, Mask, Shift, 0, 0, false, c, ctx);
    }

    const seen_init: Mask = if (comptime has_tag)
        (if (tag_already_seen) @as(Mask, 1) << @as(Shift, s.field_names.len) else 0)
    else
        0;
    return measureStructBodySlow(S, disc_key, Mask, Shift, seen_init, 0, tag_already_seen, c, ctx);
}

noinline fn measureStructBodySlow(
    comptime S: type,
    comptime disc_key: ?[]const u8,
    comptime Mask: type,
    comptime Shift: type,
    seen_init: Mask,
    next_field_init: usize,
    need_comma: bool,
    c: anytype,
    ctx: anytype,
) DecodeError!void {
    comptime @setEvalBranchQuota(500_000);
    const sm = comptime meta.structMeta(S);
    const s = @typeInfo(S).@"struct";
    const has_tag = disc_key != null;
    const bit_count = s.field_names.len + @intFromBool(has_tag);

    var seen: Mask = seen_init;
    var next_field: usize = next_field_init;
    var more = if (need_comma) try c.nextItem('}') else try c.firstItem('}');

    members: while (more) : (more = try c.nextItem('}')) {
        const key_start = c.pos;

        if (comptime s.field_names.len > 0) {
            var via_token = false;
            const matched_idx: usize = blk: {
                if (next_field < s.field_names.len) {
                    switch (next_field) {
                        inline 0...(s.field_names.len - 1) => |idx| {
                            if (c.tryToken(comptime comptimeFieldToken(s.field_names[idx]))) {
                                via_token = true;
                                break :blk idx;
                            }
                        },
                        else => unreachable,
                    }
                }
                const key_res = try c.readKeyColon(ctx.name_buf);
                if (key_res != .ok) return c.fail(error.UnknownKey, key_start);
                const key = key_res.ok;

                if (comptime has_tag) {
                    if (cursor.eqlLiteral(disc_key.?, key)) {
                        const tag_bit = @as(Mask, 1) << @as(Shift, s.field_names.len);
                        if (seen & tag_bit != 0) return c.failAt(error.DuplicateKey, key_start, .{ .field = disc_key.? });
                        seen |= tag_bit;
                        c.stringBoundary() catch |err| return attachLeafDiag(c, err, .{ .field = disc_key.? });
                        continue :members;
                    }
                }

                if (matchNameIndex(s.field_names, key)) |idx| break :blk idx;
                return c.fail(error.UnknownKey, key_start);
            };
            switch (matched_idx) {
                inline 0...(s.field_names.len - 1) => |idx| {
                    const fname = s.field_names[idx];
                    const bit = @as(Mask, 1) << @as(Shift, idx);
                    if (seen & bit != 0) return c.failAt(error.DuplicateKey, key_start, .{ .field = fname });
                    seen |= bit;
                    next_field = if (via_token) idx + 1 else s.field_names.len;
                    if (comptime s.field_names.len <= straight_line_max_fields) {
                        try measureFieldValueFast(s.field_types[idx], sm.fields[idx].max_items, fname, c, ctx);
                    } else {
                        try measureFieldValue(s.field_types[idx], sm.fields[idx].max_items, fname, c, ctx);
                    }
                },
                else => unreachable,
            }
        } else {
            // Empty struct (possibly union arm with discriminator only)
            const key_res = try c.readKey(ctx.name_buf);
            if (key_res != .ok) return c.fail(error.UnknownKey, key_start);
            try c.consumeByte(':');
            if (comptime has_tag) {
                if (cursor.eqlLiteral(disc_key.?, key_res.ok)) {
                    const tag_bit = @as(Mask, 1) << @as(Shift, s.field_names.len);
                    if (seen & tag_bit != 0) return c.failAt(error.DuplicateKey, key_start, .{ .field = disc_key.? });
                    seen |= tag_bit;
                    c.stringBoundary() catch |err| return attachLeafDiag(c, err, .{ .field = disc_key.? });
                    continue :members;
                }
            }
            return c.fail(error.UnknownKey, key_start);
        }
    }

    const close_pos = c.pos - 1;
    if (comptime has_tag) {
        if (seen & (@as(Mask, 1) << @as(Shift, s.field_names.len)) == 0) {
            return c.failAt(error.MissingKey, close_pos, .{ .field = disc_key.? });
        }
    }
    if (comptime bit_count > 0) try checkRequired(sm, Mask, Shift, seen, close_pos, c);
}

/// Clean scalar decoding hook: uses fused `number.scanInt` / `number.scanFloat` when available,
/// falling back to `readRawNumber` + `number.parseInt` / `number.parseFloat`.
inline fn decodeScalar(comptime T: type, c: anytype, out: *T) DecodeError!void {
    switch (@typeInfo(T)) {
        .bool => out.* = try c.readBool(),
        .int => {
            if (comptime @hasDecl(number, "scanInt")) {
                _ = try c.peek();
                const start = c.pos;
                const r = number.scanInt(T, c.input[start..]) catch |err| return c.fail(err, start);
                c.pos = start + r.len;
                out.* = r.value;
            } else {
                const tok = try c.readRawNumber();
                out.* = number.parseInt(T, tok.raw) catch |err| return c.fail(err, tok.start);
            }
        },
        .float => {
            if (comptime @hasDecl(number, "scanFloat")) {
                _ = try c.peek();
                const start = c.pos;
                const r = number.scanFloat(T, c.input[start..]) catch |err| return c.fail(err, start);
                c.pos = start + r.len;
                out.* = r.value;
            } else {
                const tok = try c.readRawNumber();
                out.* = number.parseFloat(T, tok.raw) catch |err| return c.fail(err, tok.start);
            }
        },
        else => @compileError("decodeScalar requires bool, int, or float"),
    }
}

inline fn decodeFieldValueFast(
    comptime F: type,
    comptime fixed_only: bool,
    comptime max_items: ?usize,
    comptime fname: []const u8,
    c: anytype,
    ctx: anytype,
    out: *F,
) DecodeError!void {
    if (comptime !fixed_only and meta.isText(F)) {
        const decoded = c.deliverString(ctx.cursors.text) catch |err| return attachLeafDiag(c, err, .{ .field = fname });
        ctx.cursors.text = ctx.cursors.text[decoded.len..];
        out.* = decoded;
        return;
    }
    if (comptime !fixed_only and meta.isOptionalText(F)) {
        if (c.takeNull()) {
            out.* = null;
            return;
        }
        const decoded = c.deliverString(ctx.cursors.text) catch |err| return attachLeafDiag(c, err, .{ .field = fname });
        ctx.cursors.text = ctx.cursors.text[decoded.len..];
        out.* = decoded;
        return;
    }
    if (comptime meta.isFlatScalar(F)) {
        return decodeScalar(F, c, out) catch |err| attachLeafDiag(c, err, .{ .field = fname });
    }
    if (comptime !fixed_only and @typeInfo(F) == .pointer) {
        if (ctx.depth < diag.max_depth and ctx.fact_pos < ctx.facts.len and ctx.facts[ctx.fact_pos] == 0 and c.tryToken("[]")) {
            ctx.fact_pos += 1;
            out.* = &.{};
            return;
        }
    }
    return decodeFieldValue(F, fixed_only, max_items, fname, c, ctx, out);
}

inline fn decodeFieldValue(
    comptime F: type,
    comptime fixed_only: bool,
    comptime max_items: ?usize,
    comptime fname: []const u8,
    c: anytype,
    ctx: anytype,
    out: *F,
) DecodeError!void {
    const C = @TypeOf(c.*);
    if (comptime !C.tracks_diag) {
        return decodeValue(F, fixed_only, max_items, c, ctx, out);
    }
    if (comptime meta.isLeaf(F)) {
        return decodeValue(F, fixed_only, max_items, c, ctx, out) catch |err| attachLeafDiag(c, err, .{ .field = fname });
    }
    var f: diag.Frame = .{ .parent = c.frame, .segment = .{ .field = fname } };
    c.frame = &f;
    defer c.frame = f.parent;
    return decodeValue(F, fixed_only, max_items, c, ctx, out);
}

inline fn decodeIndexValue(
    comptime E: type,
    comptime fixed_only: bool,
    idx: usize,
    c: anytype,
    ctx: anytype,
    out: *E,
) DecodeError!void {
    const C = @TypeOf(c.*);
    if (comptime !C.tracks_diag) {
        return decodeValue(E, fixed_only, null, c, ctx, out);
    }
    if (comptime meta.isLeaf(E)) {
        return decodeValue(E, fixed_only, null, c, ctx, out) catch |err| attachLeafDiag(c, err, .{ .index = idx });
    }
    var f: diag.Frame = .{ .parent = c.frame, .segment = .{ .index = idx } };
    c.frame = &f;
    defer c.frame = f.parent;
    return decodeValue(E, fixed_only, null, c, ctx, out);
}

fn decodeValue(comptime T: type, comptime fixed_only: bool, comptime max_items: ?usize, c: anytype, ctx: anytype, out: *T) DecodeError!void {
    switch (@typeInfo(T)) {
        .bool, .int, .float => try decodeScalar(T, c, out),
        .@"enum" => |e| {
            _ = try c.peek();
            const start = c.pos;
            if (comptime e.field_names.len <= 4 and nameLenRange(e.field_names).max <= 6) {
                inline for (e.field_names) |name| {
                    if (c.tryToken(comptime comptimeStringToken(name))) {
                        out.* = @field(T, name);
                        return;
                    }
                }
            }
            const res = try c.readKey(ctx.name_buf);
            if (res != .ok) return c.fail(error.UnknownEnum, start);
            if (matchNameIndex(e.field_names, res.ok)) |matched| {
                const values = comptime blk: {
                    var arr: [e.field_names.len]T = undefined;
                    for (e.field_names, 0..) |ename, i| arr[i] = @field(T, ename);
                    break :blk arr;
                };
                out.* = values[matched];
                return;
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
            const E = p.child;
            try c.consumeByte('[');
            const count = try ctx.readFact();
            if (count == 0) {
                try c.consumeByte(']');
                out.* = &.{};
                return;
            }
            const rows = try ctx.cursors.claim(E, count);
            if (try c.peek() == ']') return c.fail(error.Syntax, c.pos);

            if (comptime meta.isText(E)) {
                // Tight Pass-2 string-slice loop (`[]const []const u8` / `[][]u8`):
                // keeps the text cursor in a local register across all elements.
                var text = ctx.cursors.text;
                for (rows, 0..) |*slot, i| {
                    if (i != 0) try c.nextArrayComma();
                    const decoded = c.deliverString(text) catch |err| return attachLeafDiag(c, err, .{ .index = i });
                    text = text[decoded.len..];
                    slot.* = decoded;
                }
                ctx.cursors.text = text;
                try c.consumeByte(']');
                out.* = rows;
                return;
            }

            if (comptime meta.isFlatScalar(E)) {
                // Tight Pass-2 flat scalar slice loop (`[]f64`, `[]f32`, `[]int`, `[]bool`).
                for (rows, 0..) |*slot, i| {
                    if (i != 0) try c.nextArrayComma();
                    decodeScalar(E, c, slot) catch |err| return attachLeafDiag(c, err, .{ .index = i });
                }
                try c.consumeByte(']');
                out.* = rows;
                return;
            }

            ctx.depth += 1;
            defer ctx.depth -= 1;
            for (rows, 0..) |*slot, i| {
                if (i != 0) try c.nextArrayComma();
                try decodeIndexValue(E, false, i, c, ctx, slot);
            }
            try c.consumeByte(']');
            out.* = rows;
        },
        .array => |a| {
            if (ctx.depth >= diag.max_depth) return error.DepthLimit;
            try c.consumeByte('[');
            if (comptime a.len > 0 and meta.isFlatScalar(a.child)) {
                if (try c.peek() == ']') return c.fail(error.InvalidLength, c.pos);
                for (0..a.len) |i| {
                    if (i != 0) {
                        if (c.pos < c.input.len and c.input[c.pos] == ',') {
                            @branchHint(.likely);
                            const np = c.pos + 1;
                            if (np < c.input.len and c.input[np] > ' ' and c.input[np] != ']') {
                                @branchHint(.likely);
                                c.pos = np;
                            } else {
                                c.pos = np;
                                if (try c.peek() == ']') return c.fail(error.Syntax, c.pos);
                            }
                        } else {
                            const sep = try c.peek();
                            if (sep == ']') return c.fail(error.InvalidLength, c.pos);
                            if (sep != ',') return c.fail(error.Syntax, c.pos);
                            c.pos += 1;
                            if (try c.peek() == ']') return c.fail(error.Syntax, c.pos);
                        }
                    }
                    decodeScalar(a.child, c, &out.*[i]) catch |err| return attachLeafDiag(c, err, .{ .index = i });
                }
                if (c.pos < c.input.len and c.input[c.pos] == ']') {
                    @branchHint(.likely);
                    c.pos += 1;
                    return;
                }
                const end_ch = try c.peek();
                if (end_ch == ']') {
                    @branchHint(.likely);
                    c.pos += 1;
                    return;
                }
                if (end_ch == ',') {
                    c.pos += 1;
                    if (try c.peek() == ']') return c.fail(error.Syntax, c.pos);
                    return c.failAt(error.InvalidLength, c.pos, .{ .index = a.len });
                }
                return c.fail(error.Syntax, c.pos);
            }
            ctx.depth += 1;
            defer ctx.depth -= 1;
            var i: usize = 0;
            var more = try c.firstItem(']');
            while (more) : ({
                i += 1;
                more = try c.nextItem(']');
            }) {
                if (i >= a.len) return c.failAt(error.InvalidLength, c.pos, .{ .index = i });
                try decodeIndexValue(a.child, fixed_only, i, c, ctx, &out.*[i]);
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
                    var tag_seen = sel.tag_first;
                    if (comptime !fixed_only) {
                        c.skipWs();
                        const full_tag = comptime comptimeFieldToken(um.discriminator) ++ comptimeStringToken(arm_name);
                        if (c.tryToken(full_tag)) {
                            tag_seen = true;
                        }
                    }
                    try decodeStructBody(Arm, fixed_only, um.discriminator, arm_name, tag_seen, c, ctx, &@field(out.*, arm_name));
                    return;
                }
            }
            unreachable;
        },
        else => unreachable,
    }
}

fn decodeMapBody(comptime M: type, c: anytype, ctx: anytype, out: *M) DecodeError!void {
    const C = @TypeOf(c.*);
    const count = try ctx.readFact();
    if (count > M.max_entries) return error.Inconsistent;
    const entries = try ctx.cursors.claim(M.Entry, count);
    var i: usize = 0;
    var more = try c.firstItem('}');
    while (more) : ({
        i += 1;
        more = try c.nextItem('}');
    }) {
        if (i >= entries.len) return error.Inconsistent;
        const key_start = c.pos;
        if (comptime C.tracks_diag) {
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
        } else {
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
    c: anytype,
    ctx: anytype,
    out: *S,
) DecodeError!void {
    comptime @setEvalBranchQuota(500_000);
    const sm = comptime meta.structMeta(S);
    const s = @typeInfo(S).@"struct";
    const has_tag = disc_key != null;
    const bit_count = s.field_names.len + @intFromBool(has_tag);
    const Mask = if (bit_count == 0) u0 else @Int(.unsigned, bit_count);
    const Shift = if (bit_count == 0) u0 else std.math.Log2Int(Mask);

    if (comptime s.field_names.len > 0 and s.field_names.len <= straight_line_max_fields) {
        const tag_bit_idx: ?usize = if (has_tag) s.field_names.len else null;
        if (!has_tag or tag_already_seen) {
            @branchHint(.likely);
            inline for (0..s.field_names.len) |k| {
                const tok = comptime if (k == 0 and !has_tag)
                    comptimeFieldToken(s.field_names[0])
                else
                    comptimeCommaFieldToken(s.field_names[k]);
                if (!c.tryToken(tok)) {
                    const seen_init = comptime prefixMask(Mask, Shift, k, tag_bit_idx);
                    const need_comma = (k > 0) or has_tag;
                    const likely_ws = c.pos < c.input.len and (c.input[c.pos] <= ' ' or (need_comma and c.input[c.pos] == ',' and c.pos + 1 < c.input.len and c.input[c.pos + 1] <= ' '));
                    const next_f = if (likely_ws) k else s.field_names.len;
                    return decodeStructBodySlow(S, fixed_only, disc_key, expected_tag, Mask, Shift, seen_init, next_f, need_comma, c, ctx, out);
                }
                try decodeFieldValueFast(s.field_types[k], fixed_only, sm.fields[k].max_items, s.field_names[k], c, ctx, &@field(out.*, s.field_names[k]));
            }
            if (c.pos < c.input.len and c.input[c.pos] == '}') {
                @branchHint(.likely);
                c.pos += 1;
                return;
            }
            const full_seen = comptime prefixMask(Mask, Shift, s.field_names.len, tag_bit_idx);
            return decodeStructBodySlow(S, fixed_only, disc_key, expected_tag, Mask, Shift, full_seen, s.field_names.len, true, c, ctx, out);
        }
        return decodeStructBodySlow(S, fixed_only, disc_key, expected_tag, Mask, Shift, 0, 0, false, c, ctx, out);
    }

    const seen_init: Mask = if (comptime has_tag)
        (if (tag_already_seen) @as(Mask, 1) << @as(Shift, s.field_names.len) else 0)
    else
        0;
    return decodeStructBodySlow(S, fixed_only, disc_key, expected_tag, Mask, Shift, seen_init, 0, tag_already_seen, c, ctx, out);
}

noinline fn decodeStructBodySlow(
    comptime S: type,
    comptime fixed_only: bool,
    comptime disc_key: ?[]const u8,
    comptime expected_tag: ?[]const u8,
    comptime Mask: type,
    comptime Shift: type,
    seen_init: Mask,
    next_field_init: usize,
    need_comma: bool,
    c: anytype,
    ctx: anytype,
    out: *S,
) DecodeError!void {
    comptime @setEvalBranchQuota(500_000);
    const sm = comptime meta.structMeta(S);
    const s = @typeInfo(S).@"struct";
    const has_tag = disc_key != null;
    const bit_count = s.field_names.len + @intFromBool(has_tag);

    var seen: Mask = seen_init;
    var next_field: usize = next_field_init;
    var more = if (need_comma) try c.nextItem('}') else try c.firstItem('}');

    members: while (more) : (more = try c.nextItem('}')) {
        const key_start = c.pos;

        if (comptime s.field_names.len > 0) {
            var via_token = false;
            const matched_idx: usize = blk: {
                if (next_field < s.field_names.len) {
                    switch (next_field) {
                        inline 0...(s.field_names.len - 1) => |idx| {
                            if (c.tryToken(comptime comptimeFieldToken(s.field_names[idx]))) {
                                via_token = true;
                                break :blk idx;
                            }
                        },
                        else => unreachable,
                    }
                }
                const key_res = try c.readKeyColon(ctx.name_buf);
                if (key_res != .ok) return c.fail(error.UnknownKey, key_start);
                const key = key_res.ok;

                if (comptime has_tag) {
                    if (cursor.eqlLiteral(disc_key.?, key)) {
                        const tag_bit = @as(Mask, 1) << @as(Shift, s.field_names.len);
                        if (seen & tag_bit != 0) return c.failAt(error.DuplicateKey, key_start, .{ .field = disc_key.? });
                        seen |= tag_bit;
                        const tag_res = c.readKey(ctx.name_buf) catch |err| return attachLeafDiag(c, err, .{ .field = disc_key.? });
                        if (tag_res != .ok or !cursor.eqlLiteral(expected_tag.?, tag_res.ok)) return error.Inconsistent;
                        continue :members;
                    }
                }

                if (matchNameIndex(s.field_names, key)) |idx| break :blk idx;
                return c.fail(error.UnknownKey, key_start);
            };
            switch (matched_idx) {
                inline 0...(s.field_names.len - 1) => |idx| {
                    const fname = s.field_names[idx];
                    const bit = @as(Mask, 1) << @as(Shift, idx);
                    if (seen & bit != 0) return c.failAt(error.DuplicateKey, key_start, .{ .field = fname });
                    seen |= bit;
                    next_field = if (via_token) idx + 1 else s.field_names.len;
                    if (comptime s.field_names.len <= straight_line_max_fields) {
                        try decodeFieldValueFast(s.field_types[idx], fixed_only, sm.fields[idx].max_items, fname, c, ctx, &@field(out.*, fname));
                    } else {
                        try decodeFieldValue(s.field_types[idx], fixed_only, sm.fields[idx].max_items, fname, c, ctx, &@field(out.*, fname));
                    }
                },
                else => unreachable,
            }
        } else {
            const key_res = try c.readKey(ctx.name_buf);
            if (key_res != .ok) return c.fail(error.UnknownKey, key_start);
            try c.consumeByte(':');
            if (comptime has_tag) {
                if (cursor.eqlLiteral(disc_key.?, key_res.ok)) {
                    const tag_bit = @as(Mask, 1) << @as(Shift, s.field_names.len);
                    if (seen & tag_bit != 0) return c.failAt(error.DuplicateKey, key_start, .{ .field = disc_key.? });
                    seen |= tag_bit;
                    const tag_res = c.readKey(ctx.name_buf) catch |err| return attachLeafDiag(c, err, .{ .field = disc_key.? });
                    if (tag_res != .ok or !cursor.eqlLiteral(expected_tag.?, tag_res.ok)) return error.Inconsistent;
                    continue :members;
                }
            }
            return c.fail(error.UnknownKey, key_start);
        }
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
