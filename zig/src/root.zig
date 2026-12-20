//! One blocking turn at a time. The caller owns the harness and its options.
const std = @import("std");
pub const codec = @import("codec");
pub const Codex = @import("codex.zig").Codex;
pub const Claude = @import("claude.zig").Claude;

pub fn nativeId(value: []const u8) ![36]u8 {
    if (value.len != 36) return error.InvalidThreadId;
    for (value, 0..) |c, i| {
        const valid = switch (i) {
            8, 13, 18, 23 => c == '-',
            else => std.ascii.isHex(c),
        };
        if (!valid) return error.InvalidThreadId;
    }
    return value[0..36].*;
}

pub const Access = enum { full, workspace, @"read-only" };
pub const Effort = enum { none, minimal, low, medium, high, xhigh, max };

pub const Turn = struct {
    prompt: []const u8,
    access: Access,
    idle_timeout: ?std.Io.Duration = null,
    schema_path: ?[]const u8 = null,
};

pub const Tokens = struct {
    input: u64,
    output: u64,
    reasoning: u64,
    cache: struct { read: u64, write: u64 },
};

pub const Usage = struct {
    /// Null when resuming with only an ID and no previous counters.
    turn: ?Tokens = null,
    /// Null for providers reporting only per-turn usage.
    session_total: ?Tokens = null,
};

pub const FileChange = struct { path: []const u8, kind: []const u8 };

/// Strings are borrowed until onEvent returns. Copy only what you keep.
pub const Event = union(enum) {
    session_bound: struct { native_id: []const u8 },
    step_started: struct {},
    text: struct { text: []const u8 },
    reasoning: struct { text: []const u8 },
    tool_started: struct { id: []const u8, name: []const u8 },
    tool_finished: struct { id: []const u8, ok: bool, output: []const u8 },
    file_change: struct { id: []const u8, status: []const u8, changes: []const FileChange },
    diagnostic: struct { message: []const u8 },
    raw_native: struct { json: []const u8 },
    step_ended: Usage,
};

pub const Result = struct {
    /// Owned independently of the harness and subsequent turns.
    output: []const u8,
    usage: Usage,

    pub fn deinit(self: Result, gpa: std.mem.Allocator) void {
        gpa.free(self.output);
    }
};

test {
    _ = @import("codex.zig");
    _ = @import("claude.zig");
}

pub const AgentHarness = union(enum) {
    codex_exec: Codex,
    claude: Claude,

    /// A sink implements onEvent(Event) !void. Returning an error stops the turn.
    pub fn runTurn(self: *AgentHarness, io: std.Io, gpa: std.mem.Allocator, turn: Turn, sink: anytype) !Result {
        switch (self.*) {
            inline else => |*provider| return provider.runTurn(io, gpa, turn, sink),
        }
    }
};
