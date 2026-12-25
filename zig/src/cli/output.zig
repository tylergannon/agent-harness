//! Event streaming, progress tracking, and TOON/JSON stdout rendering helpers.
const std = @import("std");
const agent = @import("agent");
const store = @import("store.zig");
const dispatch = @import("dispatch.zig");
const errors = @import("errors.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Json = agent.codec.Json;
const eql = std.mem.eql;

const RunResult = errors.RunResult;
const RunFailure = errors.RunFailure;
const Status = errors.Status;
const statusOf = errors.statusOf;
const tailUtf8 = errors.tailUtf8;
const stderr_tail_bytes = errors.stderr_tail_bytes;

pub const toon_options: agent.codec.ToonOptions = .{
    .tabular_nulls = .drop_null_columns,
    .omit_empty_slices = true,
};

pub fn toonLine(writer: *Io.Writer, value: anytype) !void {
    try agent.codec.Toon(@TypeOf(value)).encodeWithOptions(writer, value, toon_options);
    try writer.writeByte('\n');
    try writer.flush();
}

pub fn emit(writer: *Io.Writer, json: bool, value: anytype) !void {
    if (json) try store.line(writer, value) else try toonLine(writer, value);
}

pub fn isBrokenPipe(stdout: *const Io.File.Writer, err: anyerror) bool {
    if (err != error.WriteFailed) return false;
    const write_err = stdout.err orelse return false;
    return write_err == error.BrokenPipe;
}

pub fn ignoreBrokenPipe(stdout: *const Io.File.Writer, err: anyerror) !void {
    if (isBrokenPipe(stdout, err)) return;
    return err;
}

/// Frames a raw multiline body after a TOON header block (e.g. `answer:` or `--full` message body).
pub fn writeRawBlock(writer: *Io.Writer, label: []const u8, body: []const u8, trailing_newline: bool) !void {
    if (label.len != 0) {
        try writer.writeAll(label);
        try writer.writeAll(":\n");
    }
    try writer.writeAll(body);
    if (trailing_newline and (body.len == 0 or body[body.len - 1] != '\n')) {
        try writer.writeByte('\n');
    }
}

pub const EventMode = enum { none, action, live };
pub const Tier = enum { action, live, debug };

pub fn tier(tag: std.meta.Tag(agent.Event)) Tier {
    return switch (tag) {
        .run_started,
        .session_bound,
        .run_finished,
        .session_closed,
        .step_started,
        .text,
        .reasoning,
        .tool_started,
        .tool_finished,
        .file_change,
        .diagnostic,
        .step_ended,
        => .action,
        .part_started, .part_delta, .step_streamed => .live,
        .raw_native => .debug,
    };
}

test "every event encodes via Json(agent.Event) and has a tier" {
    _ = Json(agent.Event);
    for (std.enums.values(std.meta.Tag(agent.Event))) |tag| {
        const expected: Tier = switch (tag) {
            .part_started, .part_delta, .step_streamed => .live,
            .raw_native => .debug,
            else => .action,
        };
        try std.testing.expectEqual(expected, tier(tag));
    }
}

/// The `--json` envelope. `output` stays a string even for structured answers.
/// Keeps stamped event timestamps monotonic across threads and clock steps.
var last_event_ts_ms: std.atomic.Value(i64) = .init(0);

pub fn nextEventTs(io: Io) i64 {
    const ts = store.now(io);
    const prev = last_event_ts_ms.rmw(.Max, ts, .monotonic);
    return @max(prev, ts);
}

pub fn stampEvent(event: *agent.Event, io: Io) void {
    switch (event.*) {
        inline else => |*payload| if (payload.ts_ms == 0) {
            payload.ts_ms = nextEventTs(io);
        },
    }
}

/// Where a command's result and its failure go.
pub const Layout = enum {
    /// All on stdout, with nothing on stderr except `--events`.
    document,
    /// One JSON object on stdout.
    json,
    /// `--output-schema`: stdout has only the answer. The rest is on stderr.
    answer,
    /// Board and config commands. Failures go to stderr as plain text.
    plain,
};

/// The lines that open a turn's document.
pub const Head = struct {
    session: []const u8,
    access: agent.Access,
    /// The command for the session's next turn. It is printed once the turn
    /// has ended, and only if the session can take another.
    @"resume": []const u8,
    /// The peer's own Git worktree, when it has one.
    worktree: ?agent.Board.Worktree = null,

    pub fn write(self: Head, writer: *Io.Writer) !void {
        const HeadDoc = struct {
            pub const json_schema = .{ .require_nullable_fields = false };

            session: []const u8,
            access: agent.Access,
            worktree: ?[]const u8 = null,
            branch: ?[]const u8 = null,
        };
        try toonLine(writer, HeadDoc{
            .session = self.session,
            .access = self.access,
            .worktree = if (self.worktree) |wt| wt.path else null,
            .branch = if (self.worktree) |wt| wt.branch else null,
        });
    }
};

/// One invocation's output. It prints a turn's head once, whichever of the
/// start and a failure comes first.
pub const Output = struct {
    io: Io,
    events: EventMode = .none,
    layout: Layout = .document,
    /// Stderr needs no further message, such as after `run_finished`.
    reported: bool = false,
    /// Stderr.
    writer: *Io.Writer,
    stdout: *Io.Writer,
    head: ?Head = null,
    head_written: bool = false,
    run_id: ?[]const u8 = null,
    /// Set while the session can take another turn. `--json` prints it, and a
    /// document prints the head's shorter `resume` line.
    resume_command: ?[]const u8 = null,
    /// A control receipt's own word, in place of the error's `Status`.
    receipt: ?agent.control.ReceiptStatus = null,
    warnings: []const u8 = "",
    /// An answer to deliver along with the failure.
    answer: ?[]const u8 = null,
    /// Where a `--detach` launcher waits to hear what became of this turn.
    admission: ?[]const u8 = null,
    peer: []const u8 = "",

    /// Tells the launcher once. Later calls do nothing.
    pub fn admit(self: *Output, admission: dispatch.Admission) void {
        const path = self.admission orelse return;
        self.admission = null;
        dispatch.report(self.io, path, admission) catch {};
    }

    const Failure = struct { @"error": []const u8, status: []const u8 };

    /// Where the document goes. Null when `--events` has stderr to itself.
    fn document(self: *const Output) ?*Io.Writer {
        return switch (self.layout) {
            .document => self.stdout,
            .answer => if (self.events == .none) self.writer else null,
            .json, .plain => null,
        };
    }

    pub fn writeHead(self: *Output) !void {
        const head = self.head orelse return;
        if (self.head_written) return;
        self.head_written = true;
        if (self.document()) |writer| try head.write(writer);
    }

    pub fn writeResume(self: *const Output, writer: *Io.Writer) !void {
        const head = self.head orelse return;
        if (self.resume_command == null) return;
        try toonLine(writer, struct { @"resume": []const u8 }{ .@"resume" = head.@"resume" });
    }

    /// Something went wrong that does not fail the command.
    pub fn warn(self: *Output, arena: Allocator, message: []const u8) void {
        self.emit(.{ .diagnostic = .{ .message = message } }) catch {};
        if (self.layout == .plain) return;
        self.warnings = if (self.warnings.len == 0) message else std.fmt.allocPrint(arena, "{s} {s}", .{ self.warnings, message }) catch return;
    }

    pub fn warning(self: *const Output) ?[]const u8 {
        return if (self.warnings.len == 0) null else self.warnings;
    }

    /// The end of a turn's document. The answer goes last and exactly as the
    /// model wrote it.
    pub fn writeAnswer(self: *Output, answer: []const u8, posted_seq: ?u64) !void {
        try self.writeHead();
        if (self.document()) |writer| {
            if (posted_seq) |seq| try toonLine(writer, struct { posted: u64 }{ .posted = seq });
            if (self.warning()) |text| try toonLine(writer, struct { warning: []const u8 }{ .warning = text });
            try self.writeResume(writer);
        }
        try writeRawBlock(self.stdout, if (self.layout == .document) "answer" else "", answer, false);
        try self.stdout.flush();
    }

    pub fn fail(self: *Output, err: anyerror, message: []const u8) !void {
        if (!self.reported and (self.events != .none or self.layout == .plain))
            self.emit(.{ .diagnostic = .{ .message = message, .failure = true } }) catch {};
        const status = if (self.receipt) |receipt| @tagName(receipt) else @tagName(statusOf(err));
        switch (self.layout) {
            .plain => return,
            .json => return store.line(self.stdout, RunFailure{
                .@"error" = message,
                .status = status,
                .session_id = if (self.head) |head| head.session else null,
                .run_id = self.run_id,
                .access = if (self.head) |head| head.access else null,
                .resume_command = self.resume_command,
                .warning = self.warning(),
                .output = self.answer,
            }),
            .document, .answer => {},
        }
        try self.writeHead();
        if (self.document()) |writer| {
            if (self.warning()) |text| try toonLine(writer, struct { warning: []const u8 }{ .warning = text });
            try toonLine(writer, Failure{ .@"error" = message, .status = status });
            try self.writeResume(writer);
        }
        if (self.answer) |answer| {
            try writeRawBlock(self.stdout, if (self.layout == .document) "answer" else "", answer, false);
            try self.stdout.flush();
        }
    }

    pub fn emit(self: Output, event: agent.Event) !void {
        var stamped = event;
        stampEvent(&stamped, self.io);
        switch (self.events) {
            .none => {
                if (stamped != .diagnostic or self.layout != .plain) return;
                try self.writer.print("{s}\n", .{stamped.diagnostic.message});
                return self.writer.flush();
            },
            .action => if (tier(stamped) != .action) return,
            .live => if (tier(stamped) == .debug) return,
        }
        switch (stamped) {
            .reasoning => |reasoning| if (reasoning.text.len == 0) return,
            .tool_finished => |result| {
                const tail = tailUtf8(result.output, stderr_tail_bytes);
                var shown = result;
                shown.output_bytes = result.output_bytes orelse result.output.len;
                shown.output = tail.slice;
                shown.truncated = tail.truncated;
                return store.line(self.writer, agent.Event{ .tool_finished = shown });
            },
            else => {},
        }
        return store.line(self.writer, stamped);
    }

    pub fn announce(self: Output, session_path: []const u8, session_id: []const u8, turn: store.Pending, resume_command: []const u8) !void {
        if (self.events != .none) return self.emit(.{ .run_started = .{
            .session_id = session_id,
            .run_id = turn.run_id,
            .session_path = session_path,
            .access = turn.access,
            .resume_command = resume_command,
        } });
    }

    /// `resume_command` is null when the session cannot take another turn, and
    /// `diagnostic` is null on success.
    pub fn finished(self: Output, attempt: store.Attempt, resume_command: ?[]const u8, posted_seq: ?u64, diagnostic: ?[]const u8) !void {
        if (self.events != .none) return self.emit(.{ .run_finished = .{
            .ok = diagnostic == null,
            .diagnostic = diagnostic,
            .usage = attempt.usage,
            .resumable = resume_command != null,
            .resume_command = resume_command,
            .access = attempt.pending.access,
            .posted_seq = posted_seq,
        } });
    }

    pub fn closed(self: Output, s: store.Session) !void {
        const event = closedEvent(s);
        if (self.events != .none) try self.emit(event);
        if (self.layout == .document) {
            const Closed = struct {
                pub const json_schema = .{ .require_nullable_fields = false };

                session: []const u8,
                status: Status,
                release: store.Release,
                warning: ?[]const u8,
            };
            return toonLine(self.stdout, Closed{ .session = s.id, .status = .closed, .release = s.release, .warning = event.session_closed.warning });
        }
        if (self.events != .none) return;
        try self.writer.print("Closed {s} ({t})\n", .{ s.id, s.release });
        if (event.session_closed.warning) |message| try self.writer.print("{s}\n", .{message});
        try self.writer.flush();
    }
};

pub fn closedEvent(s: store.Session) agent.Event {
    const warning: ?[]const u8 = if (s.release == .unconfirmed) "Native release unconfirmed. Prior work may still be running." else null;
    return .{ .session_closed = .{ .session_id = s.id, .release = s.release, .warning = warning } };
}

test "stderr tiers filter events and shorten only tool output" {
    const testing = std.testing;
    const long: [stderr_tail_bytes + 10]u8 = @splat('x');
    const events = [_]agent.Event{
        .{ .part_delta = .{ .step = 1, .index = 0, .kind = .text, .delta = "h" } },
        .{ .reasoning = .{ .text = "" } },
        .{ .raw_native = .{ .json = "{}" } },
        .{ .diagnostic = .{ .message = "refused", .failure = true } },
        .{ .tool_finished = .{ .id = "t", .ok = true, .output = &long } },
    };
    for ([_]struct { EventMode, usize }{ .{ .none, 1 }, .{ .action, 2 }, .{ .live, 3 } }) |case| {
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        const output: Output = .{ .io = testing.io, .events = case[0], .layout = .plain, .writer = &out.writer, .stdout = &out.writer };
        for (events) |event| {
            if (event == .tool_finished) try testing.expectEqual(long.len, event.tool_finished.output.len);
            try output.emit(event);
        }
        const text = out.written();
        try testing.expectEqual(case[1], std.mem.countScalar(u8, text, '\n'));
        if (case[0] == .none) {
            try testing.expectEqualStrings("refused\n", text);
            continue;
        }
        for ([_][]const u8{ "\"ts_ms\":", "\"failure\":true", "\"output_bytes\":2058", "\"truncated\":true" }) |field| {
            try testing.expect(std.mem.find(u8, text, field) != null);
        }
    }
}

const doing_detail_bytes = 300;

/// What a tool call acts on, the same way for every provider: its path or the
/// command itself, and the model's own label only when there is neither.
pub fn toolDetail(scratch: Allocator, call: agent.ToolCall) ![]const u8 {
    if (call.path) |path| return path;
    if (call.input_json) |json| {
        if (std.json.parseFromSlice(std.json.Value, scratch, json, .{})) |parsed| {
            if (parsed.value == .object) for (parsed.value.object.values()) |value| {
                if (value == .string) return value.string;
            };
        } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    }
    const label = call.description orelse return "";
    // Codex reports the command inside the login shell that runs it.
    const flag = " -lc ";
    const at = std.mem.find(u8, label, flag) orelse return label;
    if (std.mem.findAny(u8, label[0..at], " '\"") != null) return label;
    const cmd = label[at + flag.len ..];
    if (cmd.len >= 2 and (cmd[0] == '\'' or cmd[0] == '"') and cmd[cmd.len - 1] == cmd[0])
        return cmd[1 .. cmd.len - 1];
    return cmd;
}

/// Tracks the running turn's current activity in memory and writes advisory
/// `progress.json` snapshots without fsync.
pub const ProgressTracker = struct {
    const OpenTool = struct {
        id: []const u8,
        name: []const u8,
        detail: []const u8,
    };

    gpa: Allocator,
    step_arena: std.heap.ArenaAllocator,
    open_tools: std.ArrayList(OpenTool) = .empty,
    doing: ?[]const u8 = null,

    pub fn init(gpa: Allocator) ProgressTracker {
        return .{ .gpa = gpa, .step_arena = .init(gpa) };
    }

    pub fn deinit(self: *ProgressTracker) void {
        self.open_tools.deinit(self.gpa);
        self.step_arena.deinit();
    }

    fn formatTool(arena: Allocator, verb: []const u8, tool: OpenTool) ![]const u8 {
        const sep = if (tool.detail.len == 0) "" else ": ";
        return std.fmt.allocPrint(arena, "{s} {s}{s}{s}", .{ verb, tool.name, sep, tool.detail });
    }

    // Claude can request a Read behind a long Bash call and return both results
    // together. We know which results are outstanding, not which tool has the CPU.
    fn pending(self: *ProgressTracker) ![]const u8 {
        const tools = self.open_tools.items;
        const a = self.step_arena.allocator();
        const verb = if (tools.len == 1) "awaiting" else try std.fmt.allocPrint(a, "awaiting {d} results, oldest", .{tools.len});
        return formatTool(a, verb, tools[0]);
    }

    /// Updates `doing` from an event and returns true when a progress write is warranted.
    fn apply(self: *ProgressTracker, event: agent.Event) !bool {
        switch (event) {
            .step_started => {
                self.open_tools.clearRetainingCapacity();
                _ = self.step_arena.reset(.{ .retain_with_limit = 64 * 1024 });
                self.doing = "model step started";
                return true;
            },
            .tool_started => |call| {
                const a = self.step_arena.allocator();
                var detail_scratch: std.heap.ArenaAllocator = .init(self.gpa);
                defer detail_scratch.deinit();
                const raw_detail = try toolDetail(detail_scratch.allocator(), call);
                const detail = try a.dupe(u8, agent.Board.truncateUtf8Prefix(raw_detail, doing_detail_bytes));
                const entry: OpenTool = .{
                    .id = try a.dupe(u8, call.id),
                    .name = try a.dupe(u8, call.name),
                    .detail = detail,
                };
                try self.open_tools.append(self.gpa, entry);
                self.doing = try self.pending();
                return true;
            },
            .tool_finished => |result| {
                for (self.open_tools.items, 0..) |tool, i| {
                    if (!eql(u8, tool.id, result.id)) continue;
                    const done = self.open_tools.orderedRemove(i);
                    self.doing = if (self.open_tools.items.len != 0)
                        try self.pending()
                    else
                        try formatTool(self.step_arena.allocator(), if (result.ok) "ran" else "failed", done);
                    return true;
                }
                return false;
            },
            .text, .reasoning => |said| {
                if (said.text.len == 0) return false;
                if (self.open_tools.items.len == 0) {
                    const a = self.step_arena.allocator();
                    const verb = if (event == .text) "wrote" else "thought";
                    self.doing = try std.fmt.allocPrint(a, "{s}: {s}", .{
                        verb,
                        agent.Board.truncateUtf8Prefix(said.text, doing_detail_bytes),
                    });
                }
                return true;
            },
            else => return false,
        }
    }

    fn observe(self: *ProgressTracker, io: Io, dir: Io.Dir, event: agent.Event) void {
        const should_write = self.apply(event) catch return;
        if (!should_write) return;
        store.writeProgress(io, dir, .{
            .last_event_ms = store.now(io),
            .doing = self.doing,
        }) catch {};
    }
};

test "ProgressTracker shows outstanding results in request order and retires finished tools by ID" {
    const gpa = std.testing.allocator;
    const step: agent.Event = .{ .step_started = .{ .step = 2 } };
    const read: agent.Event = .{ .tool_started = .{ .id = "a", .name = "Read", .path = "/src/main.zig" } };
    const build: agent.Event = .{ .tool_started = .{ .id = "b", .name = "Bash", .description = "Build it", .input_json = "{\"timeout\":5,\"command\":\"zig build\"}" } };
    const shell: agent.Event = .{ .tool_started = .{ .id = "c", .name = "command", .description = "/usr/bin/bash -lc 'sleep 45'" } };
    const labelled: agent.Event = .{ .tool_started = .{ .id = "d", .name = "Task", .description = "Review the diff" } };
    const read_done: agent.Event = .{ .tool_finished = .{ .id = "a", .ok = true, .output = "" } };
    const build_done: agent.Event = .{ .tool_finished = .{ .id = "b", .ok = true, .output = "" } };
    const read_failed: agent.Event = .{ .tool_finished = .{ .id = "a", .ok = false, .output = "denied" } };
    const text: agent.Event = .{ .text = .{ .text = "Two left." } };
    const delta: agent.Event = .{ .part_delta = .{ .step = 2, .index = 0, .kind = .text, .delta = "hi" } };

    const Case = struct { events: []const agent.Event, expected: ?[]const u8 };
    for ([_]Case{
        .{ .events = &.{}, .expected = null },
        .{ .events = &.{step}, .expected = "model step started" },
        .{ .events = &.{ read, read_done, step }, .expected = "model step started" },
        .{ .events = &.{ step, build, read }, .expected = "awaiting 2 results, oldest Bash: zig build" },
        .{ .events = &.{ step, build, read, read_done }, .expected = "awaiting Bash: zig build" },
        .{ .events = &.{ step, build, read, build_done, read_done }, .expected = "ran Read: /src/main.zig" },
        .{ .events = &.{ step, read, read_failed }, .expected = "failed Read: /src/main.zig" },
        .{ .events = &.{ step, read, build, build_done }, .expected = "awaiting Read: /src/main.zig" },
        .{ .events = &.{ step, read, build, read_done, build_done }, .expected = "ran Bash: zig build" },
        .{ .events = &.{ step, read, read_done, text }, .expected = "wrote: Two left." },
        .{ .events = &.{ step, shell }, .expected = "awaiting command: sleep 45" },
        .{ .events = &.{ step, labelled }, .expected = "awaiting Task: Review the diff" },
        .{ .events = &.{ step, text, build }, .expected = "awaiting Bash: zig build" },
    }) |case| {
        var tracker: ProgressTracker = .init(gpa);
        defer tracker.deinit();
        for (case.events) |ev| _ = try tracker.apply(ev);
        if (case.expected) |expected|
            try std.testing.expectEqualStrings(expected, tracker.doing.?)
        else
            try std.testing.expect(tracker.doing == null);
    }

    var tracker: ProgressTracker = .init(gpa);
    defer tracker.deinit();
    try std.testing.expect(!try tracker.apply(delta));
}

pub const Sink = struct {
    output: Output,
    attempt: *store.Attempt,
    arena: Allocator,
    progress: ProgressTracker,
    stderr_lost: bool = false,
    parent: ?store.Owner = null,
    failures: std.ArrayList([]const u8) = .empty,
    /// The provider's last line on stderr, in case it reports nothing better.
    /// A line that says it is an error stays, since advice can follow it.
    last_line: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *Sink) void {
        store.clearProgress(self.attempt.owner.io, self.attempt.owner.dir);
        self.progress.deinit();
        self.releaseParent();
    }

    /// The provider's own account of what went wrong.
    pub fn said(self: *const Sink) ?[]const u8 {
        if (self.failures.getLastOrNull()) |message| return message;
        return if (self.last_line.items.len == 0) null else self.last_line.items;
    }

    pub fn releaseParent(self: *Sink) void {
        if (self.parent) |parent| parent.deinit();
        self.parent = null;
    }

    pub fn onEvent(self: *Sink, event: agent.Event) !void {
        var enriched = event;
        switch (event) {
            .session_bound => |bound| {
                try self.attempt.bind(bound.native_id);
                self.releaseParent();
                enriched.session_bound.session_id = self.attempt.owner.session.id;
            },
            .tool_finished => |result| {
                enriched.tool_finished.output_bytes = result.output_bytes orelse result.output.len;
                enriched.tool_finished.truncated = result.truncated orelse false;
            },
            .step_ended => |step| if (step.session_total != null) {
                self.attempt.usage = .{ .turn = step.turn, .session_total = step.session_total };
            },
            .diagnostic => |d| if (d.failure and d.message.len != 0) {
                // A diagnostic borrows the provider's line buffer. Keep a
                // copy until we know whether this run ended in failure.
                for (self.failures.items) |message| {
                    if (eql(u8, message, d.message)) break;
                } else {
                    try self.failures.append(self.arena, try self.arena.dupe(u8, d.message));
                }
            } else if (std.mem.trim(u8, d.message, &std.ascii.whitespace).len != 0 and
                !std.ascii.startsWithIgnoreCase(self.last_line.items, "error:"))
            {
                self.last_line.clearRetainingCapacity();
                try self.last_line.appendSlice(self.arena, d.message);
            },
            else => {},
        }
        stampEvent(&enriched, self.output.io);
        self.progress.observe(self.attempt.owner.io, self.attempt.owner.dir, enriched);
        if (!self.stderr_lost) self.output.emit(enriched) catch {
            self.stderr_lost = true;
        };
    }
};

