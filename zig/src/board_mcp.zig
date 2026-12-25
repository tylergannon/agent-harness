//! `agent board mcp`: stdio tools bound to one board and peer.
//!
//! Harness workers can post and read. Interactive seats can also check status
//! and wait for mail. Only the command line sets the board and peer. The server
//! appends to the board outside the model's sandbox so a read-only peer can
//! still speak.
const std = @import("std");
const agent = @import("agent");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Json = agent.codec.Json;
const Value = std.json.Value;
const Board = agent.Board;
const build = @import("build_options");
const server_version = build.version ++ (if (build.revision.len == 0) "" else "-dev+g" ++ build.revision);
const presence = @import("presence.zig");
const inspect = @import("inspect.zig");
const runner = @import("runner.zig");
const collective = @import("board_wait.zig");

pub const server_name = "agent_board";

/// The longest request line: a post with room to spare.
const max_line = 1024 * 1024;

// Each tool is a single line so the list stays one stdio frame.
const post_json =
    \\{"name":"board_post","description":"Post once to the board. Replies go to the author unless to redirects them. cc only adds passive copies. Plain posts with no recipients stay in the log. @mentions in text never deliver mail or wake peers.","inputSchema":{"type":"object","properties":{"text":{"type":"string"},"to":{"type":"string","description":"Request attention from comma-separated peer names, or use all to broadcast."},"cc":{"type":"string","description":"Comma-separated peer names to copy without starting a turn."},"kind":{"type":"string","enum":["brief","note","question","answer","review","handoff","done"],"description":"Default note. Use answer with reply_to for a reply, review for findings and done for a final result."},"reply_to":{"type":"integer","description":"The seq this answers"}},"required":["text"],"additionalProperties":false},"annotations":{"readOnlyHint":false,"destructiveHint":false,"idempotentHint":false,"openWorldHint":false}}
;
const read_json =
    \\{"name":"board_read","description":"Read and acknowledge your unread mail including cc, oldest first, in full. Pass seqs for full messages or events. Browse all messages without acknowledging using history:true and optional before and limit.","inputSchema":{"type":"object","properties":{"history":{"type":"boolean"},"limit":{"type":"integer","minimum":1},"before":{"type":"integer","minimum":1},"after":{"type":"integer","description":"Skip unread messages at or below this seq."},"seqs":{"type":"array","items":{"type":"integer"}}},"additionalProperties":false},"annotations":{"readOnlyHint":false,"destructiveHint":false,"idempotentHint":false,"openWorldHint":false}}
;
const status_json =
    \\{"name":"board_status","description":"Show your board and seat, runner, active peers, unread counts and file claims without reading mail.","inputSchema":{"type":"object","properties":{},"additionalProperties":false},"annotations":{"readOnlyHint":true,"destructiveHint":false,"idempotentHint":true,"openWorldHint":false}}
;
const wait_json =
    \\{"name":"board_wait","description":"Check unread mail or replies without acknowledging. Use board_read to acknowledge. Poll by default. A timed wait blocks this connection. Use CLI board wait for long waits.","inputSchema":{"type":"object","properties":{"reply_to":{"type":"integer","minimum":1,"description":"Collect replies from all primary recipients of this message, or any one reply to a broadcast."},"all_of":{"type":"string","description":"Comma-separated senders required for reply_to."},"kind":{"type":"string","enum":["brief","note","question","answer","review","handoff","done"]},"until_idle":{"type":"boolean","description":"Also return when no automated work is running or due."},"timeout_seconds":{"type":"integer","minimum":0,"default":0,"maximum":30,"description":"Seconds to wait. Use 0 to check immediately."}},"additionalProperties":false},"annotations":{"readOnlyHint":true,"destructiveHint":false,"idempotentHint":true,"openWorldHint":false}}
