const std = @import("std");
const agent = @import("root.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const Claude = struct {
    workdir: []const u8 = ".",
    model: ?[]const u8 = null,
    effort: ?agent.Effort = null,
    /// Once Claude binds a session, subsequent turns resume that ID.
    session: union(enum) { fresh, existing: [36]u8, fork: [36]u8 } = .fresh,

    pub fn validate(access: agent.Access, effort: ?agent.Effort) !void {
        if (access == .workspace) return error.ClaudeWorkspaceUnsupported;
        if (effort == .none or effort == .minimal) return error.InvalidEffort;
    }

    pub fn runTurn(self: *Claude, io: Io, gpa: Allocator, turn: agent.Turn, sink: anytype) !agent.Result {
        try validate(turn.access, self.effort);
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(gpa);
        try args.appendSlice(gpa, &.{ "claude", "-p", "--verbose", "--output-format", "stream-json" });
        switch (turn.access) {
            .full => try args.append(gpa, "--dangerously-skip-permissions"),
            .@"read-only" => try args.appendSlice(gpa, &.{ "--permission-mode", "plan" }),
            .workspace => unreachable,
        }
        if (self.model) |model| try args.appendSlice(gpa, &.{ "--model", model });
        if (self.effort) |effort| try args.appendSlice(gpa, &.{ "--effort", @tagName(effort) });
        switch (self.session) {
            .fresh => {},
            .existing => |*id| try args.appendSlice(gpa, &.{ "--resume", id }),
            .fork => |*id| try args.appendSlice(gpa, &.{ "--resume", id, "--fork-session" }),
        }
        const schema = if (turn.schema_path) |path| try Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited) else null;
        defer if (schema) |bytes| gpa.free(bytes);
        if (schema) |bytes| try args.appendSlice(gpa, &.{ "--json-schema", bytes });

        var stream: Stream = .{ .claude = self, .structured = schema != null };
        errdefer if (stream.result) |result| result.deinit(gpa);
        const term = try @import("process.zig").run(io, gpa, args.items, .{ .path = self.workdir }, turn, &stream, sink);
        if (!term.success()) return error.ClaudeFailed;
        return stream.result orelse error.IncompleteTurn;
    }
};

const Block = struct {
    type: []const u8,
    text: []const u8 = "",
    thinking: []const u8 = "",
    id: []const u8 = "",
    name: []const u8 = "",
    tool_use_id: []const u8 = "",
    is_error: bool = false,
    content: std.json.Value = .null,
};

const Message = struct {
    message: struct { content: []const Block },
    tool_use_result: FileResult = .{},

    fn emit(self: Message, scratch: Allocator, raw: agent.Event, sink: anytype) !void {
        for (self.message.content) |block| {
            if (eql(u8, block.type, "text")) {
                try sink.onEvent(agent.Event{ .text = .{ .text = block.text } });
            } else if (eql(u8, block.type, "thinking")) {
                if (block.thinking.len > 0) try sink.onEvent(agent.Event{ .reasoning = .{ .text = block.thinking } });
            } else if (eql(u8, block.type, "tool_use")) {
                try sink.onEvent(agent.Event{ .tool_started = .{ .id = block.id, .name = block.name } });
            } else if (eql(u8, block.type, "tool_result")) {
                try sink.onEvent(agent.Event{ .tool_finished = .{
                    .id = block.tool_use_id,
                    .ok = !block.is_error,
                    .output = switch (block.content) {
                        .string => |text| text,
                        .null => "",
                        else => try std.json.Stringify.valueAlloc(scratch, block.content, .{}),
                    },
                } });
                const change = self.tool_use_result.change orelse continue;
                if (block.is_error or self.message.content.len != 1) continue;
                try sink.onEvent(agent.Event{ .file_change = .{
                    .id = block.tool_use_id,
                    .status = "completed",
                    .changes = &.{change},
                } });
            } else try sink.onEvent(raw);
        }
    }
};

