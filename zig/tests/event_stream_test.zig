const std = @import("std");
const testing = std.testing;
const agent = @import("agent");
const codec = @import("codec");

const Event = agent.Event;
const EventEnvelope = agent.EventEnvelope;
const EventStream = agent.EventStream;

fn makeTextEnvelope(gpa: std.mem.Allocator, idx: usize, payload_len: usize) !EventEnvelope {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const alloc = arena.allocator();

    const text = try alloc.alloc(u8, payload_len);
    @memset(text, @as(u8, 'a') + @as(u8, @intCast(idx % 26)));

    const id_str = try std.fmt.allocPrint(alloc, "item_{d}", .{idx});
    return .{
        .arena = arena.state,
        .event = .{ .text_delta = .{
            .text = text,
            .final = false,
            .native = .{ .provider = .codex, .kind = "item.updated", .id = id_str },
        } },
    };
}

test "event_stream: canonical 11-variant Event round-trips through Codec(Event)" {
    const gpa = testing.allocator;
    const C = codec.Codec(Event);
    var ws: C.Workspace = .{};

    const samples = [_]Event{
        .{ .session_bound = .{ .native_id = "thread-1", .native = .{ .provider = .codex, .kind = "thread.started", .id = "thread-1" } } },
        .{ .step_started = .{ .step_id = "step-1" } },
        .{ .step_ended = .{
            .status = .completed,
            .step_id = "step-1",
            .tokens = .{ .input = 100, .output = 25, .reasoning = 5, .cache = .{ .read = 40, .write = 10 } },
            .cost_usd = 0.0125,
        } },
        .{ .text_delta = .{ .text = "hello", .final = true } },
        .{ .reasoning_delta = .{ .text = "thinking...", .final = false } },
        .{ .tool_started = .{ .call_id = "c1", .name = "bash", .input_json = "{\"cmd\":\"ls\"}" } },
        .{ .tool_progress = .{ .call_id = "c1", .name = "bash", .detail = "running" } },
        .{ .tool_finished = .{ .call_id = "c1", .name = "bash", .ok = true, .output = "ok" } },
        .{ .retry_scheduled = .{ .attempt = 2, .delay_ms = 500, .reason = "rate_limit" } },
        .{ .diagnostic = .{ .severity = .warning, .message = "stderr note" } },
        .{ .raw_native = .{ .kind = "custom.ev", .data_json = "{\"type\":\"custom.ev\"}" } },
    };

    try testing.expectEqual(@as(usize, 11), @typeInfo(Event).@"union".field_names.len);

    for (samples) |ev| {
        var out = std.Io.Writer.Allocating.init(gpa);
        defer out.deinit();
        try C.encode(&out.writer, ev);

        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const decoded = try C.decodeWithWorkspace(arena.allocator(), &ws, out.written(), null);
        try testing.expectEqual(std.meta.activeTag(ev), std.meta.activeTag(decoded));
    }
}

test "event_stream: normal drain and full-ring backpressure deliver every event with zero drops and zero leaks" {
    const io = testing.io;
    var dbg: std.heap.DebugAllocator(.{}) = .{};
    defer std.debug.assert(dbg.deinit() == .ok);
    const gpa = dbg.allocator();

    // Small 4-slot ring with 128 events forces heavy polite-blocking backpressure.
    var ring: [4]EventEnvelope = undefined;
    var stream = EventStream.init(gpa, &ring);
    defer stream.deinit(io);

    const total: usize = 128;

    const Producer = struct {
        fn run(s: *EventStream, prod_io: std.Io, count: usize) void {
            defer s.close(prod_io);
            for (0..count) |i| {
                const env = makeTextEnvelope(s.allocator(), i, 256) catch {
                    s.recordDrop();
                    continue;
                };
                s.push(prod_io, env);
            }
        }
    };

    var fut = try io.concurrent(Producer.run, .{ &stream, io, total });
    defer fut.await(io);
    defer stream.close(io);

    var received: usize = 0;
    while (stream.next(io)) |env_val| {
        var env = env_val;
        defer env.deinit(gpa);
        try testing.expectEqual(std.meta.Tag(Event).text_delta, std.meta.activeTag(env.event));
        try testing.expectEqual(@as(usize, 256), env.event.text_delta.text.len);
        const expected_ch: u8 = 'a' + @as(u8, @intCast(received % 26));
        try testing.expectEqual(expected_ch, env.event.text_delta.text[0]);
        received += 1;
    } else |err| switch (err) {
        error.Closed => {},
        error.Canceled => return err,
    }

    try testing.expectEqual(total, received);
    try testing.expectEqual(@as(u64, 0), stream.droppedCount());
}