;
const common_tools = "{\"tools\":[" ++ post_json ++ "," ++ read_json;
const worker_tools = common_tools ++ "]}";
const interactive_tools = common_tools ++ "," ++ status_json ++ "," ++ wait_json ++ "]}";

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
            try out.writer.writeAll(",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"" ++ server_name ++ "\",\"version\":\"" ++ server_version ++ "\"}}");
            return respond(writer, id, out.written());
        }
        if (eql(u8, method, "ping")) return respond(writer, id, "{}");
        if (eql(u8, method, "tools/list")) {
            const fold = try self.board.foldPeers(self.io, arena, self.gpa);
            return respond(writer, id, if (self.interactive(fold) != null) interactive_tools else worker_tools);
        }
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
        const status = std.mem.eql(u8, name, "board_status");
        if (status or std.mem.eql(u8, name, "board_wait")) {
            const fold = try self.board.foldPeers(self.io, arena, self.gpa);
            const seat = self.interactive(fold) orelse return usage("This tool needs an active interactive seat. Use board_post or board_read.");
            if (status) {
                if (!std.mem.eql(u8, args.written(), "{}")) return usage("board_status takes no arguments.");
                return self.showStatus(arena, fold);
            }
            const options = Json(WaitArgs).decode(arena, args.written(), null) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return usage("Use reply_to, all_of, kind, until_idle or timeout_seconds (0 to 30, default 0)."),
            };
            return self.wait(arena, seat.joined_seq, options);
        }
        // Asked for a post alone: only its recipient check uses them.
        const apps: []const []const u8 = if (std.mem.eql(u8, name, Board.SeatTools.post_name))
            presence.receivers(self.io, arena, self.gpa, self.state orelse "", self.board, try self.board.foldPeers(self.io, arena, self.gpa)) catch &.{}
        else
            &.{};
        const tools: Board.SeatTools = .{ .io = self.io, .gpa = self.gpa, .board = self.board, .peer = self.peer, .apps = apps };
        return try tools.call(arena, name, args.written()) orelse usage("Unknown tool. Check tools/list for this seat.");
    }

    fn interactive(self: Server, fold: Board.FoldResult) ?Board.PeerSnapshot {
        const seat = fold.seat(self.peer) orelse return null;
        return if (seat.harness == null) seat else null;
    }

    fn showStatus(self: Server, arena: Allocator, fold: Board.FoldResult) !Reply {
        const Peer = struct {
            name: []const u8,
            state: []const u8,
            role: ?[]const u8,
            unread: usize,
            auto_turns: usize,
            last_post: ?u64,
        };
        const Status = struct {
            board: []const u8,
            you: []const u8,
            head_seq: u64,
            runner: []const u8,
            peers: []const Peer,
            claims: []const Board.Claim,
        };
        var peers: std.ArrayList(Peer) = .empty;
        for (fold.peers) |peer| {
            if (!peer.active) continue;
            const state = if (peer.harness) |harness|
                @tagName(try inspect.sessionStatus(self.io, self.gpa, self.state orelse "", harness.session_id) orelse .closed)
            else
                "interactive";
            var unread: usize = 0;
            for (fold.messages) |record| {
                if (peer.owes(record, false)) unread += 1;
            }
            try peers.append(arena, .{ .name = peer.name, .state = state, .role = peer.label orelse peer.role, .unread = unread, .auto_turns = peer.auto_turns, .last_post = peer.last_post_seq });
        }
        const info = try runner.probe(self.io, arena, self.board);
        var out: Io.Writer.Allocating = .init(arena);
        try agent.codec.Toon(Status).encode(&out.writer, .{
            .board = self.board.name,
            .you = self.peer,
            .head_seq = fold.head_seq,
            .runner = if (info) |r| try r.withUsage(fold).summary(arena) else "none",
            .peers = peers.items,
            .claims = fold.claims,
        });
        return .{ .text = out.written() };
    }

    const WaitArgs = struct {
        pub const json_schema = .{ .require_nullable_fields = false };
        timeout_seconds: ?u32 = null,
        reply_to: ?u64 = null,
        all_of: ?[]const u8 = null,
        kind: ?Board.MessageKind = null,
        until_idle: ?bool = null,
    };

    fn wait(self: Server, arena: Allocator, joined_seq: u64, args: WaitArgs) !Reply {
        const seconds = args.timeout_seconds orelse 0;
        if (seconds > 30) return usage("Use timeout_seconds from 0 to 30. This connection is serial. Use CLI board wait in the background for longer waits.");
        const filter: Board.ReadFilter = .{ .for_peer = self.peer, .unread = true, .kind = args.kind };
        var out: Io.Writer.Allocating = .init(arena);
        if (args.reply_to == 0 or (args.reply_to == null and args.all_of != null))
            return usage("Use a positive reply_to for a reply wait. all_of requires reply_to.");
        const ask: collective.Ask = .{
            .reply_to = args.reply_to orelse 0,
            .self_name = self.peer,
            .kind = args.kind,
            .all_of = if (args.all_of) |raw| Board.recipientList(arena, raw) catch return usage("Use comma-separated peer names in all_of.") else null,
        };
        const state = self.state orelse "";
        var records: []const Board.BoardRecord = &.{};
        if (args.reply_to != null or args.until_idle == true) {
            const result = collective.wait(self.io, self.gpa, state, self.board, .{
                .ask = ask,
                .joined_seq = joined_seq,
                .filter = filter,
                .timeout = .fromSeconds(seconds),
                .until_idle = args.until_idle orelse false,
            }) catch |err| switch (err) {
                error.UnknownMessage => return usage("reply_to must name a message on this board."),
                error.SeatChanged => return usage("Your seat changed while waiting. Reconnect with your current seat."),
                else => return err,
            };
            const fold = try self.board.foldPeers(self.io, arena, self.gpa);
            const seat = self.interactive(fold) orelse return usage("Your seat changed. Reconnect.");
            if (seat.joined_seq != joined_seq) return usage("Your seat changed. Reconnect.");
            try out.writer.print("wait: {t}\n", .{result.end});
            if (args.reply_to) |seq| {
                const replies = (try collective.settle(arena, fold, ask, try collective.liveNow(self.io, arena, self.gpa, state, self.board, fold))).?;
                const Table = struct { reply_to: u64, replies: []const collective.Row };
                try agent.codec.Toon(Table).encode(&out.writer, .{ .reply_to = seq, .replies = replies.rows });
                try out.writer.writeByte('\n');
                var shown: std.ArrayList(Board.BoardRecord) = .empty;
                for (replies.replies) |item| {
                    if (replies.saved or !seat.hasSeen(item.seq)) try shown.append(arena, item);
                }
                try shown.appendSlice(arena, try collective.questionsFor(arena, fold, seat, seq, replies.kind));
                records = shown.items;
            } else if (result.end == .complete) records = (try self.board.read(self.io, arena, self.gpa, filter)).records;
        } else {
            const result = try self.board.wait(self.io, arena, self.gpa, .{
                .filter = filter,
                .timeout = .fromSeconds(seconds),
            }, null);
            if (result.timed_out) return .{
                .text = try std.fmt.allocPrint(arena, "wait: timed_out\nNo matching unread mail for {s}. Board head is seq {d}.", .{ self.peer, result.head_seq }),
            };
            try out.writer.writeAll("wait: complete\n");
            records = result.records;
        }

        // A serial stdio connection cannot observe cancellation while it
        // waits. A discarded result must never suppress subsequent delivery.
        const snapshot = try self.board.foldPeers(self.io, arena, self.gpa);
        const current = self.interactive(snapshot) orelse return usage("Your seat changed. Reconnect.");
        if (current.joined_seq != joined_seq) return usage("Your seat changed while waiting. Reconnect with your current seat.");
        for (records) |record| try Board.writeToolMessage(&out.writer, record, self.peer, snapshot);
        if (records.len != 0) try out.writer.writeAll("No mail acknowledged. Use board_read to read and acknowledge.\n");
        return .{ .text = out.written() };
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
        \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"board_wait","arguments":{"timeout_seconds":0}}}
        \\{"jsonrpc":"2.0","id":6,"method":"nope"}
        \\
    ;
    var reader: Io.Reader = .fixed(requests);
    var out: Io.Writer.Allocating = .init(a);
    const server: Server = .{ .io = io, .gpa = gpa, .board = board, .peer = "amy" };
    try server.serve(&reader, &out.writer);

    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out.written(), "\n"), '\n');
    try testing.expect(std.mem.indexOf(u8, lines.next().?, "\"protocolVersion\":\"2025-06-18\"") != null);
    const listed = lines.next().?;
    try testing.expect(std.mem.indexOf(u8, listed, "\"name\":\"board_read\"") != null);
    try testing.expect(std.mem.indexOf(u8, listed, "\"name\":\"board_wait\"") == null);
    try testing.expect(std.mem.indexOf(u8, listed, "\"name\":\"board_status\"") == null);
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
    try testing.expect(fold.peers[0].hasSeen(2));
    const last = fold.messages[fold.messages.len - 1];
    try testing.expectEqualStrings("amy", last.from);
    try testing.expectEqualStrings("bob", last.body.message.to.?);
    try testing.expectEqual(Board.MessageKind.handoff, last.body.message.kind);
}

