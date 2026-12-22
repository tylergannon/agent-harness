//! A single prompt on stdin, JSONL on stdout, and line diagnostics on stderr.
//! The provider can emit any number of borrowed events per line.
const std = @import("std");
const agent = @import("root.zig");
const Io = std.Io;

pub fn run(
    io: Io,
    gpa: std.mem.Allocator,
    options: std.process.SpawnOptions,
    turn: agent.Turn,
    stream: anytype,
    sink: anytype,
) !std.process.Child.Term {
    var spawn = options;
    spawn.stdin = .pipe;
    spawn.stdout = .pipe;
    spawn.stderr = .pipe;
    var child = std.process.spawn(io, spawn) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        // No child received stdin. Preserve the OS diagnostic and distinguish
        // this from the same I/O errors after delivery has begun.
        const message = try std.fmt.allocPrint(gpa, "Could not start {s} ({s}). Check that the provider CLI is installed and available on PATH.", .{ spawn.argv[0], @errorName(err) });
        defer gpa.free(message);
        try sink.onEvent(agent.Event{ .diagnostic = .{ .message = message, .failure = true } });
        return error.ProviderLaunchFailed;
    };
    defer child.kill(io);
    try child.stdin.?.writeStreamingAll(io, turn.prompt);
    child.stdin.?.close(io);
    child.stdin = null;

    var storage: Io.File.MultiReader.Buffer(2) = undefined;
    var pipes: Io.File.MultiReader = undefined;
    pipes.init(gpa, io, storage.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer pipes.deinit();
    const out = pipes.reader(0);
    const err = pipes.reader(1);
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const timeout: Io.Timeout = if (turn.idle_timeout) |d| .{ .duration = .{ .raw = d, .clock = .awake } } else .none;
    while (pipes.fill(4096, timeout)) |_| {
        while (std.mem.findScalar(u8, err.buffered(), '\n')) |end| {
            try sink.onEvent(agent.Event{ .diagnostic = .{ .message = err.buffered()[0..end] } });
            err.toss(end + 1);
        }
        while (std.mem.findScalar(u8, out.buffered(), '\n')) |end| {
            const line = out.buffered()[0..end];
            try stream.onLine(gpa, scratch.allocator(), line, sink);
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
    return child.wait(io);
}
