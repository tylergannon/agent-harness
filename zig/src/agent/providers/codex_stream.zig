//! Pure notification-to-event projection and usage accounting for Codex App Server turns.
const std = @import("std");
const agent = @import("../root.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const eql = std.mem.eql;

pub const parse_options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };

pub const Message = struct {
    json: []const u8,
    id: ?Value,
    method: ?[]const u8,

    pub fn parse(scratch: Allocator, json: []const u8) !Message {
        const Envelope = struct { id: ?Value = null, method: ?[]const u8 = null };
        const envelope = std.json.parseFromSliceLeaky(Envelope, scratch, json, parse_options) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return error.InvalidResponse,
        };
        return .{ .json = json, .id = envelope.id, .method = envelope.method };
    }
};

pub const NativeTurn = struct {
    id: []const u8,
    status: []const u8,
    items: []const HistoryItem = &.{},
    @"error": ?struct { message: []const u8 } = null,

    pub const HistoryItem = struct {
        type: []const u8,
        id: []const u8 = "",
        text: ?[]const u8 = null,
        phase: ?[]const u8 = null,
        content: ?Value = null,
    };

    pub fn asks(self: NativeTurn, prompt: []const u8) bool {
        for (self.items) |item| {
            if (!eql(u8, item.type, "userMessage")) continue;
            const content = item.content orelse continue;
            if (content != .array) continue;
            for (content.array.items) |part| {
                if (part != .object) continue;
                const text = part.object.get("text") orelse continue;
                if (text == .string and eql(u8, text.string, prompt)) return true;
            }
        }
        return false;
    }

    pub fn ending(self: NativeTurn, arena: Allocator) !?Ending {
        return .parse(arena, self.status, if (self.@"error") |e| e.message else null);
    }
};

/// How Codex says a turn ended.
pub const Ending = union(enum) {
    completed,
    interrupted,
    failed: []const u8,

    pub fn parse(arena: Allocator, status: []const u8, message: ?[]const u8) !?Ending {
        if (eql(u8, status, "inProgress")) return null;
        if (eql(u8, status, "completed")) return .completed;
        if (eql(u8, status, "interrupted")) return .interrupted;
        return try fail(arena, message orelse "The turn failed without a message.");
    }

    /// Codex passes on an API error as JSON inside its message.
    pub fn fail(arena: Allocator, message: []const u8) !Ending {
        const ApiError = struct { @"error": struct { message: []const u8 } };
        const api = std.json.parseFromSliceLeaky(ApiError, arena, message, parse_options) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return .{ .failed = try arena.dupe(u8, message) },
        };
        return .{ .failed = try arena.dupe(u8, api.@"error".message) };
    }
};

