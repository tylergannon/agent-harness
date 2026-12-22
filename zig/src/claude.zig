const std = @import("std");
const agent = @import("root.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const Claude = struct {
    workdir: []const u8 = ".",
    model: ?[]const u8 = null,
    effort: ?agent.Effort = null,
    /// Optional environment borrowed for the provider's subprocess.
    environ_map: ?*const std.process.Environ.Map = null,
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
        try args.appendSlice(gpa, &.{ "claude", "-p", "--verbose", "--output-format", "stream-json", "--include-partial-messages" });
        switch (turn.access) {
            .full => try args.append(gpa, "--dangerously-skip-permissions"),
            .@"read-only" => try args.appendSlice(gpa, &.{
                "--permission-mode",   "dontAsk",
                "--tools",             "Read,Glob,Grep",
                "--allowed-tools",     "Read,Glob,Grep",
                "--strict-mcp-config",
            }),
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

        var env = if (self.environ_map) |map| try map.clone(gpa) else null;
        defer if (env) |*map| map.deinit();
        if (env) |*map| {
            _ = map.swapRemove("CLAUDECODE");
            _ = map.swapRemove("CLAUDE_CODE_EFFORT_LEVEL");
        }

        var stream: Stream = .{ .claude = self, .structured = schema != null };
        defer if (stream.step) |s| s.arena.deinit();
        errdefer if (stream.result) |result| result.deinit(gpa);
        const term = try @import("process.zig").run(io, gpa, .{
            .argv = args.items,
            .cwd = .{ .path = self.workdir },
            .environ_map = if (env) |*map| map else null,
        }, turn, &stream, sink);
        if (stream.terminationError(term)) |err| return err;
        return stream.result orelse error.IncompleteTurn;
    }
};

const Counters = struct {
    input_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
    cache_read_input_tokens: ?u64 = null,
    cache_creation_input_tokens: ?u64 = null,
    output_tokens_details: ?struct { thinking_tokens: u64 = 0 } = null,

    // message_start supplies the prompt counts. A delta replaces only
    // the counters it contains, with output still inclusive of thinking.
    fn update(self: *Counters, newer: Counters) void {
        inline for (@typeInfo(Counters).@"struct".field_names) |f| {
            if (@field(newer, f)) |value| @field(self, f) = value;
        }
    }

    fn tokens(self: Counters) agent.Tokens {
        const thinking = if (self.output_tokens_details) |d| d.thinking_tokens else 0;
        return .{
            .input = self.input_tokens orelse 0,
            .output = (self.output_tokens orelse 0) -| thinking,
            .reasoning = thinking,
            .cache = .{ .read = self.cache_read_input_tokens orelse 0, .write = self.cache_creation_input_tokens orelse 0 },
        };
    }
};

const Partial = struct {
    type: []const u8,
    message: ?struct { id: []const u8, model: []const u8, usage: Counters = .{} } = null,
    index: usize = 0,
    content_block: ?struct { type: []const u8, id: ?[]const u8 = null, name: ?[]const u8 = null } = null,
    delta: struct {
        text: ?[]const u8 = null,
        thinking: ?[]const u8 = null,
        partial_json: ?[]const u8 = null,
        stop_reason: ?[]const u8 = null,
    } = .{},
    usage: Counters = .{},
};

// Only pending tool IDs and the stop reason have to outlive the line buffer. The
// assistant frames already carry complete blocks, including tool input.
const Step = struct {
    arena: std.heap.ArenaAllocator,
    num: u32,
    index: ?usize = null,
    pending: std.StringHashMapUnmanaged(void) = .empty,
    usage: Counters,
    reason: ?[]const u8 = null,
    streamed: bool = false,

    fn accept(self: *Step, part: Partial, sink: anytype) !void {
        if (part.content_block) |block| {
            self.index = part.index;
            const kind: agent.PartKind = if (eql(u8, block.type, "text"))
                .text
            else if (eql(u8, block.type, "thinking"))
                .reasoning
            else if (eql(u8, block.type, "tool_use"))
                .tool_input
            else
                return;
            try sink.onEvent(agent.Event{ .part_started = .{
                .step = self.num,
                .index = part.index,
                .kind = kind,
                .id = block.id,
                .name = block.name,
            } });
        } else if (eql(u8, part.type, "content_block_delta")) {
            const d = part.delta;
            try sink.onEvent(agent.Event{ .part_delta = .{
                .step = self.num,
                .index = part.index,
                .kind = if (d.text != null) .text else if (d.thinking != null) .reasoning else .tool_input,
                .delta = d.text orelse d.thinking orelse d.partial_json orelse return,
            } });
        } else if (eql(u8, part.type, "message_delta")) {
            if (part.delta.stop_reason) |reason| self.reason = try self.arena.allocator().dupe(u8, reason);
            self.usage.update(part.usage);
        } else if (eql(u8, part.type, "message_stop")) {
            self.streamed = true;
            try sink.onEvent(agent.Event{ .step_streamed = .{ .step = self.num } });
        }
    }
};