test "event_stream: early consumer break closes stream, unblocks producer, and leaks zero bytes" {
    const io = testing.io;
    var dbg: std.heap.DebugAllocator(.{}) = .{};
    defer std.debug.assert(dbg.deinit() == .ok);
    const gpa = dbg.allocator();

    var ring: [4]EventEnvelope = undefined;
    var stream = EventStream.init(gpa, &ring);
    defer stream.deinit(io);

    const Producer = struct {
        fn run(s: *EventStream, prod_io: std.Io) void {
            defer s.close(prod_io);
            for (0..100) |i| {
                const env = makeTextEnvelope(s.allocator(), i, 128) catch {
                    s.recordDrop();
                    continue;
                };
                s.push(prod_io, env);
            }
        }
    };

    var fut = try io.concurrent(Producer.run, .{ &stream, io });
    defer fut.await(io);

    {
        defer stream.close(io);
        var seen: usize = 0;
        while (stream.next(io)) |env_val| {
            var env = env_val;
            env.deinit(gpa);
            seen += 1;
            if (seen == 5) break; // Early consumer break!
        } else |_| {}
        try testing.expectEqual(@as(usize, 5), seen);
    }

    // Producer unblocks immediately on closed stream; remaining unread + dropped envelopes freed cleanly.
    fut.await(io);
    try testing.expect(stream.droppedCount() > 0);
}

test "event_stream: mid-turn Group.cancel unblocks blocked producer, calls recancel, and leaks zero bytes" {
    const io = testing.io;
    var dbg: std.heap.DebugAllocator(.{}) = .{};
    defer std.debug.assert(dbg.deinit() == .ok);
    const gpa = dbg.allocator();

    var ring: [2]EventEnvelope = undefined;
    var stream = EventStream.init(gpa, &ring);
    defer stream.deinit(io);

    var producer_observed_recancel = std.atomic.Value(bool).init(false);
    var filled_ring = std.atomic.Value(bool).init(false);

    const Producer = struct {
        fn run(
            s: *EventStream,
            prod_io: std.Io,
            filled: *std.atomic.Value(bool),
            observed_recancel: *std.atomic.Value(bool),
        ) void {
            for (0..10) |i| {
                const env = makeTextEnvelope(s.allocator(), i, 64) catch {
                    s.recordDrop();
                    continue;
                };
                if (i == 2) filled.store(true, .release);
                s.push(prod_io, env);
                prod_io.checkCancel() catch {
                    observed_recancel.store(true, .release);
                    return;
                };
            }
        }
    };

    var group: std.Io.Group = .init;
    defer group.cancel(io);
    defer stream.close(io);
    try group.concurrent(io, Producer.run, .{ &stream, io, &filled_ring, &producer_observed_recancel });

    // Wait until producer has filled the 2-slot ring and is blocked inside push(i == 2).
    while (!filled_ring.load(.acquire)) {
        try io.sleep(.fromMilliseconds(2), .awake);
    }
    try io.sleep(.fromMilliseconds(10), .awake);

    // Cancel producer while blocked in putOne!
    group.cancel(io);

    try testing.expect(producer_observed_recancel.load(.acquire));
    try testing.expect(stream.droppedCount() >= 1);
    // `defer stream.deinit(io)` drains and frees the 2 buffered envelopes with zero leaks!
}