test "interactive waits never consume mail, even if a client discards the response" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const board = try Board.Board.init(try tmp.dir.realPathFileAlloc(io, ".", a), "swarm");
    for ([_][]const u8{ "lead", "amy", "bob" }) |peer| {
        _ = try board.join(io, gpa, peer, .{ .workdir = "/" });
    }
    const lead: Server = .{ .io = io, .gpa = gpa, .board = board, .peer = "lead" };
    const amy: Server = .{ .io = io, .gpa = gpa, .board = board, .peer = "amy" };
    const post = try amy.call(a, try std.json.parseFromSliceLeaky(Value, a,
        \\{"name":"board_post","arguments":{"to":"bob","cc":"lead","text":"See the report."}}
    , .{}));
    try testing.expect(!post.failed);
    const log = try amy.call(a, try std.json.parseFromSliceLeaky(Value, a,
        \\{"name":"board_post","arguments":{"text":"@lead log only"}}
    , .{}));
    try testing.expect(!log.failed);
    _ = try board.post(io, gpa, "bob", .{ .to = "lead", .text = &@as([1500]u8, @splat('x')) ++ "final evidence" });
    const requests =
        \\{"jsonrpc":"2.0","id":1,"method":"tools/list"}
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"board_status"}}
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"board_wait","arguments":{"as":"bob","timeout_seconds":0}}}
        \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"board_wait","arguments":{"timeout_seconds":0}}}
        \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"board_wait","arguments":{"timeout_seconds":0}}}
        \\
    ;
    var reader: Io.Reader = .fixed(requests);
    var out: Io.Writer.Allocating = .init(a);
    try lead.serve(&reader, &out.writer);
    var lines = std.mem.tokenizeScalar(u8, out.written(), '\n');
    const listed = try std.json.parseFromSliceLeaky(Value, a, lines.next().?, .{});
    try testing.expectEqual(4, listed.object.get("result").?.object.get("tools").?.array.items.len);
    try testing.expect(std.mem.find(u8, lines.next().?, "you: lead") != null);
    try testing.expect(std.mem.find(u8, lines.next().?, "\"isError\":true") != null);
    const mail = lines.next().?;
    try testing.expect(std.mem.find(u8, mail, "See the report.") != null);
    try testing.expect(std.mem.find(u8, mail, "final evidence") != null);
    try testing.expect(std.mem.find(u8, mail, "log only") == null);
    const again = lines.next().?;
    try testing.expect(std.mem.find(u8, again, "final evidence") != null);
    try testing.expect(std.mem.find(u8, again, "No mail acknowledged") != null);
    const read = try lead.call(a, try std.json.parseFromSliceLeaky(Value, a,
        \\{"name":"board_read","arguments":{}}
    , .{}));
    try testing.expect(std.mem.find(u8, read.text, "final evidence") != null);
    const after = try lead.call(a, try std.json.parseFromSliceLeaky(Value, a,
        \\{"name":"board_wait","arguments":{}}
    , .{}));
    try testing.expect(std.mem.find(u8, after.text, "wait: timed_out") != null);
    const fold = try board.foldPeers(io, a, gpa);
    try testing.expectEqual(1, (try fold.unread(a, fold.seat("bob").?, false)).len);
}

test "interactive review checks preserve answers and interrupt on a threaded question" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const board = try Board.Board.init(try tmp.dir.realPathFileAlloc(io, ".", a), "reviews");
    const joined = try board.join(io, gpa, "lead", .{ .workdir = "/" });
    const server: Server = .{ .io = io, .gpa = gpa, .board = board, .peer = "lead" };
    const req = try board.post(io, gpa, "lead", .direct("amy,bob", null, .brief, null, "Review"));
    _ = try board.post(io, gpa, "amy", .direct("lead", null, .review, req, "Found a regression"));
    _ = try board.post(io, gpa, "bob", .direct("lead", null, .question, req, "Which file?"));
    const result = try server.wait(a, joined, .{ .reply_to = req, .kind = .review });
    try testing.expect(std.mem.find(u8, result.text, "wait: question") != null);
    try testing.expect(std.mem.find(u8, result.text, "Found a regression") != null);
    try testing.expect(std.mem.find(u8, result.text, "Which file?") != null);
    const fold = try board.foldPeers(io, a, gpa);
    try testing.expectEqual(2, (try fold.unread(a, fold.seat("lead").?, false)).len);
    try testing.expect((try server.wait(a, joined, .{ .timeout_seconds = 31 })).failed);
}
