//! One blocking turn at a time. The caller owns the harness and its options.
const std = @import("std");
pub const codec = @import("codec");
pub const Codex = @import("providers/codex.zig").Codex;
pub const CodexAppServer = @import("providers/codex_app_server.zig").CodexAppServer;
pub const Claude = @import("providers/claude.zig").Claude;
pub const Agy = @import("providers/agy.zig").Agy;
pub const Pi = @import("providers/pi.zig").Pi;
pub const PiRouter = @import("providers/pi_router.zig").Router;
pub const Cancel = @import("process.zig").Cancel;
pub const Board = @import("board.zig");
pub const text = @import("text.zig");
pub const worktree = @import("worktree.zig");
pub const seat_worktree = @import("seat_worktree.zig");
pub const Steering = control_impl.Steering;
const control_impl = @import("control.zig");

/// Steering and interrupting, from inside a process or from another one.
pub const control = struct {
    pub const ControlAction = control_impl.ControlAction;
    pub const ControlReceipt = control_impl.ControlReceipt;
    pub const ReceiptStatus = control_impl.ReceiptStatus;
    pub const Server = control_impl.Server;
    pub const send = control_impl.send;
    pub const sweep = control_impl.sweep;
};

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
pub const Release = enum { none, archived, local, unconfirmed };

/// Restricts a provider's built-in tools. An empty `allow` leaves none, and an
/// empty `deny` changes nothing.
pub const ToolFilter = union(enum) { allow: []const []const u8, deny: []const []const u8 };

/// The board as tools for one seated peer: a stdio MCP server the provider
/// starts next to its model. The board and the peer are fixed in `command`, so
/// no argument of the model's chooses them.
pub const BoardTools = struct {
    /// The server's argv. Borrowed for the turn.
    command: []const []const u8,
    /// The same seat, for a provider that runs its tools itself.
    boards_root: []const u8,

    board: []const u8,
    peer: []const u8,
    /// Native sessions that get this board's mail without a seat, as the turn began.
    apps: []const []const u8 = &.{},

    pub const server = "agent_board";

    pub const names = [_][]const u8{ "board_post", "board_read" };

    /// `{"command":…,"args":[…]}`, the shape Claude and Antigravity both read.
    pub fn writeServerJson(self: BoardTools, writer: *std.Io.Writer) !void {
        try writer.writeAll("{\"command\":");
        try codec.Json([]const u8).encode(writer, self.command[0]);
        try writer.writeAll(",\"args\":");
        try codec.Json([]const []const u8).encode(writer, self.command[1..]);
        try writer.writeByte('}');
    }
};

pub const Turn = struct {
    prompt: []const u8,
    access: Access,
    /// Set for a turn seated on a board. A provider that cannot offer them leaves them out.
    board_tools: ?BoardTools = null,
    idle_timeout: ?std.Io.Duration = null,
    schema_path: ?[]const u8 = null,
    cancel: ?*const Cancel = null,
    /// Takes steers and interrupts for this turn, on providers that support
    /// them. Close it once the turn returns.
    steering: ?*Steering = null,
};

pub const Tokens = struct {
    input: u64,
    output: u64,
    reasoning: u64,
    cache: struct { read: u64, write: u64 },

    pub fn add(self: Tokens, other: Tokens) Tokens {
        return .{
            .input = self.input +| other.input,
            .output = self.output +| other.output,
            .reasoning = self.reasoning +| other.reasoning,
            .cache = .{
                .read = self.cache.read +| other.cache.read,
                .write = self.cache.write +| other.cache.write,
            },
        };
    }
};

pub const Usage = struct {
    /// Null when resuming with only an ID and no previous counters.
    turn: ?Tokens = null,
    /// Null for providers reporting only per-turn usage.
    session_total: ?Tokens = null,
};

pub const FileChange = struct { path: []const u8, kind: []const u8 };

pub const Text = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    ts_ms: i64 = 0,
    text: []const u8,
    index: ?usize = null,
    final: ?bool = null,
    parent: ?[]const u8 = null,
};

pub const ToolCall = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    ts_ms: i64 = 0,
    id: []const u8,
    name: []const u8,
    description: ?[]const u8 = null,
    path: ?[]const u8 = null,
    /// Complete provider input, including arbitrary nested arguments.
    input_json: ?[]const u8 = null,
    index: ?usize = null,
    parent: ?[]const u8 = null,
};

pub const ToolResult = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    ts_ms: i64 = 0,
    id: []const u8,
    ok: bool,
    exit_code: ?i32 = null,
    output: []const u8,
    /// Size of the complete output, which can exceed `output` on stderr.
    output_bytes: ?u64 = null,
    truncated: ?bool = null,
    parent: ?[]const u8 = null,
};

pub const PartKind = enum { text, reasoning, tool_input };

