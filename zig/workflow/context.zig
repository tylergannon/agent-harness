const std = @import("std");
const types = @import("types.zig");

/// One lexical context binding owned by its scope or snapshot allocator.
pub const Entry = struct {
    key: []const u8,
    value: []const u8,
};

/// Single-write lexical context for one scope.
/// Duplicate writes to the same key within one scope return
/// `error.DuplicateContextKey`; revision happens by shadowing in a child scope.
pub const Context = struct {
    entries: std.ArrayList(Entry) = .empty,

    pub fn deinit(self: *Context, alloc: std.mem.Allocator) void {
        for (self.entries.items) |entry| {
            alloc.free(entry.key);
            alloc.free(entry.value);
        }
        self.entries.deinit(alloc);
    }

    pub fn set(
        self: *Context,
        alloc: std.mem.Allocator,
        key: []const u8,
        value: []const u8,
    ) (error{DuplicateContextKey} || std.mem.Allocator.Error)!void {
        if (self.getLocal(key) != null) return error.DuplicateContextKey;

        const key_copy = try alloc.dupe(u8, key);
        errdefer alloc.free(key_copy);
        const val_copy = try alloc.dupe(u8, value);
        errdefer alloc.free(val_copy);

        try self.entries.append(alloc, .{
            .key = key_copy,
            .value = val_copy,
        });
    }

    pub fn getLocal(self: *const Context, key: []const u8) ?[]const u8 {
        for (self.entries.items) |entry| {
            if (std.mem.eql(u8, entry.key, key)) return entry.value;
        }
        return null;
    }
};

/// Immutable, self-contained flat snapshot of visible parent context.
/// Concurrently executing children read from a snapshot taken before spawn so
/// later parent writes can never race with or leak into running children.
pub const Snapshot = struct {
    entries: []const Entry = &.{},

    pub const empty: Snapshot = .{ .entries = &.{} };

    pub fn deinit(self: *Snapshot, alloc: std.mem.Allocator) void {
        for (self.entries) |entry| {
            alloc.free(entry.key);
            alloc.free(entry.value);
        }
        if (self.entries.len > 0) alloc.free(self.entries);
        self.* = .empty;
    }

    pub fn get(self: *const Snapshot, key: []const u8) ?[]const u8 {
        for (self.entries) |entry| {
            if (std.mem.eql(u8, entry.key, key)) return entry.value;
        }
        return null;
    }
};

/// Builds an immutable flat `Snapshot` merging `parent_snapshot` and `local`
/// (with `local` shadowing `parent_snapshot`, nearest-wins). All keys and
/// values are duplicated into `alloc` so the snapshot owns its bytes.
pub fn buildSnapshot(
    alloc: std.mem.Allocator,
    parent_snapshot: ?*const Snapshot,
    local: *const Context,
) std.mem.Allocator.Error!Snapshot {
    var merged: std.ArrayList(Entry) = .empty;
    errdefer {
        for (merged.items) |e| {
            alloc.free(e.key);
            alloc.free(e.value);
        }
        merged.deinit(alloc);
    }

    if (parent_snapshot) |ps| {
        for (ps.entries) |p_entry| {
            // If `local` shadows this key, emit the shadowed value in place so
            // key ordering stays deterministic and each key appears once.
            const effective_val = local.getLocal(p_entry.key) orelse p_entry.value;
            const k_copy = try alloc.dupe(u8, p_entry.key);
            errdefer alloc.free(k_copy);
            const v_copy = try alloc.dupe(u8, effective_val);
            errdefer alloc.free(v_copy);
            try merged.append(alloc, .{ .key = k_copy, .value = v_copy });
        }
    }

    for (local.entries.items) |l_entry| {
        if (parent_snapshot) |ps| {
            if (ps.get(l_entry.key) != null) continue;
        }
        const k_copy = try alloc.dupe(u8, l_entry.key);
        errdefer alloc.free(k_copy);
        const v_copy = try alloc.dupe(u8, l_entry.value);
        errdefer alloc.free(v_copy);
        try merged.append(alloc, .{ .key = k_copy, .value = v_copy });
    }

    return .{ .entries = try merged.toOwnedSlice(alloc) };
}

/// Nearest-wins lookup across a scope's `local` context and its `inherited`
/// parent snapshot.
pub fn lookup(inherited: ?*const Snapshot, local: *const Context, key: []const u8) ?[]const u8 {
    if (local.getLocal(key)) |v| return v;
    if (inherited) |ps| return ps.get(key);
    return null;
}

const section_prefix = "\n\n## ";
const section_sep = "\n\n";