test "a turn's document holds the head, then the answer or the failure" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const head: Head = .{ .session = "session_1", .access = .full, .@"resume" = "agent --resume session_1 --access full 'PROMPT'" };
    const opening = "session: session_1\naccess: full\n";
    const next = "resume: agent --resume session_1 --access full 'PROMPT'\n";
    const answer = "Two paragraphs.\n\n```\nanswer:\n```";
    for ([_]struct { layout: Layout, fails: bool = false, late: bool = false, continues: bool = false, stdout: []const u8, stderr: []const u8 = "" }{
        .{ .layout = .document, .stdout = opening ++ "posted: 7\nwarning: Nobody is there.\nanswer:\n" ++ answer },
        .{ .layout = .document, .continues = true, .stdout = opening ++ "posted: 7\nwarning: Nobody is there.\n" ++ next ++ "answer:\n" ++ answer },
        .{ .layout = .document, .fails = true, .continues = true, .stdout = opening ++ "warning: Nobody is there.\nerror: In use.\nstatus: busy\n" ++ next },
        .{ .layout = .answer, .stdout = answer, .stderr = opening ++ "posted: 7\nwarning: Nobody is there.\n" },
        .{ .layout = .document, .fails = true, .stdout = opening ++ "warning: Nobody is there.\nerror: In use.\nstatus: busy\n" },
        .{ .layout = .answer, .fails = true, .stdout = "", .stderr = opening ++ "warning: Nobody is there.\nerror: In use.\nstatus: busy\n" },
        .{ .layout = .document, .fails = true, .late = true, .stdout = opening ++ "warning: Nobody is there.\nerror: In use.\nstatus: busy\nanswer:\n" ++ answer },
        .{ .layout = .json, .fails = true, .stdout = "{\"error\":\"In use.\",\"status\":\"busy\",\"session_id\":\"session_1\",\"access\":\"full\",\"warning\":\"Nobody is there.\"}\n" },
        .{ .layout = .plain, .fails = true, .stdout = "", .stderr = "Nobody is there.\nIn use.\n" },
    }) |case| {
        var stdout: Io.Writer.Allocating = .init(arena);
        var stderr: Io.Writer.Allocating = .init(arena);
        var output: Output = .{ .io = testing.io, .layout = case.layout, .writer = &stderr.writer, .stdout = &stdout.writer, .head = head };
        output.warn(arena, "Nobody is there.");
        if (case.late) output.answer = answer;
        if (case.continues) output.resume_command = "/bin/agent --resume session_1 --access full";
        if (case.fails) try output.fail(error.SessionBusy, "In use.") else try output.writeAnswer(answer, 7);
        try testing.expectEqualStrings(case.stdout, stdout.written());
        try testing.expectEqualStrings(case.stderr, stderr.written());
    }
}