const Block = struct {
    type: []const u8,
    text: []const u8 = "",
    thinking: []const u8 = "",
    id: []const u8 = "",
    name: []const u8 = "",
    input: std.json.Value = .null,
    tool_use_id: []const u8 = "",
    is_error: bool = false,
    content: std.json.Value = .null,

    fn inputString(self: Block, key: []const u8) ?[]const u8 {
        if (self.input != .object) return null;
        const value = self.input.object.get(key) orelse return null;
        return if (value == .string) value.string else null;
    }
};

const Message = struct {
    message: struct { content: []const Block },
    tool_use_result: FileResult = .{},

    fn emit(self: Message, scratch: Allocator, step: ?*Step, parent: ?[]const u8, raw: agent.Event, sink: anytype) !void {
        for (self.message.content, 0..) |block, i| {
            const index = if (self.message.content.len > 1) i else if (step) |s| s.index else null;
            const event: agent.Event = if (eql(u8, block.type, "text"))
                .{ .text = .{ .text = block.text, .index = index, .parent = parent } }
            else if (eql(u8, block.type, "thinking"))
                .{ .reasoning = .{ .text = block.thinking, .index = index, .parent = parent } }
            else if (eql(u8, block.type, "tool_use"))
                .{ .tool_started = .{
                    .id = block.id,
                    .name = block.name,
                    .description = block.inputString("description"),
                    .path = block.inputString("file_path"),
                    .input_json = try std.json.Stringify.valueAlloc(scratch, block.input, .{}),
                    .index = index,
                    .parent = parent,
                } }
            else if (eql(u8, block.type, "tool_result"))
                .{ .tool_finished = .{
                    .id = block.tool_use_id,
                    .ok = !block.is_error,
                    .output = switch (block.content) {
                        .string => |text| text,
                        .null => "",
                        else => try std.json.Stringify.valueAlloc(scratch, block.content, .{}),
                    },
                    .parent = parent,
                } }
            else
                raw;
            try sink.onEvent(event);
            if (parent != null) continue;
            if (step) |s| switch (event) {
                .tool_started => |call| {
                    const arena = s.arena.allocator();
                    try s.pending.put(arena, try arena.dupe(u8, call.id), {});
                },
                .tool_finished => |result| _ = s.pending.remove(result.id),
                else => {},
            };
            if (event == .tool_finished and event.tool_finished.ok and self.message.content.len == 1) {
                const change = self.tool_use_result.change orelse continue;
                try sink.onEvent(agent.Event{ .file_change = .{
                    .id = block.tool_use_id,
                    .status = "completed",
                    .changes = &.{change},
                } });
            }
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
    usage: ?Counters = null,
    modelUsage: std.json.ArrayHashMap(struct {
        inputTokens: u64,
        outputTokens: u64,
        thinkingTokens: u64 = 0,
        cacheReadInputTokens: u64 = 0,
        cacheCreationInputTokens: u64 = 0,
        costUSD: ?f64 = null,
    }) = .{},

    fn report(self: Completion, gpa: Allocator) !agent.Usage {
        const map = self.modelUsage.map;
        const rows = try gpa.alloc(agent.ModelUsage, map.count());
        var filled: usize = 0;
        errdefer {
            for (rows[0..filled]) |row| gpa.free(row.model);
            gpa.free(rows);
        }
        for (rows, map.keys(), map.values()) |*row, name, u| {
            row.* = .{
                .model = try gpa.dupe(u8, name),
                .tokens = .{
                    .input = u.inputTokens,
                    .output = u.outputTokens -| u.thinkingTokens,
                    .reasoning = u.thinkingTokens,
                    .cache = .{ .read = u.cacheReadInputTokens, .write = u.cacheCreationInputTokens },
                },
                .cost_usd = u.costUSD,
            };
            filled += 1;
        }
        return .{ .turn = if (self.usage) |u| u.tokens() else null, .models = rows };
    }
};

const Stream = struct {
    claude: *Claude,
    structured: bool,
    bound: bool = false,
    next_step: u32 = 0,
    step: ?Step = null,
    result: ?agent.Result = null,
    saw_refusal: bool = false,

    fn terminationError(self: *const Stream, term: std.process.Child.Term) ?error{ ClaudeFailed, ProviderTerminated } {
        if (term != .exited) return error.ProviderTerminated;
        if (self.saw_refusal) return error.ClaudeFailed;
        if (term.exited != 0) return if (!self.bound) error.ClaudeFailed else error.ProviderTerminated;
        return null;
    }

    pub fn onLine(self: *Stream, gpa: Allocator, scratch: Allocator, line: []const u8, sink: anytype) !void {
        if (self.saw_refusal) return;
        const Header = struct {
            type: []const u8,
            subtype: []const u8 = "",
            session_id: ?[]const u8 = null,
            parent_tool_use_id: ?[]const u8 = null,
            event: ?Partial = null,
        };
        const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .parse_numbers = false };
        const msg = try std.json.parseFromSliceLeaky(Header, scratch, line, opts);
        const raw: agent.Event = .{ .raw_native = .{ .json = line } };
        const is_message = eql(u8, msg.type, "assistant") or eql(u8, msg.type, "user");
        if (msg.parent_tool_use_id) |parent| {
            if (!is_message) return sink.onEvent(raw);
            const frame = try std.json.parseFromSliceLeaky(Message, scratch, line, opts);
            return frame.emit(scratch, null, parent, raw, sink);
        }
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
            return sink.onEvent(agent.Event{ .session_bound = .{ .native_id = &self.claude.session.existing } });
        }
        if (self.bound) {
            if (msg.session_id) |id| if (!eql(u8, id, &self.claude.session.existing)) return error.UnexpectedThread;
        }
        if (eql(u8, msg.type, "result")) {
            const end = try std.json.parseFromSliceLeaky(Completion, scratch, line, opts);
            if (end.is_error or !eql(u8, msg.subtype, "success")) {
                if (end.startup_failure_reason) |reason| {
                    try sink.onEvent(agent.Event{ .diagnostic = .{ .message = reason, .failure = true } });
                }
                for (end.errors) |message| try sink.onEvent(agent.Event{ .diagnostic = .{ .message = message, .failure = true } });
                if (end.result) |message| try sink.onEvent(agent.Event{ .diagnostic = .{ .message = message, .failure = true } });
                self.saw_refusal = true;
                return;
            }
            if (!self.bound or self.result != null) return error.UnexpectedTurn;
            if (msg.session_id == null) return error.MissingThread;
            const output = if (self.structured)
                try std.json.Stringify.valueAlloc(gpa, end.structured_output orelse return error.MissingStructuredOutput, .{})
            else
                try gpa.dupe(u8, end.result orelse return error.MissingAnswer);
            errdefer gpa.free(output);
            // Build the rows first. Assigning in place would publish the answer
            // before a failed allocation frees it.
            const usage = try end.report(gpa);
            self.result = .{ .output = output, .usage = usage };
            return;
        }
        if (!is_message and msg.event == null) return sink.onEvent(raw);
        if (!self.bound or self.result != null) return error.UnexpectedTurn;
        if (msg.event) |part| {
            if (eql(u8, part.type, "message_start")) {
                const message = part.message orelse return error.UnexpectedTurn;
                if (self.step != null) return error.UnexpectedTurn;
                self.next_step += 1;
                try sink.onEvent(agent.Event{ .step_started = .{
                    .step = self.next_step,
                    .message_id = message.id,
                    .model = message.model,
                } });
                self.step = .{ .arena = .init(gpa), .num = self.next_step, .usage = message.usage };
                return;
            }
            if (self.step) |*step| try step.accept(part, sink);
        } else {
            const frame = try std.json.parseFromSliceLeaky(Message, scratch, line, opts);
            try frame.emit(scratch, if (self.step) |*s| s else null, null, raw, sink);
        }
        // The last tool result can precede or follow message_stop.
        if (self.step) |*step| {
            if (!step.streamed or step.pending.count() != 0) return;
            try sink.onEvent(agent.Event{ .step_ended = .{
                .step = step.num,
                .finish_reason = step.reason,
                .tokens = step.usage.tokens(),
            } });
            step.arena.deinit();
            self.step = null;
        }
    }
};

