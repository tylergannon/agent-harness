//! `agent board mcp`: the board as two tools for one seated peer.
//!
//! A provider starts this as a stdio MCP server next to its model. The board
//! and the peer are fixed on the command line by the harness, so nothing the
//! model passes can post as someone else or to another board. It appends to the
//! board itself, outside whatever sandbox the model's own tools run in, which
//! is how a read-only peer can still speak.
const std = @import("std");
const agent = @import("agent");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Json = agent.codec.Json;
const Value = std.json.Value;
const Board = agent.Board;
const presence = @import("presence.zig");

pub const server_name = "agent_board";

/// The longest request line: a post with room to spare.
const max_line = 1024 * 1024;

const tools_json =
    \\{"tools":[{"name":"board_post","description":"Use share:true for history only (mentions inert), or to:NAME for mail. Mail to all can wake everyone. Inline @name in mail also addresses that peer. Use bare names in prose.","inputSchema":{"type":"object","properties":{"to":{"type":"string","description":"A peer name, or all"},"text":{"type":"string"},"kind":{"type":"string","enum":["brief","note","question","answer","review","handoff","done"],"description":"Default note. Use answer with reply_to for a reply, review for findings and done for a final result."},"reply_to":{"type":"integer","description":"The seq this answers"},"share":{"type":"boolean","description":"Shared history only. Omit to."}},"required":["text"]},"annotations":{"readOnlyHint":false,"destructiveHint":false,"idempotentHint":false,"openWorldHint":false}},{"name":"board_read","description":"Omit arguments for unread mail. Use shared:true to browse all discussion without acknowledging. Use seqs for full messages, linked replies and events.","inputSchema":{"type":"object","properties":{"after":{"type":"integer","description":"Leave out to get everything unread. Set it to skip unread messages at or below this seq."},"seqs":{"type":"array","items":{"type":"integer"}},"shared":{"type":"boolean"},"before":{"type":"integer"}}},"annotations":{"readOnlyHint":false,"destructiveHint":false,"idempotentHint":false,"openWorldHint":false}}]}
;

pub const Server = struct {
    io: Io,
    gpa: Allocator,
    /// Where native sessions report themselves. Null knows of none.
    state: ?[]const u8 = null,
    board: Board.Board,
    peer: []const u8,

    const Reply = Board.ToolReply;

    /// Serves until the client closes stdin.
    pub fn serve(self: Server, reader: *Io.Reader, writer: *Io.Writer) !void {
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        while (try reader.takeDelimiter('\n')) |raw| {
            _ = scratch.reset(.{ .retain_with_limit = 256 * 1024 });
            const line = std.mem.trim(u8, raw, &std.ascii.whitespace);
            if (line.len == 0) continue;
            try self.handle(scratch.allocator(), line, writer);
        }
    }

    fn handle(self: Server, arena: Allocator, line: []const u8, writer: *Io.Writer) !void {
        const request = std.json.parseFromSliceLeaky(Value, arena, line, .{}) catch return;
        if (request != .object) return;
        const method = switch (request.object.get("method") orelse return) {
            .string => |name| name,
            else => return,
        };
        // A notification has no id and gets no answer.
        const id = request.object.get("id") orelse return;
        const eql = std.mem.eql;
        if (eql(u8, method, "initialize")) {
            const wanted = if (request.object.get("params")) |params|
                (if (params == .object) (if (params.object.get("protocolVersion")) |v| (if (v == .string) v.string else null) else null) else null)
            else
                null;
            var out: Io.Writer.Allocating = .init(arena);
            try out.writer.writeAll("{\"protocolVersion\":");
            try Json([]const u8).encode(&out.writer, wanted orelse "2024-11-05");
            try out.writer.writeAll(",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"" ++ server_name ++ "\",\"version\":\"1\"}}");
            return respond(writer, id, out.written());
        }
        if (eql(u8, method, "ping")) return respond(writer, id, "{}");
        if (eql(u8, method, "tools/list")) return respond(writer, id, tools_json);
        if (eql(u8, method, "tools/call")) {
            const reply = self.call(arena, request.object.get("params")) catch |err| Reply{
                .text = try std.fmt.allocPrint(arena, "The board could not do that ({s}).", .{@errorName(err)}),
                .failed = true,
            };
            var out: Io.Writer.Allocating = .init(arena);
            try out.writer.writeAll("{\"content\":[{\"type\":\"text\",\"text\":");
            try Json([]const u8).encode(&out.writer, reply.text);
            try out.writer.print("}}],\"isError\":{}}}", .{reply.failed});
            return respond(writer, id, out.written());
        }
        try writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
        try writeId(writer, id);
        try writer.writeAll(",\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}\n");
        try writer.flush();
    }

    fn call(self: Server, arena: Allocator, params: ?Value) !Reply {
        const object = if (params) |p| (if (p == .object) p.object else return usage("Missing tool call parameters.")) else return usage("Missing tool call parameters.");
        const name = switch (object.get("name") orelse return usage("Missing tool name.")) {
            .string => |text| text,
            else => return usage("Missing tool name."),
        };
        var args: Io.Writer.Allocating = .init(arena);
        if (object.get("arguments")) |value| try std.json.Stringify.value(value, .{}, &args.writer) else try args.writer.writeAll("{}");
        // Asked for a post alone: only its recipient check uses them.
        const apps: []const []const u8 = if (std.mem.eql(u8, name, Board.SeatTools.post_name))
            presence.receivers(self.io, arena, self.gpa, self.state orelse "", self.board, try self.board.foldPeers(self.io, arena, self.gpa)) catch &.{}
        else
            &.{};
        const tools: Board.SeatTools = .{ .io = self.io, .gpa = self.gpa, .board = self.board, .peer = self.peer, .apps = apps };
        return try tools.call(arena, name, args.written()) orelse usage("Unknown tool. Use board_post or board_read.");
    }

    fn usage(text: []const u8) Reply {
        return .{ .text = text, .failed = true };
    }
};