/// What a notification says about this turn.
pub const Note = union(enum) {
    started,
    text_delta: Delta,
    reasoning_delta: Delta,
    /// A new paragraph of the reasoning summary.
    reasoning_part: struct { itemId: []const u8, summaryIndex: i64 },
    item_started: Item,
    item_completed: Item,
    response: ?Counters,
    /// The thread's total so far.
    token_usage: Counters,
    /// The thread's total as of an earlier turn.
    earlier_usage: Counters,
    failure: struct { @"error": struct { message: []const u8 }, willRetry: bool = false },
    completed: struct { status: []const u8, @"error": ?struct { message: []const u8 } = null },
    /// The connection already declined this request.
    refused: []const u8,
    other,

    /// `last` is one model call rather than the turn, so only the total counts.
    const ThreadUsage = struct { tokenUsage: struct { total: Counters } };
    const Delta = struct { itemId: []const u8, delta: []const u8 };

    pub const Item = struct {
        type: []const u8,
        id: []const u8,
        text: ?[]const u8 = null,
        phase: ?[]const u8 = null,
        summary: ?Value = null,
        content: ?Value = null,
        command: ?[]const u8 = null,
        aggregatedOutput: ?[]const u8 = null,
        exitCode: ?i32 = null,
        server: ?[]const u8 = null,
        namespace: ?[]const u8 = null,
        tool: ?[]const u8 = null,
        arguments: ?Value = null,
        result: ?Value = null,
        contentItems: ?Value = null,
        @"error": ?Value = null,
        success: ?bool = null,
        status: ?[]const u8 = null,
        query: ?[]const u8 = null,
        changes: []const struct { path: []const u8, kind: Value } = &.{},

        const Kind = enum { text, reasoning, tool, file_change, other };
        const kinds: std.StaticStringMap(Kind) = .initComptime(.{
            .{ "agentMessage", .text },
            .{ "reasoning", .reasoning },
            .{ "fileChange", .file_change },
            .{ "commandExecution", .tool },
            .{ "mcpToolCall", .tool },
            .{ "dynamicToolCall", .tool },
            .{ "collabAgentToolCall", .tool },
            .{ "subAgentActivity", .tool },
            .{ "webSearch", .tool },
            .{ "imageView", .tool },
            .{ "sleep", .tool },
            .{ "imageGeneration", .tool },
        });

        fn kind(self: Item) Kind {
            return kinds.get(self.type) orelse .other;
        }

        fn isFinal(self: Item) bool {
            return eql(u8, self.phase orelse "", "final_answer");
        }

        /// The summary, or the raw reasoning of a model without summaries.
        fn reasoningText(self: Item, scratch: Allocator) ![]const u8 {
            const summary = try paragraphs(scratch, self.summary);
            return if (summary.len > 0) summary else paragraphs(scratch, self.content);
        }

        fn paragraphs(scratch: Allocator, value: ?Value) ![]const u8 {
            const parts = value orelse return "";
            if (parts != .array) return "";
            var text: std.ArrayList(u8) = .empty;
            for (parts.array.items) |part| {
                if (part != .string or part.string.len == 0) continue;
                if (text.items.len > 0) try text.appendSlice(scratch, "\n\n");
                try text.appendSlice(scratch, part.string);
            }
            return text.items;
        }

        fn toolCall(self: Item, scratch: Allocator) !agent.ToolCall {
            const command = eql(u8, self.type, "commandExecution");
            return .{
                .id = self.id,
                .name = if (command) "command" else if (self.kind() == .file_change) "file_change" else self.tool orelse self.type,
                .description = self.command orelse self.server orelse self.namespace orelse self.query,
                .path = if (self.changes.len == 1) self.changes[0].path else null,
                .input_json = if (self.arguments) |args| try std.json.Stringify.valueAlloc(scratch, args, .{}) else null,
            };
        }

        fn toolResult(self: Item, scratch: Allocator) !agent.ToolResult {
            const status = self.status orelse "completed";
            const ok = if (self.@"error" != null)
                false
            else if (self.exitCode) |code|
                code == 0
            else
                self.success orelse (!eql(u8, status, "failed") and !eql(u8, status, "declined"));
            return .{
                .id = self.id,
                .ok = ok,
                .exit_code = self.exitCode,
                .output = if (self.aggregatedOutput) |output|
                    output
                else if (self.@"error") |failure|
                    try message(scratch, failure)
                else if (self.result orelse self.contentItems) |value|
                    try std.json.Stringify.valueAlloc(scratch, value, .{})
                else
                    "",
            };
        }

        fn message(scratch: Allocator, failure: Value) ![]const u8 {
            if (failure == .object) if (failure.object.get("message")) |text| if (text == .string) return text.string;
            return std.json.Stringify.valueAlloc(scratch, failure, .{});
        }

        fn fileChanges(self: Item, scratch: Allocator) ![]const agent.FileChange {
            const changes = try scratch.alloc(agent.FileChange, self.changes.len);
            for (changes, self.changes) |*change, native| {
                const kind_name = if (native.kind == .object) native.kind.object.get("type") orelse native.kind else native.kind;
                change.* = .{ .path = native.path, .kind = if (kind_name == .string) kind_name.string else "" };
            }
            return changes;
        }
    };

    /// Null for another thread or turn. The note borrows `scratch` and the message.
    pub fn parse(scratch: Allocator, message: Message, thread_id: []const u8, turn_id: []const u8) Allocator.Error!?Note {
        const Address = struct {
            threadId: ?[]const u8 = null,
            turnId: ?[]const u8 = null,
            turn: ?struct { id: []const u8 = "" } = null,
        };
        const address = try params(Address, scratch, message.json) orelse return null;
        if (!eql(u8, address.threadId orelse return null, thread_id)) return null;
        // turn/started and turn/completed name the turn in a nested object.
        const id = address.turnId orelse if (address.turn) |turn| turn.id else return null;
        const method = message.method.?;
        if (!eql(u8, id, turn_id)) {
            if (!eql(u8, method, "thread/tokenUsage/updated")) return null;
            const value = try params(ThreadUsage, scratch, message.json) orelse return null;
            return .{ .earlier_usage = value.tokenUsage.total };
        }
        if (message.id != null) return .{ .refused = method };
        // An item or counter in an unexpected shape still reaches raw_native. It
        // is no reason to give up on the turn.
        return switch (methods.get(method) orelse return .other) {
            .started => .started,
            inline .text_delta, .reasoning_delta, .reasoning_part, .failure => |tag| if (try params(@FieldType(Note, @tagName(tag)), scratch, message.json)) |value|
                @unionInit(Note, @tagName(tag), value)
            else
                .other,
            inline .item_started, .item_completed => |tag| if (try params(struct { item: Item }, scratch, message.json)) |value|
                @unionInit(Note, @tagName(tag), value.item)
            else
                .other,
            .response => .{ .response = if (try params(struct { usage: ?Counters = null }, scratch, message.json)) |value| value.usage else null },
            .token_usage => if (try params(ThreadUsage, scratch, message.json)) |value|
                .{ .token_usage = value.tokenUsage.total }
            else
                .other,
            .completed => .{ .completed = if (try params(struct { turn: @FieldType(Note, "completed") }, scratch, message.json)) |value|
                value.turn
            else
                .{ .status = "" } },
            .earlier_usage, .refused, .other => unreachable,
        };
    }

    const methods: std.StaticStringMap(std.meta.Tag(Note)) = .initComptime(.{
        .{ "turn/started", .started },
        .{ "item/agentMessage/delta", .text_delta },
        .{ "item/reasoning/summaryTextDelta", .reasoning_delta },
        .{ "item/reasoning/summaryPartAdded", .reasoning_part },
        .{ "item/started", .item_started },
        .{ "item/completed", .item_completed },
        .{ "rawResponse/completed", .response },
        .{ "thread/tokenUsage/updated", .token_usage },
        .{ "error", .failure },
        .{ "turn/completed", .completed },
    });

    fn params(comptime T: type, scratch: Allocator, json: []const u8) Allocator.Error!?T {
        const message = std.json.parseFromSliceLeaky(struct { params: T }, scratch, json, parse_options) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return null,
        };
        return message.params;
    }
};

