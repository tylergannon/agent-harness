//! One blocking turn at a time. The caller owns the harness and its options.
const std = @import("std");
const codec_pkg = @import("codec");
pub const codec = struct {
    pub const max_depth = codec_pkg.max_depth;
    pub const default_stack_threshold = codec_pkg.default_stack_threshold;
    pub const WireError = codec_pkg.WireError;
    pub const Reason = codec_pkg.Reason;
    pub const ResourceError = codec_pkg.ResourceError;
    pub const DecodeError = codec_pkg.DecodeError;
    pub const EncodeError = codec_pkg.EncodeError;
    pub const Segment = codec_pkg.Segment;
    pub const Diagnostic = codec_pkg.Diagnostic;
    pub const SchemaOptions = codec_pkg.SchemaOptions;
    pub const EncodeOptions = codec_pkg.EncodeOptions;
    pub const ToonOptions = codec_pkg.ToonOptions;
    pub const ToonDelimiter = codec_pkg.ToonDelimiter;
    pub const toon_spec_version = codec_pkg.toon_spec_version;
    pub const FixedWorkspace = codec_pkg.FixedWorkspace;
    pub const ExpandableWorkspace = codec_pkg.ExpandableWorkspace;
    pub const Map = codec_pkg.Map;
    pub const Json = codec_pkg.Json;
    pub const Toon = codec_pkg.Toon;
    pub const Codec = codec_pkg.Json;
};
pub const Codex = @import("codex.zig").Codex;
pub const CodexAppServer = @import("codex_app_server.zig").CodexAppServer;
pub const Claude = @import("claude.zig").Claude;
pub const Agy = @import("agy.zig").Agy;
pub const Pi = @import("pi.zig").Pi;
pub const PiRouter = @import("pi_http.zig").Router;
pub const secret = @import("secret.zig");
pub const Cancel = @import("process.zig").Cancel;
pub const Board = @import("board.zig");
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

pub const Turn = struct {
    prompt: []const u8,
    access: Access,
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

/// The unified event stream shared by providers, `--events`, and `events.jsonl`.
/// Slices are borrowed until onEvent returns. Copy only what you keep.
pub const Event = union(enum) {
    run_started: struct {
        ts_ms: i64 = 0,
        session_id: []const u8,
        run_id: []const u8,
        session_path: []const u8,
        run_path: []const u8,
        events_path: []const u8,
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
    _ = codec.Codec(Event);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try codec.Codec(Event).encode(&out.writer, .{ .diagnostic = .{ .ts_ms = 1700000000001, .message = "ok" } });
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
    try codec.Codec(Shape).writeSchema(&out.writer, .{});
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
        for (self.usage.models) |row| gpa.free(row.model);
        gpa.free(self.usage.models);
    }
};

test {
    _ = @import("codex.zig");
    _ = @import("codex_app_server.zig");
    _ = @import("claude.zig");
    _ = @import("agy.zig");
    _ = @import("process.zig");
    _ = @import("board.zig");
    _ = @import("ws.zig");
    _ = @import("control.zig");
    _ = @import("pi_http.zig");
    _ = @import("pi_tools.zig");
    _ = @import("pi_history.zig");
    _ = @import("pi.zig");
    _ = @import("secret.zig");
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