test "Claude distinguishes pre-protocol refusal from a bound crash and signal death" {
    var claude: Claude = .{};
    var stream: Stream = .{ .claude = &claude, .structured = false };
    const Failure = @TypeOf(stream.terminationError(.{ .exited = 0 }));

    try std.testing.expectEqual(@as(Failure, error.ClaudeFailed), stream.terminationError(.{ .exited = 1 }));
    stream.bound = true;
    try std.testing.expectEqual(@as(Failure, error.ProviderTerminated), stream.terminationError(.{ .exited = 1 }));
    try std.testing.expectEqual(@as(Failure, null), stream.terminationError(.{ .exited = 0 }));
    stream.saw_refusal = true;
    try std.testing.expectEqual(@as(Failure, error.ClaudeFailed), stream.terminationError(.{ .exited = 0 }));
    try std.testing.expectEqual(@as(Failure, error.ClaudeFailed), stream.terminationError(.{ .exited = 1 }));

    for ([_]bool{ false, true }) |bound| {
        stream.bound = bound;
        for ([_]bool{ false, true }) |refusal| {
            stream.saw_refusal = refusal;
            try std.testing.expectEqual(@as(Failure, error.ProviderTerminated), stream.terminationError(.{ .signal = .TERM }));
        }
    }
}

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
        \\{"type":"result","subtype":"success","session_id":"22222222-2222-4222-8222-222222222222","result":"done","structured_output":{"rate":0.0500},"usage":{"input_tokens":2,"cache_creation_input_tokens":30633,"output_tokens":271,"output_tokens_details":{"thinking_tokens":166}},"modelUsage":{"first":{"inputTokens":2,"outputTokens":271,"thinkingTokens":166,"costUSD":0.25},"second":{"inputTokens":5,"outputTokens":4}}}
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
    try std.testing.expectEqual(2, result.usage.models.len);
    try std.testing.expectEqualStrings("first", result.usage.models[0].model);
    try std.testing.expectEqual(105, result.usage.models[0].tokens.output);
    try std.testing.expectEqual(0.25, result.usage.models[0].cost_usd.?);
    try std.testing.expectEqualStrings("second", result.usage.models[1].model);
    try std.testing.expect(result.usage.models[1].cost_usd == null);
}

