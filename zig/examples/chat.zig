//! A read-only conversation in the current directory. Enter one prompt per line.
const std = @import("std");
const agent = @import("agent");

const Observer = struct {
    pub fn onEvent(_: Observer, event: agent.Event) !void {
        switch (event) {
            .session_bound => |e| std.debug.print("Thread {s}\n", .{e.native_id}),
            .tool_started => |e| std.debug.print("Running {s}\n", .{e.description orelse e.name}),
            .diagnostic => |e| std.debug.print("{s}\n", .{e.message}),
            else => {},
        }
    }
};

pub fn main(init: std.process.Init) !void {
    var args = try init.minimal.args.iterateAllocator(init.arena.allocator());
    defer args.deinit();
    _ = args.next();
    // Pi remembers the conversation in a file, which goes when the chat ends.
    var nonce: [8]u8 = undefined;
    init.io.random(&nonce);
    const pi_dir = try std.fmt.allocPrint(init.arena.allocator(), "{s}/agent-chat-{x}", .{ init.environ_map.get("TMPDIR") orelse "/tmp", &nonce });
    defer std.Io.Dir.cwd().deleteTree(init.io, pi_dir) catch {};
    var harness: agent.AgentHarness = .{ .codex_exec = .{} };
    if (args.next()) |provider| {
        if (std.mem.eql(u8, provider, "claude")) {
            harness = .{ .claude = .{} };
        } else if (std.mem.eql(u8, provider, "codex-app-server")) {
            harness = .{ .codex_app_server = .{} };
        } else if (std.mem.eql(u8, provider, "agy")) {
            harness = .{ .agy = .{} };
        } else if (std.mem.eql(u8, provider, "pi")) {
            harness = .{ .pi = .{
                .model = args.next() orelse init.environ_map.get("AGENT_PI_MODEL") orelse "diffusion/deepseek-4.1-flash",
                .router = .diffusion,
                .history_path = try std.fmt.allocPrint(init.arena.allocator(), "{s}/history.jsonl", .{pi_dir}),
                .environ_map = init.environ_map,
            } };
        } else return error.UnknownProvider;
        if (args.next() != null) return error.UnexpectedArgument;
    }
    var buf: [8192]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(init.io, &buf);
    while (true) {
        std.debug.print("> ", .{});
        const prompt = try input.interface.takeDelimiter('\n') orelse break;
        if (prompt.len == 0) break;
        const result = try harness.runTurn(init.io, init.gpa, .{
            .prompt = prompt,
            .access = .@"read-only",
            .idle_timeout = .fromSeconds(600),
        }, Observer{});
        defer result.deinit(init.gpa);
        std.debug.print("{s}\n", .{result.output});
        if (result.usage.turn) |t| std.debug.print("This turn used {d} uncached input and {d} visible output tokens.\n", .{ t.input, t.output });
    }
}