// Claude attaches file metadata to the tool result, so no tool arguments
// or paths have to survive across callbacks. Other tools can return scalars.
const FileResult = struct {
    change: ?agent.FileChange = null,

    pub fn jsonParse(allocator: Allocator, source: anytype, opts: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!FileResult {
        if (try source.peekNextTokenType() != .object_begin) {
            try source.skipValue();
            return .{};
        }
        const file = try std.json.innerParse(struct {
            filePath: ?[]const u8 = null,
            type: []const u8 = "",
            oldString: ?[]const u8 = null,
        }, allocator, source, opts);
        const path = file.filePath orelse return .{};
        const kind: []const u8 = if (eql(u8, file.type, "create"))
            "add"
        else if (file.oldString != null or eql(u8, file.type, "update"))
            "update"
        else
            return .{};
        return .{ .change = .{ .path = path, .kind = kind } };
    }
};

const Completion = struct {
    is_error: bool = false,
    result: ?[]const u8 = null,
    structured_output: ?std.json.Value = null,
    errors: []const []const u8 = &.{},
    startup_failure_reason: ?[]const u8 = null,
    usage: ?struct {
        input_tokens: u64,
        output_tokens: u64,
        cache_read_input_tokens: ?u64 = null,
        cache_creation_input_tokens: ?u64 = null,
        output_tokens_details: ?struct { thinking_tokens: u64 = 0 } = null,
    } = null,

    fn usageCounts(self: Completion) agent.Usage {
        const u = self.usage orelse return .{};
        const thinking = if (u.output_tokens_details) |d| d.thinking_tokens else 0;
        // Only the terminal result counts the entire invocation. Multiple
        // assistant blocks can carry the same partial usage snapshot.
        return .{ .turn = .{
            .input = u.input_tokens,
            .output = u.output_tokens -| thinking,
            .reasoning = thinking,
            .cache = .{ .read = u.cache_read_input_tokens orelse 0, .write = u.cache_creation_input_tokens orelse 0 },
        } };
    }
};

const Stream = struct {
    claude: *Claude,
    structured: bool,
    bound: bool = false,
    result: ?agent.Result = null,

    pub fn onLine(self: *Stream, gpa: Allocator, scratch: Allocator, line: []const u8, sink: anytype) !void {
        const Header = struct {
            type: []const u8,
            subtype: []const u8 = "",
            session_id: ?[]const u8 = null,
            parent_tool_use_id: ?[]const u8 = null,
        };
        const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .parse_numbers = false };
        const msg = try std.json.parseFromSliceLeaky(Header, scratch, line, opts);
        const raw: agent.Event = .{ .raw_native = .{ .json = line } };
        if (msg.parent_tool_use_id != null) return sink.onEvent(raw);
        if (eql(u8, msg.type, "system") and eql(u8, msg.subtype, "init")) {
            if (self.bound) return error.UnexpectedThread;
            const id = try agent.nativeId(msg.session_id orelse return error.MissingThread);
            switch (self.claude.session) {
                .fresh => {},
                .existing => |expected| if (!eql(u8, &expected, &id)) return error.UnexpectedThread,
                .fork => |parent| if (eql(u8, &parent, &id)) return error.UnexpectedThread,
            }
            self.claude.session = .{ .existing = id };
            self.bound = true;
            try sink.onEvent(agent.Event{ .session_bound = .{ .native_id = &self.claude.session.existing } });
            return sink.onEvent(agent.Event{ .step_started = .{} });
        }
        if (self.bound) {
            if (msg.session_id) |id| if (!eql(u8, id, &self.claude.session.existing)) return error.UnexpectedThread;
        }
        if (eql(u8, msg.type, "result")) {
            const end = try std.json.parseFromSliceLeaky(Completion, scratch, line, opts);
            if (end.is_error or !eql(u8, msg.subtype, "success")) {
                // Startup failures already print the explanation on stderr.
                if (end.startup_failure_reason) |reason| {
                    try sink.onEvent(agent.Event{ .diagnostic = .{ .message = reason } });
                } else for (end.errors) |message| try sink.onEvent(agent.Event{ .diagnostic = .{ .message = message } });
                if (end.result) |message| try sink.onEvent(agent.Event{ .diagnostic = .{ .message = message } });
                return error.ClaudeFailed;
            }
            if (!self.bound or self.result != null) return error.UnexpectedTurn;
            if (msg.session_id == null) return error.MissingThread;
            const output = if (self.structured)
                try std.json.Stringify.valueAlloc(gpa, end.structured_output orelse return error.MissingStructuredOutput, .{})
            else
                try gpa.dupe(u8, end.result orelse return error.MissingAnswer);
            self.result = .{ .output = output, .usage = end.usageCounts() };
            return sink.onEvent(agent.Event{ .step_ended = self.result.?.usage });
        }
        if (!eql(u8, msg.type, "assistant") and !eql(u8, msg.type, "user")) return sink.onEvent(raw);
        if (!self.bound or self.result != null) return error.UnexpectedTurn;
        const frame = try std.json.parseFromSliceLeaky(Message, scratch, line, opts);
        try frame.emit(scratch, raw, sink);
    }
};