/// Measures the exact byte length of `renderPrompt` using checked arithmetic
/// and enforces `max_prompt_bytes` BEFORE any allocation.
pub fn measurePrompt(
    inherited: ?*const Snapshot,
    local: *const Context,
    base_prompt: []const u8,
    selected_keys: []const []const u8,
    max_prompt_bytes: usize,
) error{ UnknownContextKey, PromptTooLarge }!usize {
    var total: usize = base_prompt.len;
    if (total > max_prompt_bytes) return error.PromptTooLarge;

    for (selected_keys) |key| {
        const val = lookup(inherited, local, key) orelse return error.UnknownContextKey;
        total = std.math.add(usize, total, section_prefix.len) catch return error.PromptTooLarge;
        total = std.math.add(usize, total, key.len) catch return error.PromptTooLarge;
        total = std.math.add(usize, total, section_sep.len) catch return error.PromptTooLarge;
        total = std.math.add(usize, total, val.len) catch return error.PromptTooLarge;
        if (total > max_prompt_bytes) return error.PromptTooLarge;
    }

    return total;
}

/// Deterministically renders `base_prompt` plus each key in `selected_keys`
/// (in caller order, nearest-wins lookup). Enforces `max_prompt_bytes` before
/// allocating.
///
/// Format:
/// - `selected_keys.len == 0`: exact `base_prompt` bytes.
/// - Otherwise: `base_prompt` followed for each key by `"\n\n## " ++ key ++ "\n\n" ++ value`.
pub fn renderPrompt(
    alloc: std.mem.Allocator,
    inherited: ?*const Snapshot,
    local: *const Context,
    base_prompt: []const u8,
    selected_keys: []const []const u8,
    max_prompt_bytes: usize,
) (error{ UnknownContextKey, PromptTooLarge } || std.mem.Allocator.Error)![]u8 {
    const total = try measurePrompt(inherited, local, base_prompt, selected_keys, max_prompt_bytes);

    const buf = try alloc.alloc(u8, total);
    var pos: usize = 0;

    @memcpy(buf[pos .. pos + base_prompt.len], base_prompt);
    pos += base_prompt.len;

    for (selected_keys) |key| {
        const val = lookup(inherited, local, key).?;
        @memcpy(buf[pos .. pos + section_prefix.len], section_prefix);
        pos += section_prefix.len;
        @memcpy(buf[pos .. pos + key.len], key);
        pos += key.len;
        @memcpy(buf[pos .. pos + section_sep.len], section_sep);
        pos += section_sep.len;
        @memcpy(buf[pos .. pos + val.len], val);
        pos += val.len;
    }

    std.debug.assert(pos == total);
    return buf;
}