test "announce writes only events, with monotonic ts_ms" {
    const testing = std.testing;
    const io = testing.io;
    const session_id = "session_00000000000000000000000000000000";
    const turn: store.Pending = .{ .run_id = "run_00000000000000000000000000000000", .started_ms = 1, .access = .@"read-only" };
    var owner: store.Owner = undefined;
    const attempt: store.Attempt = .{ .owner = &owner, .pending = turn, .turns = &.{} };

    var plain: Io.Writer.Allocating = .init(testing.allocator);
    defer plain.deinit();
    const plain_out: Output = .{ .io = io, .events = .none, .writer = &plain.writer, .stdout = &plain.writer };
    try plain_out.announce("/s/session.json", session_id, turn, "agent --resume id --access read-only");
    try testing.expectEqualStrings("", plain.written());

    var json_out: Io.Writer.Allocating = .init(testing.allocator);
    defer json_out.deinit();
    const ev_out: Output = .{ .io = io, .events = .action, .writer = &json_out.writer, .stdout = &json_out.writer };
    try ev_out.announce("/s/session.json", session_id, turn, "agent --resume id --access read-only");
    try ev_out.finished(attempt, "agent --resume id --access read-only", null, null);
    var lines = std.mem.tokenizeScalar(u8, json_out.written(), '\n');
    var prev_ts: i64 = 1_700_000_000_000;
    var count: usize = 0;
    while (lines.next()) |raw| {
        var scratch = std.heap.ArenaAllocator.init(testing.allocator);
        defer scratch.deinit();
        const ev = try Json(agent.Event).decode(scratch.allocator(), raw, null);
        const ts: i64 = switch (ev) {
            inline else => |p| p.ts_ms,
        };
        try testing.expect(ts > 1_700_000_000_000);
        try testing.expect(ts >= prev_ts);
        prev_ts = ts;
        count += 1;
    }
    try testing.expectEqual(2, count);
}

