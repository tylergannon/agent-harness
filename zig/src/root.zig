//! One blocking turn at a time. The caller owns the harness and its options.
const std = @import("std");
pub const codec = @import("codec");
pub const Codex = @import("codex.zig").Codex;
pub const Claude = @import("claude.zig").Claude;
pub const Cancel = @import("process.zig").Cancel;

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
    cancel: ?*const Cancel = null,
};

pub const Tokens = struct {
    input: u64,
    output: u64,
    reasoning: u64,
    cache: struct { read: u64, write: u64 },
};

pub const ModelUsage = struct {
    model: []const u8,
    tokens: Tokens,
    cost_usd: ?f64 = null,
};

pub const Usage = struct {
    /// The provider's breakdown can include work outside the parent messages.
    models: []const ModelUsage = &.{},
    /// Null when resuming with only an ID and no previous counters.
    turn: ?Tokens = null,
    /// Null for providers reporting only per-turn usage.
    session_total: ?Tokens = null,
};

pub const FileChange = struct { path: []const u8, kind: []const u8 };

pub const Text = struct {
    text: []const u8,
    message_id: ?[]const u8 = null,
    index: ?usize = null,
};

pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    /// Complete provider input, including arbitrary nested arguments.
    input_json: ?[]const u8 = null,
    path: ?[]const u8 = null,
    description: ?[]const u8 = null,
    message_id: ?[]const u8 = null,
    index: ?usize = null,
};

pub const ToolResult = struct { id: []const u8, ok: bool, output: []const u8 };
pub const PartKind = enum { text, reasoning, tool_input };
pub const ChildEvent = union(enum) { text: Text, reasoning: Text, tool_started: ToolCall, tool_finished: ToolResult };

/// Strings are borrowed until onEvent returns. Copy only what you keep.
pub const Event = union(enum) {
    session_bound: struct { native_id: []const u8 },
    step_started: struct { message_id: ?[]const u8 = null, model: ?[]const u8 = null },
    part_started: struct {
        message_id: []const u8,
        index: usize,
        kind: PartKind,
        id: ?[]const u8 = null,
        name: ?[]const u8 = null,
    },
    part_delta: struct { message_id: []const u8, index: usize, kind: PartKind, delta: []const u8 },
    text: Text,
    reasoning: Text,
    tool_started: ToolCall,
    tool_finished: ToolResult,
    tool_progress: struct {
        /// ID of the parent call. Child tools have their own IDs.
        id: []const u8,
        role: ?[]const u8,
        child: ChildEvent,
    },
    step_streamed: struct { message_id: []const u8 },
    file_change: struct { id: []const u8, status: []const u8, changes: []const FileChange },
    diagnostic: struct {
        message: []const u8,
        /// A provider error or launch error, as opposed to subprocess stderr.
        failure: bool = false,
    },
    raw_native: struct { json: []const u8 },
    step_ended: struct {
        // Claude reports a step per message, Codex a step per turn.
        message_id: ?[]const u8 = null,
        finish_reason: ?[]const u8 = null,
        tokens: ?Tokens = null,
        turn: ?Tokens = null,
        session_total: ?Tokens = null,
    },
};

pub const Result = struct {
    /// Owned independently of the harness and subsequent turns.
    output: []const u8,
    usage: Usage,

    pub fn deinit(self: Result, gpa: std.mem.Allocator) void {
        gpa.free(self.output);
        for (self.usage.models) |row| gpa.free(row.model);
        gpa.free(self.usage.models);
    }
};

test {
    _ = @import("codex.zig");
    _ = @import("claude.zig");
    _ = @import("process.zig");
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