/// Codex's own counters. Cache reads and writes are part of the input, and
/// reasoning is part of the output.
pub const Counters = struct {
    inputTokens: u64 = 0,
    cachedInputTokens: u64 = 0,
    cacheWriteInputTokens: u64 = 0,
    outputTokens: u64 = 0,
    reasoningOutputTokens: u64 = 0,

    pub fn plus(a: Counters, b: Counters) Counters {
        return .{
            .inputTokens = a.inputTokens +| b.inputTokens,
            .cachedInputTokens = a.cachedInputTokens +| b.cachedInputTokens,
            .cacheWriteInputTokens = a.cacheWriteInputTokens +| b.cacheWriteInputTokens,
            .outputTokens = a.outputTokens +| b.outputTokens,
            .reasoningOutputTokens = a.reasoningOutputTokens +| b.reasoningOutputTokens,
        };
    }

    /// Null if a counter went backwards, which leaves nothing to compare.
    pub fn since(self: Counters, earlier: Counters) ?Counters {
        var used: Counters = undefined;
        inline for (@typeInfo(Counters).@"struct".field_names) |name| {
            @field(used, name) = std.math.sub(u64, @field(self, name), @field(earlier, name)) catch return null;
        }
        return used;
    }

    pub fn tokens(self: Counters) agent.Tokens {
        return .{
            .input = self.inputTokens -| self.cachedInputTokens -| self.cacheWriteInputTokens,
            .output = self.outputTokens -| self.reasoningOutputTokens,
            .reasoning = self.reasoningOutputTokens,
            .cache = .{ .read = self.cachedInputTokens, .write = self.cacheWriteInputTokens },
        };
    }

    pub fn fromTokens(t: agent.Tokens) Counters {
        return .{
            .inputTokens = t.input +| t.cache.read +| t.cache.write,
            .cachedInputTokens = t.cache.read,
            .cacheWriteInputTokens = t.cache.write,
            .outputTokens = t.output +| t.reasoning,
            .reasoningOutputTokens = t.reasoning,
        };
    }
};

