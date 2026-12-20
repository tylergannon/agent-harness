const std = @import("std");
const codec = @import("codec");

pub const Access = enum {
    full,
    workspace,
    @"read-only",
};

pub const Provider = enum {
    codex,
    @"codex-app-server",
    claude,
    agy,
    pi,
};

pub const Transport = enum {
    @"codex-exec",
    @"codex-app-server",
    claude,
    agy,
    pi,
};

pub const Caller = enum {
    shell,
    claude,
    codex,
};

pub const Effort = enum {
    none,
    minimal,
    low,
    medium,
    high,
    xhigh,
    max,
};

pub const Lifecycle = enum {
    open,
    closing,
    closed,
};

pub const TurnState = enum {
    idle,
    running,
    uncertain,
};

pub const OutcomeKind = enum {
    completed,
    invalid_schema,
    invalid_output,
    failed,
    uncertain,
};

/// Process termination status (exit code, signal number, or raw wait status).
pub const Term = union(enum) {
    exited: u8,
    signal: u32,
    unknown: u32,

    pub fn isZeroExit(self: Term) bool {
        return switch (self) {
            .exited => |code| code == 0,
            else => false,
        };
    }
};

/// Canonical session identifier: `"session_" ++ 32 lowercase hex`.
pub const SessionId = [40]u8;

/// Maximum length in bytes accepted by `isValidNativeId`.
pub const max_native_id_bytes: usize = 256;

/// Provider-agnostic native session/thread/conversation identifier.
/// Provider-specific syntax (such as Codex's 36-char UUID) is validated inside each provider.
pub const NativeId = []const u8;

/// Provider-owned opaque continuation state persisted inline inside `SessionRecord`
/// so `store.zig` never imports `agent_harness.zig` or provider modules.
pub const Continuation = union(enum) {
    codex_exec: CodexExec,

    pub const CodexExec = struct {
        codex_home: []const u8,
        thread_id: ?[]const u8 = null,
        rollout_relpath: ?[]const u8 = null,

        pub const json_schema = .{ .require_nullable_fields = false };
    };

    pub fn nativeId(self: Continuation) ?[]const u8 {
        return switch (self) {
            .codex_exec => |c| c.thread_id,
        };
    }

    pub fn clone(self: Continuation, alloc: std.mem.Allocator) std.mem.Allocator.Error!Continuation {
        return switch (self) {
            .codex_exec => |c| blk: {
                const codex_home = try alloc.dupe(u8, c.codex_home);
                errdefer alloc.free(codex_home);
                const thread_id = if (c.thread_id) |tid| try alloc.dupe(u8, tid) else null;
                errdefer if (thread_id) |tid| alloc.free(tid);
                const rollout_relpath = if (c.rollout_relpath) |rp| try alloc.dupe(u8, rp) else null;
                break :blk .{
                    .codex_exec = .{
                        .codex_home = codex_home,
                        .thread_id = thread_id,
                        .rollout_relpath = rollout_relpath,
                    },
                };
            },
        };
    }
};

pub const Capabilities = struct {
    resume_session: bool,
    fork: bool,
    steer: bool,
    output_schema: bool,
};