/// Renders a bounded corrective follow-up prompt naming the prior codec wire
/// diagnostic (`reason`, `offset`, `path`). Enforces `max_prompt_bytes` before
/// allocating the final prompt bytes.
pub fn renderCorrectionPrompt(
    alloc: std.mem.Allocator,
    base_rendered_prompt: []const u8,
    diag: types.WireDiagnostic,
    max_prompt_bytes: usize,
) (error{PromptTooLarge} || std.mem.Allocator.Error)![]u8 {
    const prefix = "\n\nYour previous answer failed JSON validation (";
    const mid_offset = " at byte ";
    const mid_path = ", path ";
    const suffix = "). Reply with only valid JSON matching the required schema.";

    const reason_name = @tagName(diag.reason);
    var offset_buf: [32]u8 = undefined;
    const offset_str = std.fmt.bufPrint(&offset_buf, "{d}", .{diag.offset}) catch unreachable;

    var total: usize = base_rendered_prompt.len;
    inline for (.{ prefix, reason_name, mid_offset, offset_str, mid_path, diag.path, suffix }) |part| {
        total = std.math.add(usize, total, part.len) catch return error.PromptTooLarge;
        if (total > max_prompt_bytes) return error.PromptTooLarge;
    }

    const buf = try alloc.alloc(u8, total);
    var pos: usize = 0;
    inline for (.{ base_rendered_prompt, prefix, reason_name, mid_offset, offset_str, mid_path, diag.path, suffix }) |part| {
        @memcpy(buf[pos .. pos + part.len], part);
        pos += part.len;
    }
    std.debug.assert(pos == total);
    return buf;
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

test "Context rejects duplicate keys in the same scope" {
    const testing = std.testing;
    var ctx: Context = .{};
    defer ctx.deinit(testing.allocator);

    try ctx.set(testing.allocator, "intent", "ship workflow");
    try testing.expectError(error.DuplicateContextKey, ctx.set(testing.allocator, "intent", "overwrite"));
    try testing.expectEqualStrings("ship workflow", ctx.getLocal("intent").?);
}

test "child shadowing and sibling isolation" {
    const testing = std.testing;

    var parent: Context = .{};
    defer parent.deinit(testing.allocator);
    try parent.set(testing.allocator, "intent", "v1");
    try parent.set(testing.allocator, "draft:a", "draft-a");

    var snap = try buildSnapshot(testing.allocator, null, &parent);
    defer snap.deinit(testing.allocator);

    var sibling_a: Context = .{};
    defer sibling_a.deinit(testing.allocator);
    try sibling_a.set(testing.allocator, "intent", "v2-shadowed");
    try sibling_a.set(testing.allocator, "private_a", "only-a");

    var sibling_b: Context = .{};
    defer sibling_b.deinit(testing.allocator);
    try sibling_b.set(testing.allocator, "private_b", "only-b");

    // Shadowing: sibling_a sees shadowed intent; sibling_b sees parent intent.
    try testing.expectEqualStrings("v2-shadowed", lookup(&snap, &sibling_a, "intent").?);
    try testing.expectEqualStrings("v1", lookup(&snap, &sibling_b, "intent").?);

    // Sibling isolation: neither sees the other's local key.
    try testing.expect(lookup(&snap, &sibling_a, "private_b") == null);
    try testing.expect(lookup(&snap, &sibling_b, "private_a") == null);
}

test "snapshot is immutable against later parent writes" {
    const testing = std.testing;

    var parent: Context = .{};
    defer parent.deinit(testing.allocator);
    try parent.set(testing.allocator, "intent", "initial");

    var snap = try buildSnapshot(testing.allocator, null, &parent);
    defer snap.deinit(testing.allocator);

    // Later parent write must NOT appear in already-taken child snapshot.
    try parent.set(testing.allocator, "late_key", "should-not-leak");

    var child: Context = .{};
    defer child.deinit(testing.allocator);

    try testing.expectEqualStrings("initial", lookup(&snap, &child, "intent").?);
    try testing.expect(lookup(&snap, &child, "late_key") == null);
}

test "renderPrompt enforces key selection, UnknownContextKey, and PromptTooLarge before allocating" {
    const testing = std.testing;

    var ctx: Context = .{};
    defer ctx.deinit(testing.allocator);
    try ctx.set(testing.allocator, "intent", "build review");
    try ctx.set(testing.allocator, "draft:codex", "codex plan");
    try ctx.set(testing.allocator, "secret", "unselected");

    // Selected keys render in caller order; unselected keys stay absent.
    const rendered = try renderPrompt(
        testing.allocator,
        null,
        &ctx,
        "Review peer drafts.",
        &.{ "intent", "draft:codex" },
        1024,
    );
    defer testing.allocator.free(rendered);
    try testing.expectEqualStrings(
        "Review peer drafts.\n\n## intent\n\nbuild review\n\n## draft:codex\n\ncodex plan",
        rendered,
    );
    try testing.expect(std.mem.indexOf(u8, rendered, "unselected") == null);

    // Unknown key fails pre-dispatch.
    try testing.expectError(
        error.UnknownContextKey,
        renderPrompt(testing.failing_allocator, null, &ctx, "Base", &.{"missing"}, 1024),
    );

    // PromptTooLarge fails BEFORE any allocation (verified with failing_allocator).
    try testing.expectError(
        error.PromptTooLarge,
        renderPrompt(testing.failing_allocator, null, &ctx, "Review peer drafts.", &.{ "intent", "draft:codex" }, 20),
    );
}

test "renderCorrectionPrompt includes diagnostic and enforces max_prompt_bytes before allocating" {
    const testing = std.testing;
    const wd: types.WireDiagnostic = .{
        .reason = .MissingKey,
        .offset = 42,
        .path = "$.per_draft[0]",
        .depth = 2,
    };

    const prompt = try renderCorrectionPrompt(testing.allocator, "Base prompt", wd, 512);
    defer testing.allocator.free(prompt);
    try testing.expect(std.mem.indexOf(u8, prompt, "MissingKey") != null);
    try testing.expect(std.mem.indexOf(u8, prompt, "byte 42") != null);
    try testing.expect(std.mem.indexOf(u8, prompt, "$.per_draft[0]") != null);

    try testing.expectError(
        error.PromptTooLarge,
        renderCorrectionPrompt(testing.failing_allocator, "Base prompt", wd, 16),
    );
}