test "a multi-block assistant frame emits each content index" {
    const gpa = std.testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var claude: Claude = .{};
    var stream: Stream = .{ .claude = &claude, .structured = false, .bound = true };
    defer if (stream.step) |step| step.arena.deinit();
    var sink = struct {
        count: usize = 0,

        pub fn onEvent(self: *@This(), event: agent.Event) !void {
            const index = switch (event) {
                .text => |part| part.index,
                .reasoning => |part| part.index,
                .tool_started => |part| part.index,
                .step_started => |part| {
                    try std.testing.expectEqual(1, part.step);
                    try std.testing.expectEqualStrings("msg", part.message_id.?);
                    return;
                },
                .part_started => |part| {
                    try std.testing.expectEqual(1, part.step);
                    try std.testing.expectEqual(7, part.index);
                    return;
                },
                .part_delta => |part| {
                    try std.testing.expectEqual(1, part.step);
                    try std.testing.expectEqualStrings("Working", part.delta);
                    return;
                },
                else => return error.UnexpectedEvent,
            };
            try std.testing.expectEqual(@as(?usize, self.count), index);
            self.count += 1;
        }
    }{};
    const lines = [_][]const u8{
        \\{"type":"stream_event","event":{"type":"message_start","message":{"id":"msg","model":"test"}}}
        ,
        \\{"type":"stream_event","event":{"type":"content_block_start","index":7,"content_block":{"type":"text"}}}
        ,
        \\{"type":"stream_event","event":{"type":"content_block_delta","index":7,"delta":{"text":"Working"}}}
        ,
        \\{"type":"assistant","message":{"id":"msg","content":[{"type":"text","text":"Working"},{"type":"thinking","thinking":"Plan"},{"type":"tool_use","id":"read","name":"Read","input":{}}]}}
        ,
    };
    for (lines) |line| try stream.onLine(gpa, scratch.allocator(), line, &sink);
    try std.testing.expectEqual(3, sink.count);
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

test "a delegated result ends its streamed step even after the line buffer is reused" {
    const gpa = std.testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var claude: Claude = .{};
    var stream: Stream = .{ .claude = &claude, .structured = false, .bound = true };
    defer if (stream.step) |step| step.arena.deinit();
    var sink = struct {
        saw_child: bool = false,
        ended: bool = false,

        pub fn onEvent(self: *@This(), event: agent.Event) !void {
            switch (event) {
                .step_started, .tool_started => {},
                .step_streamed => |step| try std.testing.expectEqual(1, step.step),
                .tool_finished => |result| {
                    if (std.mem.eql(u8, result.id, "child")) {
                        try std.testing.expectEqualStrings("parent", result.parent.?);
                        self.saw_child = true;
                    } else {
                        try std.testing.expectEqualStrings("parent", result.id);
                        try std.testing.expectEqual(@as(?[]const u8, null), result.parent);
                    }
                },
                .step_ended => |step| {
                    try std.testing.expectEqual(1, step.step);
                    try std.testing.expectEqualStrings("tool_use", step.finish_reason.?);
                    try std.testing.expectEqual(9, step.tokens.?.input);
                    try std.testing.expectEqual(7, step.tokens.?.output);
                    self.ended = true;
                },
                else => return error.UnexpectedEvent,
            }
        }
    }{};
    const lines = [_][]const u8{
        \\{"type":"stream_event","event":{"type":"message_start","message":{"id":"msg","model":"test","usage":{"input_tokens":9}}}}
        ,
        \\{"type":"assistant","message":{"id":"msg","content":[{"type":"tool_use","id":"parent","name":"Agent","input":{}}]}}
        ,
        \\{"type":"stream_event","event":{"type":"message_delta","usage":{"output_tokens":7},"delta":{"stop_reason":"tool_use"}}}
        ,
        \\{"type":"stream_event","event":{"type":"message_stop"}}
        ,
        \\{"type":"user","parent_tool_use_id":"parent","message":{"content":[{"type":"tool_result","tool_use_id":"child","content":"ok"}]},"tool_use_result":{"type":"create","filePath":"summary.md"}}
        ,
        \\{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"parent","content":"verified"}]}}
        ,
    };
    for (lines) |line| {
        try std.testing.expect(!sink.ended);
        const bytes = try scratch.allocator().dupe(u8, line);
        try stream.onLine(gpa, scratch.allocator(), bytes, &sink);
        _ = scratch.reset(.free_all);
    }
    try std.testing.expect(sink.saw_child);
    try std.testing.expect(sink.ended);
}