pub const CacheTokens = struct {
    read: u64 = 0,
    write: u64 = 0,
    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const Tokens = struct {
    input: u64 = 0,
    output: u64 = 0,
    reasoning: u64 = 0,
    cache: CacheTokens = .{},
    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const ModelUsage = struct {
    tokens: Tokens = .{},
    cost_usd: ?f64 = null,
    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const UsageMergeError = error{
    TooManyModels,
    OutOfMemory,
};

pub const Usage = struct {
    models: codec.Map(ModelUsage) = .{},
    pub const json_schema = .{ .require_nullable_fields = false };

    pub fn clone(self: Usage, alloc: std.mem.Allocator) std.mem.Allocator.Error!Usage {
        if (self.models.entries.len == 0) return .{ .models = .{ .entries = &.{} } };
        const entries = try alloc.alloc(codec.Map(ModelUsage).Entry, self.models.entries.len);
        var cloned: usize = 0;
        errdefer {
            for (entries[0..cloned]) |e| alloc.free(e.key);
            alloc.free(entries);
        }
        for (self.models.entries, 0..) |e, i| {
            entries[i] = .{
                .key = try alloc.dupe(u8, e.key),
                .value = e.value,
            };
            cloned = i + 1;
        }
        return .{ .models = .{ .entries = entries } };
    }

    pub fn cloneOptional(alloc: std.mem.Allocator, opt: ?Usage) std.mem.Allocator.Error!?Usage {
        const u = opt orelse return null;
        return try u.clone(alloc);
    }

    /// Returns a newly allocated `Usage` combining `self` and `delta` (saturating token
    /// additions, summing optional `cost_usd` per model key).
    pub fn merge(self: Usage, alloc: std.mem.Allocator, delta: Usage) UsageMergeError!Usage {
        return (try mergeUsage(alloc, self, delta)).?;
    }
};

/// Merges two optional `Usage` reports into a newly allocated `Usage` in `alloc`,
/// saturating-adding token counts and summing optional `cost_usd` per model key.
/// Returns `error.TooManyModels` if the combined distinct model count exceeds
/// `codec.Map(ModelUsage).max_entries`. OOM-safe on both arena and GPA allocators.
pub fn mergeUsage(
    alloc: std.mem.Allocator,
    base: ?Usage,
    delta: ?Usage,
) UsageMergeError!?Usage {
    return mergeUsageImpl(alloc, base, delta, true);
}

/// Same as `mergeUsage`, except distinct model keys beyond `codec.Map(ModelUsage).max_entries`
/// are ignored rather than failing with `error.TooManyModels`.
pub fn mergeUsageLossy(
    alloc: std.mem.Allocator,
    base: ?Usage,
    delta: ?Usage,
) std.mem.Allocator.Error!?Usage {
    return mergeUsageImpl(alloc, base, delta, false);
}

fn mergeUsageImpl(
    alloc: std.mem.Allocator,
    base: ?Usage,
    delta: ?Usage,
    comptime strict: bool,
) (if (strict) UsageMergeError else std.mem.Allocator.Error)!?Usage {
    if (base == null and delta == null) return null;
    if (delta == null) return try base.?.clone(alloc);
    if (base == null) return try delta.?.clone(alloc);

    const Entry = codec.Map(ModelUsage).Entry;
    const max_entries = codec.Map(ModelUsage).max_entries;

    var list: std.ArrayList(Entry) = .empty;
    errdefer {
        for (list.items) |e| alloc.free(e.key);
        list.deinit(alloc);
    }

    for (base.?.models.entries) |e| {
        try appendOrMergeModelUsage(alloc, &list, e.key, e.value, max_entries, strict);
    }
    for (delta.?.models.entries) |e| {
        try appendOrMergeModelUsage(alloc, &list, e.key, e.value, max_entries, strict);
    }

    return .{ .models = .{ .entries = try list.toOwnedSlice(alloc) } };
}

fn appendOrMergeModelUsage(
    alloc: std.mem.Allocator,
    list: *std.ArrayList(codec.Map(ModelUsage).Entry),
    key: []const u8,
    add: ModelUsage,
    max_entries: usize,
    comptime strict: bool,
) (if (strict) UsageMergeError else std.mem.Allocator.Error)!void {
    for (list.items) |*cur| {
        if (cur.key.len == key.len and std.mem.eql(u8, cur.key, key)) {
            cur.value.tokens.input +|= add.tokens.input;
            cur.value.tokens.output +|= add.tokens.output;
            cur.value.tokens.reasoning +|= add.tokens.reasoning;
            cur.value.tokens.cache.read +|= add.tokens.cache.read;
            cur.value.tokens.cache.write +|= add.tokens.cache.write;
            cur.value.cost_usd = if (cur.value.cost_usd) |a|
                if (add.cost_usd) |b| a + b else a
            else
                add.cost_usd;
            return;
        }
    }
    if (list.items.len >= max_entries) {
        if (comptime strict) return error.TooManyModels;
        return;
    }
    const key_copy = try alloc.dupe(u8, key);
    errdefer alloc.free(key_copy);
    try list.append(alloc, .{
        .key = key_copy,
        .value = add,
    });
}

pub const TurnOutcome = union(OutcomeKind) {
    completed: struct {
        output: []const u8,
        usage: ?Usage = null,
    },
    invalid_schema: struct {
        reason: []const u8,
    },
    invalid_output: struct {
        output: []const u8,
        reason: []const u8,
        usage: ?Usage = null,
    },
    failed: struct {
        reason: []const u8,
    },
    uncertain: struct {
        request_id: []const u8,
        accepted: bool,
        reason: []const u8,
    },

    pub fn kind(self: TurnOutcome) OutcomeKind {
        return std.meta.activeTag(self);
    }
};

pub const TurnReport = struct {
    arena: std.heap.ArenaAllocator,
    session_id: SessionId,
    native_id: ?[]const u8 = null,
    resumable: bool,
    outcome: TurnOutcome,

    pub fn deinit(self: *TurnReport) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const CloseStopReason = enum {
    timed_out,
    canceled,
};

pub const CloseReport = struct {
    arena: std.heap.ArenaAllocator,
    session_id: SessionId,
    already_closed: bool,
    release_confirmed: bool,
    warning: ?[]const u8 = null,
    stop_reason: ?CloseStopReason = null,

    pub fn deinit(self: *CloseReport) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const HarnessTurnError = error{
    SessionUncertain,
    SessionClosed,
    OutOfMemory,
};

/// Clean post-dispatch stop/interruption classification decoupled from transport internals.
pub const HarnessInterruption = enum {
    none,
    canceled,
    timed_out,
    protocol_error,
    stdout_line_too_long,
};

/// Explicit per-turn request for store-free `AgentHarness` providers.
/// `access` has NO default: library callers must always declare turn access explicitly.
pub const HarnessTurnRequest = struct {
    prompt: []const u8,
    /// Required explicit per-turn filesystem/execution access policy.
    access: Access,
    /// Optional raw inline JSON Schema string (native forwarding + JSON syntax check).
    output_schema: ?[]const u8 = null,
    /// Optional inactivity timeout in milliseconds with zero agent output (`null` = unlimited).
    idle_timeout_ms: ?u64 = null,
    parent_env: ?*const std.process.Environ.Map = null,
    parent_path: ?[]const u8 = null,
};

/// Authoritative turn settlement report returned by `AgentHarness.runTurn`.
pub const HarnessTurnReport = struct {
    arena: std.heap.ArenaAllocator,
    continuation: Continuation,
    accepted: bool,
    dispatch_attempted: bool,
    exec_confirmed: bool = false,
    interruption: HarnessInterruption = .none,
    term: ?Term = null,
    usage: ?Usage = null,
    outcome: TurnOutcome,

    pub fn deinit(self: *HarnessTurnReport) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const HarnessCloseOptions = struct {
    deadline: ?std.Io.Timestamp = null,
    timeout_ms: ?u64 = 60_000,
    parent_env: ?*const std.process.Environ.Map = null,
    parent_path: ?[]const u8 = null,
};

pub const HarnessCloseResult = struct {
    arena: std.heap.ArenaAllocator,
    release_confirmed: bool,
    skipped_no_native_id: bool = false,
    already_archived: bool = false,
    warning: ?[]const u8 = null,
    stop_reason: ?CloseStopReason = null,

    pub fn deinit(self: *HarnessCloseResult) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn isLowerHex(c: u8) bool {
    return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f');
}

pub fn isHex(c: u8) bool {
    return isLowerHex(c) or (c >= 'A' and c <= 'F');
}

pub fn isValidSessionId(s: []const u8) bool {
    if (s.len != @sizeOf(SessionId)) return false;
    if (!std.mem.startsWith(u8, s, "session_")) return false;
    for (s[8..]) |c| {
        if (!isLowerHex(c)) return false;
    }
    return true;
}

pub fn parseSessionId(s: []const u8) ?SessionId {
    if (!isValidSessionId(s)) return null;
    var out: SessionId = undefined;
    @memcpy(&out, s);
    return out;
}

/// Validates a provider-agnostic native session/thread/conversation identifier.
/// Rejects empty strings, lengths above `max_native_id_bytes` (256), invalid UTF-8,
/// NUL and ASCII control bytes (`< 0x20` or `0x7f`), whitespace-only strings,
/// path separators (`/` or `\`), and parent-directory traversal (`..`).
pub fn isValidNativeId(s: []const u8) bool {
    if (s.len == 0 or s.len > max_native_id_bytes) return false;
    if (!std.unicode.utf8ValidateSlice(s)) return false;

    var has_non_space = false;
    for (s, 0..) |c, i| {
        if (c < 0x20 or c == 0x7f) return false;
        if (c == '/' or c == '\\') return false;
        if (c == '.' and i + 1 < s.len and s[i + 1] == '.') return false;
        if (c != ' ') has_non_space = true;
    }
    return has_non_space;
}

/// Lossy-UTF-8-sanitizes `bytes` (replacing invalid/truncated sequences with U+FFFD)
/// and bounds the result to at most `max_bytes` on a UTF-8 codepoint boundary.
pub fn sanitizeBoundUtf8(
    alloc: std.mem.Allocator,
    bytes: []const u8,
    max_bytes: usize,
) std.mem.Allocator.Error![]u8 {
    if (max_bytes == 0) return try alloc.alloc(u8, 0);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    const ellipsis = "...";
    var truncated = false;
    var i: usize = 0;
    while (i < bytes.len) {
        const b = bytes[i];
        var piece: []const u8 = undefined;
        if (b < 0x80) {
            piece = bytes[i .. i + 1];
            i += 1;
        } else {
            const seq_len = std.unicode.utf8ByteSequenceLength(b) catch 0;
            if (seq_len > 0 and i + seq_len <= bytes.len and std.unicode.utf8ValidateSlice(bytes[i .. i + seq_len])) {
                piece = bytes[i .. i + seq_len];
                i += seq_len;
            } else {
                piece = "\u{FFFD}";
                i += 1;
            }
        }
        if (out.items.len + piece.len > max_bytes) {
            truncated = true;
            break;
        }
        try out.appendSlice(alloc, piece);
    }

    if (truncated and max_bytes >= ellipsis.len) {
        while (out.items.len + ellipsis.len > max_bytes) {
            var cut = out.items.len - 1;
            while (cut > 0 and (out.items[cut] & 0xC0) == 0x80) {
                cut -= 1;
            }
            out.items.len = cut;
        }
        try out.appendSlice(alloc, ellipsis);
    }

    return try out.toOwnedSlice(alloc);
}

// ============================================================================
// Pure-data Codex native-arg safety table (shared by config.zig and codex_cli.zig)
// ============================================================================

pub const CodexNativeArgsError = error{
    ForbiddenHarnessArg,
    OutOfMemory,
};

pub const codex_owned_options = [_][]const u8{
    "-s",
    "--sandbox",
    "-C",
    "--cd",
    "-m",
    "--model",
    "--json",
    "--output-schema",
    "--full-auto",
    "--dangerously-bypass-approvals-and-sandbox",
    "-a",
    "--ask-for-approval",
};

pub const codex_owned_config_keys = [_][]const u8{
    "sandbox_mode",
    "approval_policy",
    "model",
    "model_reasoning_effort",
};

/// Rejects Codex native `--harness-args` tokens that would redirect session routing or
/// override any session-owned flag or `-c`/`--config` key in long, short,
/// attached-short, `=value`, or separate-value form.
pub fn checkCodexNativeArgs(
    args: []const []const u8,
    err_alloc: std.mem.Allocator,
    err_msg: ?*[]const u8,
) CodexNativeArgsError!void {
    var expect_codex_config_val = false;

    for (args) |arg| {
        if (arg.len == 0) {
            setErrFmt(err_alloc, err_msg, "native harness arguments must not contain empty tokens", .{});
            return error.ForbiddenHarnessArg;
        }
        if (std.mem.indexOfScalar(u8, arg, 0) != null) {
            setErrFmt(err_alloc, err_msg, "native harness arguments must not contain NUL bytes", .{});
            return error.ForbiddenHarnessArg;
        }

        const config_val: ?[]const u8 = if (expect_codex_config_val)
            arg
        else if (std.mem.startsWith(u8, arg, "--config="))
            arg["--config=".len..]
        else if (arg.len > 2 and std.mem.startsWith(u8, arg, "-c") and !std.mem.startsWith(u8, arg, "--")) blk: {
            const rest = arg[2..];
            break :blk if (rest.len > 0 and rest[0] == '=') rest[1..] else rest;
        } else null;

        if (config_val) |val| {
            expect_codex_config_val = false;
            const raw_key = if (std.mem.indexOfScalar(u8, val, '=')) |eq| val[0..eq] else val;
            const trimmed = std.mem.trim(u8, raw_key, " \t\r\n");
            const unquoted = std.mem.trim(u8, trimmed, "\"'");
            if (sliceContains(&codex_owned_config_keys, unquoted)) {
                setErrFmt(err_alloc, err_msg, "Codex exec argument -c {s} overrides a setting the session owns", .{unquoted});
                return error.ForbiddenHarnessArg;
            }
            continue;
        }

        if (std.mem.eql(u8, arg, "--") or
            std.mem.eql(u8, arg, "resume") or
            std.mem.eql(u8, arg, "fork") or
            std.mem.eql(u8, arg, "review"))
        {
            setErrFmt(err_alloc, err_msg, "Codex exec argument \"{s}\" conflicts with Agent Harness session routing; use --flag=value when passing it as an option value", .{arg});
            return error.ForbiddenHarnessArg;
        }

        if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--config")) {
            expect_codex_config_val = true;
            continue;
        }

        const name = if (std.mem.indexOfScalar(u8, arg, '=')) |eq| arg[0..eq] else arg;
        const key: []const u8 = if (name.len > 2 and name[0] == '-' and name[1] != '-')
            name[0..2]
        else
            name;

        if (sliceContains(&codex_owned_options, key)) {
            setErrFmt(err_alloc, err_msg, "codex-exec: native argument {s} overrides a setting the session owns", .{name});
            return error.ForbiddenHarnessArg;
        }
    }

    if (expect_codex_config_val) {
        setErrFmt(err_alloc, err_msg, "Codex exec argument -c/--config requires a key=value argument", .{});
        return error.ForbiddenHarnessArg;
    }
}

fn sliceContains(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| {
        if (item.len == needle.len and std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

fn setErrFmt(
    alloc: std.mem.Allocator,
    err_msg: ?*[]const u8,
    comptime fmt: []const u8,
    args: anytype,
) void {
    if (err_msg) |out| {
        out.* = std.fmt.allocPrint(alloc, fmt, args) catch "";
    }
}