/// The unified event stream shared by providers and `--events`.
/// Slices are borrowed until onEvent returns. Copy only what you keep.
pub const Event = union(enum) {
    run_started: struct {
        ts_ms: i64 = 0,
        session_id: []const u8,
        run_id: []const u8,
        session_path: []const u8,
        access: Access,
        resume_command: []const u8,
    },
    session_bound: struct {
        pub const json_schema = .{ .require_nullable_fields = false };

        ts_ms: i64 = 0,
        session_id: ?[]const u8 = null,
        native_id: []const u8,
    },
    run_finished: struct {
        pub const json_schema = .{ .require_nullable_fields = false };

        ts_ms: i64 = 0,
        ok: bool,
        diagnostic: ?[]const u8 = null,
        usage: Usage = .{},
        resumable: bool,
        /// Present only when the session is resumable.
        resume_command: ?[]const u8 = null,
        access: Access,
        /// The board message that carries the answer, with `--post-answer`.
        posted_seq: ?u64 = null,
    },
    session_closed: struct {
        pub const json_schema = .{ .require_nullable_fields = false };

        ts_ms: i64 = 0,
        session_id: []const u8,
        release: Release,
        warning: ?[]const u8 = null,
    },
    step_started: struct {
        pub const json_schema = .{ .require_nullable_fields = false };

        ts_ms: i64 = 0,
        step: u32,
        message_id: ?[]const u8 = null,
        model: ?[]const u8 = null,
    },
    part_started: struct {
        pub const json_schema = .{ .require_nullable_fields = false };

        ts_ms: i64 = 0,
        step: u32,
        index: usize,
        kind: PartKind,
        id: ?[]const u8 = null,
        name: ?[]const u8 = null,
    },
    part_delta: struct { ts_ms: i64 = 0, step: u32, index: usize, kind: PartKind, delta: []const u8 },
    text: Text,
    reasoning: Text,
    tool_started: ToolCall,
    tool_finished: ToolResult,
    step_streamed: struct { ts_ms: i64 = 0, step: u32 },
    file_change: struct { ts_ms: i64 = 0, id: []const u8, status: []const u8, changes: []const FileChange },
    diagnostic: struct {
        ts_ms: i64 = 0,
        message: []const u8,
        /// A provider error or launch error, as opposed to subprocess stderr.
        failure: bool = false,
    },
    raw_native: struct { ts_ms: i64 = 0, json: []const u8 },
    step_ended: struct {
        pub const json_schema = .{ .require_nullable_fields = false };

        ts_ms: i64 = 0,
        // Claude reports a step per message, Codex a step per turn.
        step: u32,
        finish_reason: ?[]const u8 = null,
        tokens: ?Tokens = null,
        turn: ?Tokens = null,
        session_total: ?Tokens = null,
    },
};

test "Event is supported by the JSON codec and carries ts_ms first" {
    _ = codec.Json(Event);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try codec.Json(Event).encode(&out.writer, .{ .diagnostic = .{ .ts_ms = 1700000000001, .message = "ok" } });
    try std.testing.expectStringStartsWith(out.written(), "{\"type\":\"diagnostic\",\"ts_ms\":1700000000001,");
}

test "tagged union schema uses anyOf instead of oneOf for Codex strict mode" {
    const Shape = struct {
        shape: union(enum) {
            circle: struct { r: f64 },
            square: struct { side: f64 },
        },
    };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try codec.Json(Shape).writeSchema(&out.writer, .{});
    const schema = out.written();
    try std.testing.expect(std.mem.find(u8, schema, "\"oneOf\"") == null);
    try std.testing.expect(std.mem.find(u8, schema, "\"anyOf\"") != null);
}

pub const Result = struct {
    /// Owned independently of the harness and subsequent turns.
    output: []const u8,
    usage: Usage,

    pub fn deinit(self: Result, gpa: std.mem.Allocator) void {
        gpa.free(self.output);
    }
};

test {
    _ = @import("text.zig");
    _ = @import("poll.zig");
    _ = @import("providers/codex.zig");
    _ = @import("providers/codex_stream.zig");
    _ = @import("providers/codex_app_server.zig");
    _ = @import("providers/claude_stream.zig");
    _ = @import("providers/claude.zig");
    _ = @import("providers/agy.zig");
    _ = @import("process.zig");
    _ = @import("board/core.zig");
    _ = @import("board/preamble.zig");
    _ = @import("board/tools.zig");
    _ = @import("worktree.zig");
    _ = @import("seat_worktree.zig");
    _ = @import("ws.zig");
    _ = @import("control.zig");
    _ = @import("providers/pi_router.zig");
    _ = @import("providers/pi_http.zig");
    _ = @import("providers/pi_tools.zig");
    _ = @import("providers/pi_history.zig");
    _ = @import("providers/pi.zig");
}

pub const AgentHarness = union(enum) {
    codex_exec: Codex,
    codex_app_server: CodexAppServer,
    claude: Claude,
    agy: Agy,
    pi: Pi,

    /// A sink implements onEvent(Event) !void. Returning an error stops the turn.
    pub fn runTurn(self: *AgentHarness, io: std.Io, gpa: std.mem.Allocator, turn: Turn, sink: anytype) !Result {
        switch (self.*) {
            inline else => |*provider| return provider.runTurn(io, gpa, turn, sink),
        }
    }
};