test "a failed allocation at any point frees the step and the answer once" {
    const run = struct {
        fn run(gpa: Allocator) !void {
            var scratch = std.heap.ArenaAllocator.init(gpa);
            defer scratch.deinit();
            var claude: Claude = .{};
            var stream: Stream = .{ .claude = &claude, .structured = false };
            // The same cleanup as runTurn, whose caller frees a returned result.
            defer if (stream.step) |s| s.arena.deinit();
            defer if (stream.result) |r| r.deinit(gpa);
            const sink = struct {
                pub fn onEvent(_: @This(), _: agent.Event) !void {}
            }{};
            const lines = [_][]const u8{
                \\{"type":"system","subtype":"init","session_id":"22222222-2222-4222-8222-222222222222"}
                ,
                \\{"type":"stream_event","event":{"type":"message_start","message":{"id":"msg","model":"test","usage":{"input_tokens":9}}}}
                ,
                \\{"type":"assistant","message":{"id":"msg","content":[{"type":"tool_use","id":"write","name":"Write","input":{"file_path":"a","content":"x\ny"}}]}}
                ,
                \\{"type":"stream_event","event":{"type":"message_delta","usage":{"output_tokens":7},"delta":{"stop_reason":"tool_use"}}}
                ,
                \\{"type":"stream_event","event":{"type":"message_stop"}}
                ,
                \\{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"write","content":[{"type":"text","text":"ok"}]}]},"tool_use_result":{"type":"create","filePath":"a"}}
                ,
                \\{"type":"result","subtype":"success","session_id":"22222222-2222-4222-8222-222222222222","result":"done","usage":{"input_tokens":2},"modelUsage":{"first":{"inputTokens":2,"outputTokens":271},"second":{"inputTokens":5,"outputTokens":4}}}
                ,
            };
            for (lines) |line| {
                const bytes = try scratch.allocator().dupe(u8, line);
                try stream.onLine(gpa, scratch.allocator(), bytes, sink);
                _ = scratch.reset(.free_all);
            }
        }
    }.run;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, run, .{});
}
