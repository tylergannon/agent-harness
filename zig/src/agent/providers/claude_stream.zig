//! Pure NDJSON-to-event projection and step/usage tracking for Claude stream-json turns.
const std = @import("std");
const agent = @import("../root.zig");
const process = @import("../process.zig");
const claude_mod = @import("claude.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

const Claude = claude_mod.Claude;
const Outbound = claude_mod.Outbound;
const Input = claude_mod.Input;
const contains = claude_mod.contains;

pub const Counters = struct {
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
pub const Step = struct {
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

    fn emit(self: Message, scratch: Allocator, step: ?*Step, parent: ?[]const u8, from_user: bool, raw: agent.Event, sink: anytype) !void {
        for (self.message.content, 0..) |block, i| {
            const index = if (self.message.content.len > 1) i else if (step) |s| s.index else null;
            const event: agent.Event = if (eql(u8, block.type, "text") and !from_user)
                .{ .text = .{ .text = block.text, .index = index, .parent = parent } }
            else if (eql(u8, block.type, "thinking") and !from_user)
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
    terminal_reason: ?[]const u8 = null,
    user_message_uuids: ?[]const []const u8 = null,
    usage: ?Counters = null,

    fn report(self: Completion) agent.Usage {
        return .{ .turn = if (self.usage) |u| u.tokens() else null };
    }
};

pub fn newUuid(io: ?Io) [36]u8 {
    var bytes: [16]u8 = undefined;
    if (io) |handle| {
        handle.random(&bytes);
    } else {
        @memset(&bytes, 0);
    }
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    var buf: [36]u8 = undefined;
    _ = std.fmt.bufPrint(&buf, "{x}-{x}-{x}-{x}-{x}", .{
        bytes[0..4], bytes[4..6], bytes[6..8], bytes[8..10], bytes[10..16],
    }) catch unreachable;
    return buf;
}

fn parseLeadingUint(text: []const u8) ?u32 {
    var end: usize = 0;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    if (end == 0) return null;
    return std.fmt.parseInt(u32, text[0..end], 10) catch null;
}

pub fn isLegacyClaudeVersion(version: ?[]const u8) bool {
    const raw = version orelse return false;
    var parts = std.mem.splitScalar(u8, raw, '.');
    const major = parseLeadingUint(parts.next() orelse return false) orelse return false;
    const minor = parseLeadingUint(parts.next() orelse return false) orelse return false;
    const patch = parseLeadingUint(parts.next() orelse return false) orelse return false;
    if (major != 2) return major < 2;
    if (minor != 1) return minor < 1;
    return patch < 286;
}

pub const Stream = struct {
    io: ?Io = null,
    claude: *Claude,
    structured: bool,
    bound: bool = false,
    next_step: u32 = 0,
    step: ?Step = null,
    /// The matched final answer.
    result: ?agent.Result = null,
    saw_refusal: bool = false,
    /// Null when Claude is not there to be answered.
    input: ?*Input = null,
    prompt: []const u8 = "",
    /// Goes with every message of the turn: the resumed ID, or empty when
    /// Claude is to choose one.
    conversation: []const u8 = "",
    /// UUID of the latest user message (initial prompt or steer) sent to Claude.
    last_uuid: ?[36]u8 = null,
    /// Claude is ready and the prompt is on its way.
    submitted: bool = false,
    /// Claude is working on the prompt and takes further messages.
    live: bool = false,
    /// Saw `status: requesting` for the latest submitted message (fallback for Claude < 2.1.286).
    saw_requesting: bool = false,
    /// True when `system/init` reported Claude Code older than 2.1.286.
    legacy_claude: bool = false,
    interrupt: enum { none, requested, settled, steer_interrupt, steer_interrupted } = .none,
    /// Accumulated turn tokens from skipped cut-off results before a steer's answer.
    prior_usage: ?agent.Tokens = null,

    pub fn hasEnded(self: *const Stream) bool {
        return self.result != null or self.saw_refusal;
    }

    pub fn hasOpenTool(self: *const Stream) bool {
        return if (self.step) |*s| s.pending.count() > 0 else false;
    }

    pub fn clearStep(self: *Stream) void {
        if (self.step) |s| s.arena.deinit();
        self.step = null;
    }

    fn addPriorUsage(self: *Stream, usage: ?Counters) void {
        const counters = usage orelse return;
        const tokens = counters.tokens();
        self.prior_usage = if (self.prior_usage) |before| before.add(tokens) else tokens;
    }

    pub fn userFrame(self: *const Stream, uuid: []const u8, content: []const Outbound.Content) Outbound {
        return .{ .user = .{
            .uuid = uuid,
            .session_id = self.conversation,
            .message = .{ .content = content },
        } };
    }

    pub fn steerFrame(self: *const Stream, uuid: []const u8, content: []const Outbound.Content, with_priority: bool) Outbound {
        return .{ .user = .{
            .uuid = uuid,
            .session_id = self.conversation,
            .priority = if (with_priority) "now" else null,
            .origin = if (with_priority) .{ .kind = "human" } else null,
            .message = .{ .content = content },
        } };
    }

    fn send(self: *Stream, frame: Outbound) !void {
        // If Claude has left, its exit explains why.
        if (self.input) |input| _ = try input.send(frame);
    }

    /// Lets Claude exit once it has read what is already queued.
    pub fn finish(self: *Stream) void {
        self.live = false;
        if (self.input) |input| input.close();
    }

    pub fn terminationError(self: *const Stream, term: std.process.Child.Term) ?error{ ClaudeFailed, ProviderTerminated } {
        if (term != .exited) return error.ProviderTerminated;
        if (self.saw_refusal) return error.ClaudeFailed;
        if (term.exited != 0) return if (!self.bound) error.ClaudeFailed else error.ProviderTerminated;
        return null;
    }

    pub fn onLine(self: *Stream, gpa: Allocator, scratch: Allocator, line: []const u8, sink: anytype) !void {
        if (self.hasEnded() or self.interrupt == .settled) return;
        const Header = struct {
            type: []const u8,
            subtype: []const u8 = "",
            session_id: ?[]const u8 = null,
            parent_tool_use_id: ?[]const u8 = null,
            event: ?Partial = null,
        };
        const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .parse_numbers = false };
        const msg = std.json.parseFromSliceLeaky(Header, scratch, line, opts) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                const clean = try process.sanitizeUtf8(scratch, line);
                return sink.onEvent(agent.Event{ .diagnostic = .{ .message = clean } });
            },
        };
        const raw: agent.Event = .{ .raw_native = .{ .json = line } };
        if (eql(u8, msg.type, "control_response")) return self.onResponse(scratch, line, sink);
        if (eql(u8, msg.type, "control_request")) {
            // Claude would wait for an answer. Turns run without approvals.
            const request = try std.json.parseFromSliceLeaky(struct { request_id: []const u8 }, scratch, line, opts);
            try self.send(.{ .control_response = .{ .response = .{ .@"error" = .{
                .request_id = request.request_id,
                .@"error" = "unsupported control request",
            } } } });
            return sink.onEvent(raw);
        }
        const from_user = eql(u8, msg.type, "user");
        const is_message = eql(u8, msg.type, "assistant") or from_user;
        if (msg.parent_tool_use_id) |parent| {
            if (!is_message) return sink.onEvent(raw);
            const frame = try std.json.parseFromSliceLeaky(Message, scratch, line, opts);
            return frame.emit(scratch, null, parent, from_user, raw, sink);
        }
        if (eql(u8, msg.type, "system") and eql(u8, msg.subtype, "init")) {
            const id = try agent.nativeId(msg.session_id orelse return error.MissingThread);
            if (self.bound) {
                if (!eql(u8, &id, &self.claude.session.existing)) return error.UnexpectedThread;
                return sink.onEvent(raw);
            }
            try self.checkTools(scratch, line, opts, sink);
            const init = try std.json.parseFromSliceLeaky(struct { claude_code_version: ?[]const u8 = null }, scratch, line, opts);
            self.legacy_claude = isLegacyClaudeVersion(init.claude_code_version);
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
        if (self.bound and eql(u8, msg.type, "system") and eql(u8, msg.subtype, "status")) {
            const status = try std.json.parseFromSliceLeaky(struct { status: ?[]const u8 = null }, scratch, line, opts);
            if (!self.hasEnded() and eql(u8, status.status orelse "", "requesting")) {
                self.live = true;
                self.saw_requesting = true;
            }
        }
        if (eql(u8, msg.type, "result") and self.interrupt == .requested) {
            // Whatever it says, the turn is over and Claude has recorded it.
            self.interrupt = .settled;
            return self.finish();
        }
        if (eql(u8, msg.type, "result") and self.interrupt == .steer_interrupt) {
            const end = std.json.parseFromSliceLeaky(Completion, scratch, line, opts) catch null;
            if (end) |e| self.addPriorUsage(e.usage);
            self.clearStep();
            self.interrupt = .steer_interrupted;
            return sink.onEvent(raw);
        }
        if (eql(u8, msg.type, "result")) {
            const end = try std.json.parseFromSliceLeaky(Completion, scratch, line, opts);
            if (end.terminal_reason) |reason| if (std.mem.startsWith(u8, reason, "aborted_")) {
                self.addPriorUsage(end.usage);
                self.clearStep();
                return sink.onEvent(raw);
            };
            if (end.is_error or !eql(u8, msg.subtype, "success")) {
                if (end.startup_failure_reason) |reason| {
                    try sink.onEvent(agent.Event{ .diagnostic = .{ .message = reason, .failure = true } });
                }
                for (end.errors) |message| try sink.onEvent(agent.Event{ .diagnostic = .{ .message = message, .failure = true } });
                if (end.result) |message| try sink.onEvent(agent.Event{ .diagnostic = .{ .message = message, .failure = true } });
                self.saw_refusal = true;
                return self.finish();
            }
            if (end.user_message_uuids) |uuids| {
                if (uuids.len == 0) {
                    // Background task follow-up; ignore.
                    self.clearStep();
                    return sink.onEvent(raw);
                }
                if (self.last_uuid) |*wanted| {
                    if (!contains(uuids, wanted)) {
                        self.addPriorUsage(end.usage);
                        self.clearStep();
                        return sink.onEvent(raw);
                    }
                }
            } else if (self.submitted and !self.saw_requesting) {
                self.clearStep();
                return sink.onEvent(raw);
            }
            if (!self.bound) return error.UnexpectedTurn;
            if (msg.session_id == null) return error.MissingThread;
            const output = if (self.structured)
                try std.json.Stringify.valueAlloc(gpa, end.structured_output orelse return error.MissingStructuredOutput, .{})
            else
                try gpa.dupe(u8, end.result orelse return error.MissingAnswer);
            errdefer gpa.free(output);
            var usage = end.report();
            if (usage.turn) |now| {
                if (self.prior_usage) |before| usage.turn = now.add(before);
            }
            self.result = .{ .output = output, .usage = usage };
            self.clearStep();
            return self.finish();
        }
        if (!is_message and msg.event == null) return sink.onEvent(raw);
        if (!self.bound) return error.UnexpectedTurn;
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
            try frame.emit(scratch, if (self.step) |*s| s else null, null, from_user, raw, sink);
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

    fn onResponse(self: *Stream, scratch: Allocator, line: []const u8, sink: anytype) !void {
        const Frame = struct {
            response: struct { subtype: []const u8, request_id: []const u8, @"error": ?[]const u8 = null },
        };
        const response = (try std.json.parseFromSliceLeaky(Frame, scratch, line, .{ .ignore_unknown_fields = true })).response;
        if (self.submitted or !eql(u8, response.request_id, Outbound.initialize_id)) return;
        if (!eql(u8, response.subtype, "success")) {
            const message = try std.fmt.allocPrint(scratch, "Claude refused to start: {s}", .{response.@"error" orelse "no reason given"});
            try sink.onEvent(agent.Event{ .diagnostic = .{ .message = message, .failure = true } });
            return error.ClaudeFailed;
        }
        const uuid = newUuid(self.io);
        self.last_uuid = uuid;
        self.saw_requesting = false;
        try self.send(self.userFrame(&uuid, &.{.{ .text = .{ .text = self.prompt } }}));
        self.submitted = true;
    }

    fn checkTools(self: *Stream, scratch: Allocator, line: []const u8, opts: std.json.ParseOptions, sink: anytype) !void {
        const init = try std.json.parseFromSliceLeaky(struct { tools: ?[]const []const u8 = null }, scratch, line, opts);
        const name = self.claude.misnamedTool(init.tools orelse return) orelse return;
        const message = try std.fmt.allocPrint(scratch, "Configured tool '{s}' {s} The tools are: {s}.", .{
            name,
            if (self.claude.tools.? == .allow) "was not advertised by Claude init.tools." else "is not denied, since Claude init.tools still advertises it. Check its spelling.",
            try std.mem.join(scratch, ", ", init.tools.?),
        });
        try sink.onEvent(agent.Event{ .diagnostic = .{ .message = message, .failure = true } });
        return error.UnsupportedToolFilter;
    }
};