/// A turn's usage, as far as Codex reported all of it. Totals with a model call
/// missing are left out rather than reported short.
pub const Usage = struct {
    fresh: bool,
    /// The thread's counters before this turn. A resumed thread's arrive with
    /// the subscription. A fork's never do.
    baseline: ?Counters,
    /// The last saved thread total from a prior turn, used when `baseline` is
    /// absent (for example, resuming a forked thread).
    saved: ?Counters = null,
    /// The thread's counters since, from thread/tokenUsage/updated. Codex
    /// repeats an unchanged total, even when a turn made no model call.
    total: ?Counters = null,
    /// The sum of rawResponse/completed, which only a new thread's first
    /// connection gets.
    responses: ?Counters = null,
    responses_complete: bool = true,
    reconnected: bool = false,

    pub fn init(fresh: bool, saved: ?agent.Tokens) Usage {
        return .{
            .fresh = fresh,
            .baseline = if (fresh) .{} else null,
            .saved = if (!fresh) (if (saved) |t| Counters.fromTokens(t) else null) else null,
        };
    }

    pub fn response(self: *Usage, usage: ?Counters) void {
        if (usage) |counters| {
            self.responses = counters.plus(self.responses orelse .{});
        } else self.responses_complete = false;
    }

    /// Anything reported while disconnected is gone. The next total covers it.
    pub fn interrupted(self: *Usage) void {
        self.responses_complete = false;
        self.reconnected = true;
        self.total = null;
    }

    pub fn turn(self: Usage) ?agent.Tokens {
        if (self.responses_complete) if (self.responses) |counters| return counters.tokens();
        const total = self.total orelse return null;
        const earlier = self.baseline orelse self.saved orelse return null;
        const used = total.since(earlier) orelse return null;
        return used.tokens();
    }

    pub fn sessionTotal(self: Usage) ?agent.Tokens {
        if (self.total) |total| return total.tokens();
        if (self.reconnected) return null;
        if (self.fresh) return self.turn();
        return if (self.baseline orelse self.saved) |total| total.tokens() else null;
    }
};

/// The answer so far. Codex's declared final answer wins, then the message that
/// appeared last, whatever order they completed in.
pub const Answer = struct {
    text: ?[]const u8 = null,
    index: usize = 0,
    final: bool = false,

    pub fn offer(self: *Answer, gpa: Allocator, text: []const u8, index: usize, final: bool) !void {
        if (self.text != null) {
            if (self.final and !final) return;
            if (self.final == final and index < self.index) return;
        }
        const copy = try gpa.dupe(u8, text);
        if (self.text) |old| gpa.free(old);
        self.* = .{ .text = copy, .index = index, .final = final };
    }

    pub fn isBlank(self: Answer) bool {
        return std.mem.trim(u8, self.text orelse "", &std.ascii.whitespace).len == 0;
    }
};