test "Sink.onEvent survives a broken stderr writer" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const root = try std.fs.path.join(arena, &.{ try tmp.dir.realPathFileAlloc(io, ".", arena), "zig/sessions" });
    var owner = try store.Owner.create(io, arena, root, .{
        .provider = .claude,
        .transport = .claude,
        .provider_home = "/h",
        .workdir = "/w",
        .model = "sonnet",
        .effort = .low,
    });
    defer owner.deinit();
    var attempt = try owner.begin(arena, .{ .prompt = "hi", .access = .full }, null);

    // Fixed zero-capacity writer always returns error.WriteFailed on flush/write.
    var broken_buf: [0]u8 = .{};
    var broken_stderr: Io.Writer = .fixed(&broken_buf);
    var sink: Sink = .{
        .output = .{ .io = io, .events = .action, .writer = &broken_stderr, .stdout = &broken_stderr },
        .attempt = &attempt,
        .arena = arena,
        .progress = .init(testing.allocator),
    };
    defer sink.deinit();
    try sink.onEvent(.{ .text = .{ .text = "first" } });
    try testing.expect(sink.stderr_lost);
    try sink.onEvent(.{ .text = .{ .text = "second" } });
    try sink.onEvent(.{ .step_ended = .{ .step = 1, .turn = null, .session_total = .{ .input = 1, .output = 2, .reasoning = 0, .cache = .{ .read = 0, .write = 0 } } } });
    try testing.expectEqual(2, attempt.usage.session_total.?.output);
}
