const std = @import("std");
const agent = @import("root.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const Codex = struct {
    workdir: []const u8 = ".",
    model: ?[]const u8 = null,
    effort: ?agent.Effort = null,
    thread_id: ?[36]u8 = null,
    session_total: ?agent.Tokens = null,

    pub fn threadId(value: []const u8) ![36]u8 {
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

    /// Archive only on explicit request. Dropping a harness leaves its thread resumable.
    pub fn archive(self: *Codex, io: Io) !void {
        const id = self.thread_id orelse return;
        var child = try std.process.spawn(io, .{
            .argv = &.{ "codex", "archive", &id },
            .stdin = .ignore,
        });
        defer child.kill(io);
        if (!(try child.wait(io)).success()) return error.ArchiveFailed;
        self.thread_id = null;
        self.session_total = null;
    }

    pub fn runTurn(self: *Codex, io: Io, gpa: Allocator, turn: agent.Turn, sink: anytype) !agent.Result {
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(gpa);
        const sandbox: []const u8 = switch (turn.access) {
            .full => "danger-full-access",
            .workspace => "workspace-write",
            .@"read-only" => "read-only",
        };
        try args.appendSlice(gpa, &.{
            "codex",     "exec",  "--json", "--skip-git-repo-check", "-C", self.workdir,
            "--sandbox", sandbox, "-c",     "approval_policy=never",
        });
        if (self.model) |m| try args.appendSlice(gpa, &.{ "--model", m });
        var buf: [64]u8 = undefined;
        if (self.effort) |effort| {
            const cfg = try std.fmt.bufPrint(&buf, "model_reasoning_effort=\"{t}\"", .{effort});
            try args.appendSlice(gpa, &.{ "-c", cfg });
        }
        if (turn.schema_path) |path| try args.appendSlice(gpa, &.{ "--output-schema", path });
        if (self.thread_id) |*id| {
            try args.appendSlice(gpa, &.{ "resume", "--", id, "-" });
        } else {
            try args.appendSlice(gpa, &.{ "--", "-" });
        }

        var child = try std.process.spawn(io, .{
            .argv = args.items,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        defer child.kill(io);
        try child.stdin.?.writeStreamingAll(io, turn.prompt);
        child.stdin.?.close(io);
        child.stdin = null;

        var stream: Stream = .{ .session = self, .resuming = self.thread_id != null };
        errdefer if (stream.answer) |a| gpa.free(a);
        errdefer self.session_total = null;
        try stream.read(io, gpa, &child, turn.idle_timeout, sink);
        const term = try child.wait(io);
        if (!term.success()) return error.CodexFailed;
        if (stream.phase != .completed) return error.IncompleteTurn;
        return .{ .output = stream.answer orelse return error.MissingAnswer, .usage = stream.usage };
    }
};

const Wire = struct {
    type: []const u8,
    thread_id: ?[]const u8 = null,
    message: ?[]const u8 = null,
    @"error": ?struct { message: []const u8 } = null,
    item: ?struct {
        type: []const u8,
        id: []const u8 = "",
        text: ?[]const u8 = null,
        command: ?[]const u8 = null,
        tool: ?[]const u8 = null,
        aggregated_output: ?[]const u8 = null,
        exit_code: ?i32 = null,
        status: []const u8 = "",
        changes: []const agent.FileChange = &.{},
    } = null,
    usage: ?struct {
        input_tokens: u64 = 0,
        cached_input_tokens: u64 = 0,
        cache_write_input_tokens: u64 = 0,
        output_tokens: u64 = 0,
        reasoning_output_tokens: u64 = 0,
    } = null,
};

const Stream = struct {
    session: *Codex,
    resuming: bool,
    phase: enum { fresh, bound, running, completed } = .fresh,
    answer: ?[]const u8 = null,
    usage: agent.Usage = .{},

    fn read(self: *Stream, io: Io, gpa: Allocator, child: *std.process.Child, idle: ?Io.Duration, sink: anytype) !void {
        var storage: Io.File.MultiReader.Buffer(2) = undefined;
        var pipes: Io.File.MultiReader = undefined;
        pipes.init(gpa, io, storage.toStreams(), &.{ child.stdout.?, child.stderr.? });
        defer pipes.deinit();
        const out = pipes.reader(0);
        const err = pipes.reader(1);
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const timeout: Io.Timeout = if (idle) |d| .{ .duration = .{ .raw = d, .clock = .awake } } else .none;
        while (pipes.fill(4096, timeout)) |_| {
            while (std.mem.findScalar(u8, err.buffered(), '\n')) |end| {
                try sink.onEvent(agent.Event{ .diagnostic = .{ .message = err.buffered()[0..end] } });
                err.toss(end + 1);
            }
            while (std.mem.findScalar(u8, out.buffered(), '\n')) |end| {
                const line = out.buffered()[0..end];
                const event = try self.parse(gpa, scratch.allocator(), line);
                try sink.onEvent(event);
                _ = scratch.reset(.retain_capacity);
                out.toss(end + 1);
            }
        } else |e| switch (e) {
            error.EndOfStream => {},
            error.Timeout => return error.IdleTimeout,
            else => return e,
        }
        try pipes.checkAnyError();
        if (err.bufferedLen() > 0) try sink.onEvent(agent.Event{ .diagnostic = .{ .message = err.buffered() } });
        if (out.bufferedLen() != 0) return error.IncompleteTurn;
    }

    fn parse(self: *Stream, gpa: Allocator, scratch: Allocator, line: []const u8) !agent.Event {
        const msg = try std.json.parseFromSliceLeaky(Wire, scratch, line, .{ .ignore_unknown_fields = true });
        if (eql(u8, msg.type, "thread.started")) {
            const id = try Codex.threadId(msg.thread_id orelse return error.MissingThread);
            if (self.phase != .fresh) return error.UnexpectedThread;
            if (self.session.thread_id) |expected| {
                if (!eql(u8, &expected, &id)) return error.UnexpectedThread;
            }
            self.session.thread_id = id;
            self.phase = .bound;
            return .{ .session_bound = .{ .native_id = &self.session.thread_id.? } };
        }
        if (eql(u8, msg.type, "turn.started")) {
            if (self.phase != .bound) return error.UnexpectedTurn;
            self.phase = .running;
            return .{ .step_started = .{} };
        }
        if (eql(u8, msg.type, "turn.completed")) {
            if (self.phase != .running) return error.UnexpectedTurn;
            self.phase = .completed;
            // Codex exec 0.177.3 includes all prior turns on resume.
            if (msg.usage) |u| self.usage.session_total = .{
                .input = u.input_tokens -| u.cached_input_tokens,
                .output = u.output_tokens -| u.reasoning_output_tokens,
                .reasoning = u.reasoning_output_tokens,
                .cache = .{ .read = u.cached_input_tokens, .write = u.cache_write_input_tokens },
            };
            if (self.usage.session_total) |total| {
                self.usage.turn = if (!self.resuming) total else if (self.session.session_total) |prev| .{
                    .input = total.input -| prev.input,
                    .output = total.output -| prev.output,
                    .reasoning = total.reasoning -| prev.reasoning,
                    .cache = .{ .read = total.cache.read -| prev.cache.read, .write = total.cache.write -| prev.cache.write },
                } else null;
            }
            self.session.session_total = self.usage.session_total;
            return .{ .step_ended = self.usage };
        }
        if (eql(u8, msg.type, "error") or eql(u8, msg.type, "turn.failed")) {
            return .{ .diagnostic = .{ .message = if (msg.@"error") |e| e.message else msg.message orelse line } };
        }
        if (msg.item) |item| {
            const done = eql(u8, msg.type, "item.completed");
            if (self.phase != .running) return error.UnexpectedTurn;
            if (done and eql(u8, item.type, "agent_message")) {
                const text = item.text orelse return error.MissingAnswer;
                const copy = try gpa.dupe(u8, text);
                if (self.answer) |old| gpa.free(old);
                self.answer = copy;
                return .{ .text = .{ .text = text } };
            }
            if (done and eql(u8, item.type, "reasoning")) {
                return .{ .reasoning = .{ .text = item.text orelse "" } };
            }
            if (eql(u8, item.type, "file_change")) return .{ .file_change = .{
                .id = item.id,
                .status = item.status,
                .changes = item.changes,
            } };
            if (eql(u8, item.type, "command_execution") or eql(u8, item.type, "mcp_tool_call") or eql(u8, item.type, "tool_call")) {
                if (eql(u8, msg.type, "item.started")) return .{ .tool_started = .{
                    .id = item.id,
                    .name = item.command orelse item.tool orelse item.type,
                } };
                if (done) return .{ .tool_finished = .{
                    .id = item.id,
                    .ok = if (item.exit_code) |code| code == 0 else eql(u8, item.status, "completed"),
                    .output = item.aggregated_output orelse item.text orelse "",
                } };
            }
        }
        return .{ .raw_native = .{ .json = line } };
    }
};

test "Codex resume reports cumulative tokens, with a delta only from a known baseline" {
    const gpa = std.testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var session: Codex = .{};
    const initial =
        \\{"type":"turn.completed","usage":{"input_tokens":52250,"cached_input_tokens":47100,"output_tokens":317}}
    ;
    const resumed =
        \\{"type":"turn.completed","usage":{"input_tokens":70254,"cached_input_tokens":64839,"output_tokens":345}}
    ;
    var first: Stream = .{ .session = &session, .resuming = false, .phase = .running };
    const a = (try first.parse(gpa, scratch.allocator(), initial)).step_ended;
    try std.testing.expectEqual(5150, a.turn.?.input);

    var next: Stream = .{ .session = &session, .resuming = true, .phase = .running };
    const b = (try next.parse(gpa, scratch.allocator(), resumed)).step_ended;
    try std.testing.expectEqual(265, b.turn.?.input);
    try std.testing.expectEqual(28, b.turn.?.output);
    try std.testing.expectEqual(17739, b.turn.?.cache.read);

    session.session_total = null;
    var detached: Stream = .{ .session = &session, .resuming = true, .phase = .running };
    const c = (try detached.parse(gpa, scratch.allocator(), resumed)).step_ended;
    try std.testing.expect(c.turn == null);
    try std.testing.expectEqual(345, c.session_total.?.output);
}

test "the last completed answer and native ID survive reuse of the line buffer" {
    const gpa = std.testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var session: Codex = .{};
    var stream: Stream = .{ .session = &session, .resuming = false };
    defer if (stream.answer) |a| gpa.free(a);
    const lines = [_][]const u8{
        \\{"type":"thread.started","thread_id":"01234567-89ab-cdef-0123-456789abcdef"}
        ,
        \\{"type":"turn.started"}
        ,
        \\{"type":"item.completed","item":{"type":"agent_message","text":"Checking files"}}
        ,
        \\{"type":"item.completed","item":{"type":"agent_message","text":"Answer\n42"}}
        ,
        \\{"type":"turn.completed"}
        ,
    };
    for (lines) |line| {
        const bytes = try scratch.allocator().dupe(u8, line);
        _ = try stream.parse(gpa, scratch.allocator(), bytes);
        _ = scratch.reset(.free_all);
    }
    try std.testing.expectEqualStrings("01234567-89ab-cdef-0123-456789abcdef", &session.thread_id.?);
    try std.testing.expectEqualStrings("Answer\n42", stream.answer.?);
}