/// Projects a turn onto agent events. Like exec, a turn is one step.
pub const Stream = struct {
    gpa: Allocator,
    /// Holds item IDs.
    arena: Allocator,
    /// The model Codex reported, or the one requested.
    model: ?[]const u8,
    step: enum { pending, open, closed } = .pending,
    items: std.StringArrayHashMapUnmanaged(ItemState) = .empty,
    parts: usize = 0,
    answer: Answer = .{},
    usage: Usage,

    pub const step_number = 1;

    pub const Progress = union(enum) { other_turn, running, ended: Ending };

    pub const ItemState = struct {
        /// Order of first appearance among text and reasoning. Unused by tools.
        index: usize = 0,
        started: bool = false,
        done: bool = false,
        tool: bool = false,
    };

    pub fn deinit(self: *Stream) void {
        if (self.answer.text) |text| self.gpa.free(text);
    }

    /// Valid until the next item is added.
    fn part(self: *Stream, id: []const u8) !*ItemState {
        const count = self.items.count();
        const state = try self.tool(id);
        if (self.items.count() != count) {
            state.index = self.parts;
            self.parts += 1;
        }
        return state;
    }

    fn tool(self: *Stream, id: []const u8) !*ItemState {
        if (self.items.getPtr(id)) |state| return state;
        const entry = try self.items.getOrPutValue(self.arena, try self.arena.dupe(u8, id), .{});
        return entry.value_ptr;
    }

    /// Takes one message: first what it says about the outcome, then its events.
    pub fn advance(self: *Stream, scratch: Allocator, message: Message, thread_id: []const u8, turn_id: []const u8, sink: anytype) !Progress {
        const note = try Note.parse(scratch, message, thread_id, turn_id) orelse return .other_turn;
        try self.observe(note);
        if (note == .earlier_usage) return .other_turn;
        const ending: ?Ending = switch (note) {
            .completed => |turn| try .parse(self.arena, turn.status, if (turn.@"error") |e| e.message else null),
            .failure => |failure| if (failure.willRetry) null else try .fail(self.arena, failure.@"error".message),
            else => null,
        };
        try self.display(scratch, note, message.method.?, message.json, sink);
        return if (ending) |e| .{ .ended = e } else .running;
    }

    fn observe(self: *Stream, note: Note) !void {
        switch (note) {
            .text_delta, .reasoning_delta => |delta| _ = try self.part(delta.itemId),
            .item_started => |item| if (item.kind() == .text) {
                _ = try self.part(item.id);
            },
            .item_completed => |item| if (item.kind() == .text) {
                const state = try self.part(item.id);
                try self.answer.offer(self.gpa, item.text orelse "", state.index, item.isFinal());
            },
            .response => |usage| self.usage.response(usage),
            .token_usage => |total| self.usage.total = total,
            .earlier_usage => |total| if (self.usage.baseline == null) {
                self.usage.baseline = total;
            },
            else => {},
        }
    }

    /// Takes the answer from history. The tools and usage recorded there may
    /// have been reported already, so they are left out.
    pub fn seed(self: *Stream, native: NativeTurn) !void {
        for (native.items) |item| {
            if (!eql(u8, item.type, "agentMessage")) continue;
            const state = try self.part(item.id);
            try self.answer.offer(self.gpa, item.text orelse "", state.index, eql(u8, item.phase orelse "", "final_answer"));
        }
    }

    fn display(self: *Stream, scratch: Allocator, note: Note, method: []const u8, json: []const u8, sink: anytype) !void {
        switch (note) {
            .started => try self.openStep(sink),
            .text_delta => |delta| try self.showDelta(.text, delta.itemId, delta.delta, sink),
            .reasoning_delta => |delta| try self.showDelta(.reasoning, delta.itemId, delta.delta, sink),
            // Matches the break that the completed summary has between parts.
            .reasoning_part => |added| if (added.summaryIndex > 0) try self.showDelta(.reasoning, added.itemId, "\n\n", sink),
            .item_started => |item| switch (item.kind()) {
                .text => _ = try self.openPart(.text, item.id, sink),
                .reasoning => {},
                .tool, .file_change => try self.startTool(scratch, item, sink),
                .other => {},
            },
            .item_completed => |item| try self.showItem(scratch, item, sink),
            .failure => |failure| if (failure.willRetry) {
                try sink.onEvent(agent.Event{ .diagnostic = .{ .message = failure.@"error".message } });
            },
            .refused => |refused_method| {
                const text = try std.fmt.allocPrint(scratch, "Declined a request from Codex ({s}). Turns run without approvals.", .{refused_method});
                try sink.onEvent(agent.Event{ .diagnostic = .{ .message = text } });
            },
            .response, .token_usage, .earlier_usage, .completed, .other => {},
        }
        const suppress_raw = switch (note) {
            .text_delta, .reasoning_delta, .reasoning_part => true,
            else => std.mem.startsWith(u8, method, "rawResponseItem/"),
        };
        if (!suppress_raw) try sink.onEvent(agent.Event{ .raw_native = .{ .json = json } });
    }

    fn openStep(self: *Stream, sink: anytype) !void {
        if (self.step != .pending) return;
        self.step = .open;
        try sink.onEvent(agent.Event{ .step_started = .{ .step = step_number, .model = self.model } });
    }

    /// A delta can arrive before its item starts, so either one opens the part.
    fn openPart(self: *Stream, kind: agent.PartKind, id: []const u8, sink: anytype) !*ItemState {
        try self.openStep(sink);
        const state = try self.part(id);
        if (!state.started) {
            state.started = true;
            try sink.onEvent(agent.Event{ .part_started = .{ .step = step_number, .index = state.index, .kind = kind, .id = id } });
        }
        return state;
    }

    fn showDelta(self: *Stream, kind: agent.PartKind, id: []const u8, text: []const u8, sink: anytype) !void {
        const state = try self.openPart(kind, id, sink);
        if (state.done) return;
        try sink.onEvent(agent.Event{ .part_delta = .{ .step = step_number, .index = state.index, .kind = kind, .delta = text } });
    }

    fn startTool(self: *Stream, scratch: Allocator, item: Note.Item, sink: anytype) !void {
        try self.openStep(sink);
        const state = try self.tool(item.id);
        if (state.started) return;
        state.started = true;
        state.tool = true;
        try sink.onEvent(agent.Event{ .tool_started = try item.toolCall(scratch) });
    }

    fn showItem(self: *Stream, scratch: Allocator, item: Note.Item, sink: anytype) !void {
        switch (item.kind()) {
            .text => {
                const state = try self.openPart(.text, item.id, sink);
                if (state.done) return;
                state.done = true;
                const commentary = eql(u8, item.phase orelse "", "commentary");
                try sink.onEvent(agent.Event{ .text = .{
                    .text = item.text orelse "",
                    .index = state.index,
                    .final = if (item.isFinal()) true else if (commentary) false else null,
                } });
            },
            .reasoning => {
                const text = try item.reasoningText(scratch);
                // Codex completes an empty item when it keeps the reasoning private.
                if (text.len == 0 and !self.items.contains(item.id)) return;
                const state = try self.openPart(.reasoning, item.id, sink);
                if (state.done) return;
                state.done = true;
                try sink.onEvent(agent.Event{ .reasoning = .{ .text = text, .index = state.index } });
            },
            .tool, .file_change => {
                try self.startTool(scratch, item, sink);
                const state = try self.tool(item.id);
                if (state.done) return;
                state.done = true;
                if (item.kind() == .file_change) try sink.onEvent(agent.Event{ .file_change = .{
                    .id = item.id,
                    .status = item.status orelse "",
                    .changes = try item.fileChanges(scratch),
                } });
                try sink.onEvent(agent.Event{ .tool_finished = try item.toolResult(scratch) });
            },
            .other => {},
        }
    }

    pub fn connectionLost(_: *const Stream, sink: anytype, arena: Allocator, cause: anyerror) !void {
        const message = try std.fmt.allocPrint(arena, "Lost the connection to the Codex app-server daemon ({s}). Reconnecting to the same turn.", .{@errorName(cause)});
        try sink.onEvent(agent.Event{ .diagnostic = .{ .message = message } });
    }

    pub fn close(self: *Stream, reason: []const u8, sink: anytype) !void {
        if (self.step != .open) return;
        self.step = .closed;
        var it = self.items.iterator();
        while (it.next()) |entry| {
            const state = entry.value_ptr;
            if (state.tool and state.started and !state.done) {
                state.done = true;
                try sink.onEvent(agent.Event{ .tool_finished = .{
                    .id = entry.key_ptr.*,
                    .ok = false,
                    .output = "",
                } });
            }
        }
        // The model call that failed or was cut short went uncounted.
        const turn = if (eql(u8, reason, "completed")) self.usage.turn() else null;
        try sink.onEvent(agent.Event{ .step_streamed = .{ .step = step_number } });
        try sink.onEvent(agent.Event{ .step_ended = .{
            .step = step_number,
            .finish_reason = reason,
            .tokens = turn,
            .turn = turn,
            .session_total = self.usage.sessionTotal(),
        } });
    }

    /// The caller owns the result, including the answer.
    pub fn result(self: *Stream) !agent.Result {
        if (self.answer.isBlank()) return error.MissingAnswer;
        const usage: agent.Usage = .{ .turn = self.usage.turn(), .session_total = self.usage.sessionTotal() };
        defer self.answer.text = null;
        return .{ .output = self.answer.text.?, .usage = usage };
    }
};
