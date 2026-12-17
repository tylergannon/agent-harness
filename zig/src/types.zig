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

/// Canonical native thread/conversation UUID (`8-4-4-4-12` lowercase hex).
pub const NativeId = [36]u8;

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
};

/// Borrowed immutable event valid for the duration of a synchronous observer callback.
/// Callers that retain an event past the callback must call `event.dupe(allocator)`.
pub const Event = struct {
    turn: u64,
    seq: u64,
    /// RFC 3339 UTC timestamp `"YYYY-MM-DDTHH:MM:SSZ"` (wire string, never `[20]u8` array).
    ts_rfc3339: []const u8,
    kind: []const u8,
    data_json: []const u8,

    pub fn dupe(self: Event, gpa: std.mem.Allocator) std.mem.Allocator.Error!Event {
        const ts = try gpa.dupe(u8, self.ts_rfc3339);
        errdefer gpa.free(ts);
        const kind = try gpa.dupe(u8, self.kind);
        errdefer gpa.free(kind);
        const data = try gpa.dupe(u8, self.data_json);
        return .{
            .turn = self.turn,
            .seq = self.seq,
            .ts_rfc3339 = ts,
            .kind = kind,
            .data_json = data,
        };
    }

    pub fn deinit(self: Event, gpa: std.mem.Allocator) void {
        gpa.free(self.ts_rfc3339);
        gpa.free(self.kind);
        gpa.free(self.data_json);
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
    native_id: ?NativeId = null,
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

pub const ObserverError = error{
    ObserverFailed,
    OutOfMemory,
};

pub const EventObserver = struct {
    context: *anyopaque,
    onEvent: *const fn (ctx: *anyopaque, event: Event) ObserverError!void,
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
    if (s.len != @sizeOf(NativeId)) return false;
    for (s, 0..) |c, i| {
        switch (i) {
            8, 13, 18, 23 => if (c != '-') return false,
            else => if (!isHex(c)) return false,
        }
    }
    return true;
}

pub fn parseNativeId(s: []const u8) ?NativeId {
    if (!isValidNativeId(s)) return null;
    var out: NativeId = undefined;
    @memcpy(&out, s);
    return out;
}