fn writeId(writer: *Io.Writer, id: Value) !void {
    switch (id) {
        .integer => |n| try writer.print("{d}", .{n}),
        .string => |text| try Json([]const u8).encode(writer, text),
        else => try writer.writeAll("null"),
    }
}

fn respond(writer: *Io.Writer, id: Value, result: []const u8) !void {
    try writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try writeId(writer, id);
    try writer.print(",\"result\":{s}}}\n", .{result});
    try writer.flush();
}

pub fn run(io: Io, gpa: Allocator, state: []const u8, board: Board.Board, peer: []const u8) !void {
    const in_buf = try gpa.alloc(u8, max_line);
    defer gpa.free(in_buf);
    var out_buf: [4096]u8 = undefined;
    var stdin = Io.File.stdin().readerStreaming(io, in_buf);
    var stdout = Io.File.stdout().writerStreaming(io, &out_buf);
    const server: Server = .{ .io = io, .gpa = gpa, .state = state, .board = board, .peer = peer };
    server.serve(&stdin.interface, &stdout.interface) catch |err| switch (err) {
        error.ReadFailed, error.WriteFailed => {},
        else => return err,
    };
}

const testing = std.testing;

test "a seated peer posts and reads its own mail through the tools" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const board = try Board.Board.init(try tmp.dir.realPathFileAlloc(io, ".", a), "swarm");
    _ = try board.join(io, gpa, "amy", .{ .session_id = "s", .provider = "claude", .workdir = "/", .access = .@"read-only" });
    _ = try board.post(io, gpa, "coordinator", .{ .to = "amy", .text = "Check the parser." });
    _ = try board.post(io, gpa, "coordinator", .{ .to = "bob", .text = "Not for amy." });
    _ = try board.recordTurnStarted(io, gpa, "amy", .{ .run_id = "r", .offered_through = 0, .events_path = "/e" });

    const requests =
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}
        \\{"jsonrpc":"2.0","method":"notifications/initialized"}
        \\{"jsonrpc":"2.0","id":2,"method":"tools/list"}
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"board_read","arguments":{}}}
        \\{"jsonrpc":"2.0","id":"four","method":"tools/call","params":{"name":"board_post","arguments":{"to":"@bob","text":"Found it.","kind":"handoff"}}}
        \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"board_post","arguments":{"text":"no recipient"}}}
        \\{"jsonrpc":"2.0","id":6,"method":"nope"}
        \\
    ;
    var reader: Io.Reader = .fixed(requests);
    var out: Io.Writer.Allocating = .init(a);
    const server: Server = .{ .io = io, .gpa = gpa, .board = board, .peer = "amy" };
    try server.serve(&reader, &out.writer);

    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out.written(), "\n"), '\n');
    try testing.expect(std.mem.indexOf(u8, lines.next().?, "\"protocolVersion\":\"2025-06-18\"") != null);
    try testing.expect(std.mem.indexOf(u8, lines.next().?, "\"name\":\"board_read\"") != null);
    const read = lines.next().?;
    try testing.expect(std.mem.indexOf(u8, read, "Check the parser.") != null);
    try testing.expect(std.mem.indexOf(u8, read, "Not for amy.") == null);
    const posted = lines.next().?;
    try testing.expect(std.mem.startsWith(u8, posted, "{\"jsonrpc\":\"2.0\",\"id\":\"four\","));
    try testing.expect(std.mem.indexOf(u8, posted, "\"isError\":false") != null);
    try testing.expect(std.mem.indexOf(u8, lines.next().?, "\"isError\":true") != null);
    try testing.expect(std.mem.indexOf(u8, lines.next().?, "-32601") != null);
    try testing.expect(lines.next() == null);

    const fold = try board.foldPeers(io, a, gpa);
    // The read moved amy's cursor to her own mail, and her post went to bob.
    try testing.expectEqual(@as(u64, 2), fold.peers[0].committed_through);
    const last = fold.messages[fold.messages.len - 1];
    try testing.expectEqualStrings("amy", last.from);
    try testing.expectEqualStrings("bob", last.body.message.to.?);
    try testing.expectEqual(Board.MessageKind.handoff, last.body.message.kind);
}