test "a fork retains its new ID and only the terminal structured answer and turn counts" {
    const gpa = std.testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var claude: Claude = .{ .session = .{ .fork = try agent.nativeId("11111111-1111-4111-8111-111111111111") } };
    var stream: Stream = .{ .claude = &claude, .structured = true };
    defer if (stream.result) |r| r.deinit(gpa);
    const sink = struct {
        pub fn onEvent(_: @This(), _: agent.Event) !void {}
    }{};
    const lines = [_][]const u8{
        \\{"type":"system","subtype":"init","session_id":"22222222-2222-4222-8222-222222222222"}
        ,
        \\{"type":"assistant","message":{"content":[{"type":"text","text":"Working"}],"usage":{"output_tokens":30}}}
        ,
        \\{"type":"result","subtype":"success","session_id":"22222222-2222-4222-8222-222222222222","result":"done","structured_output":{"rate":0.0500},"usage":{"input_tokens":2,"cache_creation_input_tokens":30633,"output_tokens":271,"output_tokens_details":{"thinking_tokens":166}}}
        ,
    };
    for (lines) |line| {
        const bytes = try scratch.allocator().dupe(u8, line);
        try stream.onLine(gpa, scratch.allocator(), bytes, sink);
        _ = scratch.reset(.free_all);
    }
    try std.testing.expectEqualStrings("22222222-2222-4222-8222-222222222222", &claude.session.existing);
    const result = stream.result.?;
    try std.testing.expectEqualStrings("{\"rate\":0.0500}", result.output);
    try std.testing.expect(result.usage.session_total == null);
    try std.testing.expectEqual(105, result.usage.turn.?.output);
    try std.testing.expectEqual(166, result.usage.turn.?.reasoning);
    try std.testing.expectEqual(30633, result.usage.turn.?.cache.write);
}

test "a failed tool result does not report a file change" {
    const gpa = std.testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var claude: Claude = .{};
    var stream: Stream = .{ .claude = &claude, .structured = false, .bound = true };
    var sink = struct {
        seen: bool = false,

        pub fn onEvent(self: *@This(), event: agent.Event) !void {
            try std.testing.expect(event == .tool_finished);
            try std.testing.expect(!event.tool_finished.ok);
            try std.testing.expectEqualStrings("denied", event.tool_finished.output);
            self.seen = true;
        }
    }{};
    try stream.onLine(gpa, scratch.allocator(),
        \\{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"edit","is_error":true,"content":"denied"}]},"tool_use_result":{"type":"create","filePath":"summary.md"}}
    , &sink);
    try std.testing.expect(sink.seen);
}
