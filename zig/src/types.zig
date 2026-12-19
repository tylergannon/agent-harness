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

/// Canonical session identifier: `"session_" ++ 32 lowercase hex`.
pub const SessionId = [40]u8;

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
            .codex_exec => |c| .{
                .codex_exec = .{
                    .codex_home = try alloc.dupe(u8, c.codex_home),
                    .thread_id = if (c.thread_id) |tid| try alloc.dupe(u8, tid) else null,
                    .rollout_relpath = if (c.rollout_relpath) |rp| try alloc.dupe(u8, rp) else null,
                },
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

pub const Usage = struct {
    models: codec.Map(ModelUsage) = .{},
    pub const json_schema = .{ .require_nullable_fields = false };

    pub fn clone(self: Usage, alloc: std.mem.Allocator) std.mem.Allocator.Error!Usage {
        if (self.models.entries.len == 0) return .{ .models = .{ .entries = &.{} } };
        const entries = try alloc.alloc(codec.Map(ModelUsage).Entry, self.models.entries.len);
        for (self.models.entries, 0..) |e, i| {
            entries[i] = .{
                .key = try alloc.dupe(u8, e.key),
                .value = e.value,
            };
        }
        return .{ .models = .{ .entries = entries } };
    }

    pub fn cloneOptional(alloc: std.mem.Allocator, opt: ?Usage) std.mem.Allocator.Error!?Usage {
        const u = opt orelse return null;
        return try u.clone(alloc);
    }
};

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

pub const SteerError = error{
    Unsupported,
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

pub fn isValidNativeId(s: []const u8) bool {
    if (s.len == 0) return false;
    return std.unicode.utf8ValidateSlice(s);
}
