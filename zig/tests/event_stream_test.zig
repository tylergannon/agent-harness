const std = @import("std");
const testing = std.testing;
const agent = @import("agent");
const codec = @import("codec");

const Event = agent.Event;
const NativeRef = agent.NativeRef;
const EventEnvelope = agent.EventEnvelope;
const EventStream = agent.EventStream;
const PushStatus = agent.event_stream.PushStatus;

fn makeTextEnvelope(gpa: std.mem.Allocator, idx: usize, payload_len: usize) !EventEnvelope {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const alloc = arena.allocator();

    const text = try alloc.alloc(u8, payload_len);
    @memset(text, @as(u8, 'a') + @as(u8, @intCast(idx % 26)));

    const id_str = try std.fmt.allocPrint(alloc, "item_{d}", .{idx});
    return EventEnvelope.init(gpa, arena.state, .{
        .text_delta = .{
            .text = text,
            .final = false,
            .native = .{ .provider = .codex, .kind = "item.updated", .id = id_str },
        },
    });
}

fn expectOptStrings(expected: ?[]const u8, actual: ?[]const u8) !void {
    if (expected) |e| {
        const a = actual orelse return error.TestExpectedEqual;
        try testing.expectEqualStrings(e, a);
    } else {
        try testing.expectEqual(@as(?[]const u8, null), actual);
    }
}

fn expectOptNativeRef(expected: ?NativeRef, actual: ?NativeRef) !void {
    if (expected) |e| {
        const a = actual orelse return error.TestExpectedEqual;
        try testing.expectEqual(e.provider, a.provider);
        try testing.expectEqualStrings(e.kind, a.kind);
        try expectOptStrings(e.id, a.id);
    } else {
        try testing.expectEqual(@as(?NativeRef, null), actual);
    }
}

fn expectEventEqual(expected: Event, actual: Event) !void {
    try testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
    switch (expected) {
        .session_bound => |e| {
            const a = actual.session_bound;
            try testing.expectEqualStrings(e.native_id, a.native_id);
            try expectOptNativeRef(e.native, a.native);
        },
        .step_started => |e| {
            const a = actual.step_started;
            try expectOptStrings(e.step_id, a.step_id);
            try expectOptNativeRef(e.native, a.native);
        },
        .step_ended => |e| {
            const a = actual.step_ended;
            try testing.expectEqual(e.status, a.status);
            try expectOptStrings(e.step_id, a.step_id);
            try expectOptStrings(e.reason, a.reason);
            try testing.expectEqual(e.tokens, a.tokens);
            try testing.expectEqual(e.cost_usd, a.cost_usd);
            try expectOptNativeRef(e.native, a.native);
        },
        .text_delta => |e| {
            const a = actual.text_delta;
            try testing.expectEqualStrings(e.text, a.text);
            try testing.expectEqual(e.final, a.final);
            try expectOptNativeRef(e.native, a.native);
        },
        .reasoning_delta => |e| {
            const a = actual.reasoning_delta;
            try testing.expectEqualStrings(e.text, a.text);
            try testing.expectEqual(e.final, a.final);
            try expectOptNativeRef(e.native, a.native);
        },
        .tool_started => |e| {
            const a = actual.tool_started;
            try expectOptStrings(e.call_id, a.call_id);
            try testing.expectEqualStrings(e.name, a.name);
            try expectOptStrings(e.input_json, a.input_json);
            try expectOptNativeRef(e.native, a.native);
        },
        .tool_progress => |e| {
            const a = actual.tool_progress;
            try expectOptStrings(e.call_id, a.call_id);
            try expectOptStrings(e.name, a.name);
            try testing.expectEqualStrings(e.detail, a.detail);
            try expectOptNativeRef(e.native, a.native);
        },
        .tool_finished => |e| {
            const a = actual.tool_finished;
            try expectOptStrings(e.call_id, a.call_id);
            try expectOptStrings(e.name, a.name);
            try testing.expectEqual(e.ok, a.ok);
            try expectOptStrings(e.output, a.output);
            try expectOptNativeRef(e.native, a.native);
        },
        .retry_scheduled => |e| {
            const a = actual.retry_scheduled;
            try testing.expectEqual(e.attempt, a.attempt);
            try testing.expectEqual(e.delay_ms, a.delay_ms);
            try testing.expectEqualStrings(e.reason, a.reason);
            try expectOptNativeRef(e.native, a.native);
        },
        .diagnostic => |e| {
            const a = actual.diagnostic;
            try testing.expectEqual(e.severity, a.severity);
            try testing.expectEqualStrings(e.message, a.message);
            try expectOptNativeRef(e.native, a.native);
        },
        .raw_native => |e| {
            const a = actual.raw_native;
            try testing.expectEqualStrings(e.kind, a.kind);
            try testing.expectEqualStrings(e.data_json, a.data_json);
            try expectOptNativeRef(e.native, a.native);
        },
    }
}

test "event_stream: canonical 11-variant Event round-trips every field with type discriminator first" {
    const gpa = testing.allocator;
    const C = codec.Codec(Event);
    var ws: C.Workspace = .{};

    const samples = [_]Event{
        .{ .session_bound = .{
            .native_id = "thread-1",
            .native = .{ .provider = .codex, .kind = "thread.started", .id = "thread-1" },
        } },
        .{ .step_started = .{
            .step_id = "step-1",
            .native = .{ .provider = .claude, .kind = "message_start", .id = "msg-1" },
        } },
        .{ .step_ended = .{
            .status = .completed,
            .step_id = "step-1",
            .reason = "end_turn",
            .tokens = .{ .input = 100, .output = 25, .reasoning = 5, .cache = .{ .read = 40, .write = 10 } },
            .cost_usd = 0.0125,
            .native = .{ .provider = .codex, .kind = "turn.completed", .id = "turn-1" },
        } },
        .{ .text_delta = .{
            .text = "hello world",
            .final = true,
            .native = .{ .provider = .agy, .kind = "text_delta", .id = "td-1" },
        } },
        .{ .reasoning_delta = .{
            .text = "thinking...",
            .final = false,
            .native = .{ .provider = .codex, .kind = "reasoning.delta", .id = null },
        } },
        .{ .tool_started = .{
            .call_id = "c1",
            .name = "bash",
            .input_json = "{\"cmd\":\"ls\"}",
            .native = .{ .provider = .codex, .kind = "item.started", .id = "item-1" },
        } },
        .{ .tool_progress = .{
            .call_id = "c1",
            .name = "bash",
            .detail = "running",
            .native = .{ .provider = .codex, .kind = "item.updated", .id = "item-1" },
        } },
        .{ .tool_finished = .{
            .call_id = "c1",
            .name = "bash",
            .ok = false,
            .output = "exit 1",
            .native = .{ .provider = .codex, .kind = "item.completed", .id = "item-1" },
        } },
        .{ .retry_scheduled = .{
            .attempt = 2,
            .delay_ms = 500,
            .reason = "rate_limit",
            .native = .{ .provider = .pi, .kind = "retry", .id = "r-2" },
        } },
        .{ .diagnostic = .{
            .severity = .warning,
            .message = "stderr note",
            .native = .{ .provider = .@"codex-app-server", .kind = "diag", .id = "d-1" },
        } },
        .{ .raw_native = .{
            .kind = "custom.ev",
            .data_json = "{\"type\":\"custom.ev\"}",
            .native = .{ .provider = .codex, .kind = "custom.ev", .id = "raw-1" },
        } },
    };

    try testing.expectEqual(@as(usize, 11), @typeInfo(Event).@"union".field_names.len);
    try testing.expectEqual(@as(usize, 11), samples.len);

    for (samples) |ev| {
        var out = std.Io.Writer.Allocating.init(gpa);
        defer out.deinit();
        try C.encode(&out.writer, ev);

        // Verify `"type":"<tag>"` is the very first JSON key.
        var expected_prefix_buf: [64]u8 = undefined;
        const expected_prefix = try std.fmt.bufPrint(&expected_prefix_buf, "{{\"type\":\"{s}\"", .{@tagName(ev)});
        try testing.expect(std.mem.startsWith(u8, out.written(), expected_prefix));

        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const decoded = try C.decodeWithWorkspace(arena.allocator(), &ws, out.written(), null);
        try expectEventEqual(ev, decoded);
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

    var saw_closed = std.atomic.Value(bool).init(false);

    const Producer = struct {
        fn run(s: *EventStream, prod_io: std.Io, saw_closed_flag: *std.atomic.Value(bool)) void {
            defer s.close(prod_io);
            for (0..100) |i| {
                const env = makeTextEnvelope(s.allocator(), i, 128) catch {
                    s.recordDrop();
                    continue;
                };
                if (s.pushStatus(prod_io, env) == .dropped_closed) {
                    saw_closed_flag.store(true, .release);
                    return;
                }
            }
        }
    };

    var fut = try io.concurrent(Producer.run, .{ &stream, io, &saw_closed });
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
    try testing.expect(saw_closed.load(.acquire));
    try testing.expect(stream.droppedCount() >= 1);
}

test "event_stream: mid-turn Group.cancel unblocks blocked pushStatus, calls recancel, and leaks zero bytes" {
    const io = testing.io;
    var dbg: std.heap.DebugAllocator(.{}) = .{};
    defer std.debug.assert(dbg.deinit() == .ok);
    const gpa = dbg.allocator();

    var ring: [2]EventEnvelope = undefined;
    var stream = EventStream.init(gpa, &ring);
    defer stream.deinit(io);

    var filled_ring: std.Io.Event = .unset;
    var producer_observed_canceled_status = std.atomic.Value(bool).init(false);
    var producer_observed_recancel = std.atomic.Value(bool).init(false);

    const Producer = struct {
        fn run(
            s: *EventStream,
            prod_io: std.Io,
            filled: *std.Io.Event,
            observed_status: *std.atomic.Value(bool),
            observed_recancel: *std.atomic.Value(bool),
        ) void {
            for (0..10) |i| {
                const env = makeTextEnvelope(s.allocator(), i, 64) catch {
                    s.recordDrop();
                    continue;
                };
                if (i == 2) filled.set(prod_io);
                const status = s.pushStatus(prod_io, env);
                if (status == .dropped_canceled) {
                    observed_status.store(true, .release);
                }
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
    try group.concurrent(io, Producer.run, .{
        &stream,
        io,
        &filled_ring,
        &producer_observed_canceled_status,
        &producer_observed_recancel,
    });

    // Deterministic wait until producer has filled the 2-slot ring and is entering push(i == 2).
    try filled_ring.wait(io);

    // Cancel producer while blocked in putOne (or entering putOne).
    group.cancel(io);

    try testing.expect(producer_observed_canceled_status.load(.acquire));
    try testing.expect(producer_observed_recancel.load(.acquire));
    try testing.expect(stream.droppedCount() >= 1);
    // `defer stream.deinit(io)` drains and frees the 2 buffered envelopes with zero leaks!
}

test "event_stream: tryPush handles open, full, closed, and waiting-consumer handoff with zero leaks" {
    const io = testing.io;
    var dbg: std.heap.DebugAllocator(.{}) = .{};
    defer std.debug.assert(dbg.deinit() == .ok);
    const gpa = dbg.allocator();

    var ring: [2]EventEnvelope = undefined;
    var stream = EventStream.init(gpa, &ring);
    defer stream.deinit(io);

    // Empty stream: tryNext returns null without blocking.
    try testing.expect(stream.tryNext(io) == null);

    // Open with space: two envelopes succeed.
    try testing.expectEqual(PushStatus.pushed, stream.tryPush(io, try makeTextEnvelope(gpa, 0, 32)));
    try testing.expectEqual(PushStatus.pushed, stream.tryPush(io, try makeTextEnvelope(gpa, 1, 32)));
    try testing.expectEqual(@as(u64, 0), stream.droppedCount());

    // Ring is full: tryPush returns .dropped_full immediately, frees envelope, bumps dropped.
    try testing.expectEqual(PushStatus.dropped_full, stream.tryPush(io, try makeTextEnvelope(gpa, 2, 32)));
    try testing.expectEqual(@as(u64, 1), stream.droppedCount());

    // Drain both buffered items via tryNext in FIFO order.
    {
        var e0 = stream.tryNext(io) orelse return error.TestExpectedEqual;
        defer e0.deinit(gpa);
        try testing.expectEqual(@as(u8, 'a'), e0.event.text_delta.text[0]);
    }
    {
        var e1 = stream.tryNext(io) orelse return error.TestExpectedEqual;
        defer e1.deinit(gpa);
        try testing.expectEqual(@as(u8, 'b'), e1.event.text_delta.text[0]);
    }
    try testing.expect(stream.tryNext(io) == null);

    // Closed stream (even with empty buffer): tryPush and pushStatus both return .dropped_closed.
    stream.close(io);
    try testing.expectEqual(PushStatus.dropped_closed, stream.tryPush(io, try makeTextEnvelope(gpa, 3, 32)));
    try testing.expectEqual(PushStatus.dropped_closed, stream.pushStatus(io, try makeTextEnvelope(gpa, 4, 32)));
    try testing.expectEqual(@as(u64, 3), stream.droppedCount());
    try testing.expect(stream.tryNext(io) == null);
}

test "event_stream: tryNext drains already-buffered envelopes even after io is canceled" {
    const io = testing.io;
    var dbg: std.heap.DebugAllocator(.{}) = .{};
    defer std.debug.assert(dbg.deinit() == .ok);
    const gpa = dbg.allocator();

    var ring: [4]EventEnvelope = undefined;
    var stream = EventStream.init(gpa, &ring);
    defer stream.deinit(io);

    for (0..3) |i| {
        try testing.expectEqual(PushStatus.pushed, stream.tryPush(io, try makeTextEnvelope(gpa, i, 48)));
    }

    var worker_ready: std.Io.Event = .unset;
    var cancel_gate: std.Io.Event = .unset;
    var still_canceled_after_drain = std.atomic.Value(bool).init(false);
    var empty_next_saw_canceled = std.atomic.Value(bool).init(false);
    var drained_count = std.atomic.Value(usize).init(0);
    var drained_order_ok = std.atomic.Value(bool).init(true);

    const Consumer = struct {
        fn run(
            s: *EventStream,
            task_io: std.Io,
            ready: *std.Io.Event,
            gate: *std.Io.Event,
            still_canceled: *std.atomic.Value(bool),
            empty_next_canceled: *std.atomic.Value(bool),
            count_out: *std.atomic.Value(usize),
            order_ok: *std.atomic.Value(bool),
        ) void {
            ready.set(task_io);
            // Block until canceled by group.cancel(io).
            gate.wait(task_io) catch |err| switch (err) {
                error.Canceled => {
                    // Re-arm cancellation so `task_io` is actively canceled throughout tryNext.
                    task_io.recancel();

                    // Drain all buffered envelopes non-blockingly despite active cancellation.
                    var n: usize = 0;
                    while (s.tryNext(task_io)) |env_val| {
                        var env = env_val;
                        defer env.deinit(s.allocator());
                        const expected_ch: u8 = 'a' + @as(u8, @intCast(n % 26));
                        if (env.event.text_delta.text[0] != expected_ch) {
                            order_ok.store(false, .release);
                        }
                        n += 1;
                    }
                    count_out.store(n, .release);

                    // tryNext must not consume pending cancellation.
                    if (task_io.checkCancel()) |_| {} else |cancel_err| switch (cancel_err) {
                        error.Canceled => {
                            still_canceled.store(true, .release);
                            task_io.recancel();
                        },
                    }

                    // On the now-empty stream, blocking `next` observes error.Canceled.
                    if (s.next(task_io)) |env_val| {
                        var env = env_val;
                        env.deinit(s.allocator());
                    } else |next_err| switch (next_err) {
                        error.Canceled => empty_next_canceled.store(true, .release),
                        error.Closed => {},
                    }
                },
            };
        }
    };

    var group: std.Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, Consumer.run, .{
        &stream,
        io,
        &worker_ready,
        &cancel_gate,
        &still_canceled_after_drain,
        &empty_next_saw_canceled,
        &drained_count,
        &drained_order_ok,
    });

    try worker_ready.wait(io);
    group.cancel(io);

    try testing.expectEqual(@as(usize, 3), drained_count.load(.acquire));
    try testing.expect(drained_order_ok.load(.acquire));
    try testing.expect(still_canceled_after_drain.load(.acquire));
    try testing.expect(empty_next_saw_canceled.load(.acquire));
    try testing.expect(stream.tryNext(io) == null);
}

test "event_stream: two distinct allocators preserve strict EventEnvelope ownership and Debug/ReleaseSafe owner guards" {
    const io = testing.io;
    var dbg_a: std.heap.DebugAllocator(.{}) = .{};
    defer std.debug.assert(dbg_a.deinit() == .ok);
    const gpa_a = dbg_a.allocator();

    var dbg_b: std.heap.DebugAllocator(.{}) = .{};
    defer std.debug.assert(dbg_b.deinit() == .ok);
    const gpa_b = dbg_b.allocator();

    var ring_a: [4]EventEnvelope = undefined;
    var stream_a = EventStream.init(gpa_a, &ring_a);
    defer stream_a.deinit(io);

    var ring_b: [4]EventEnvelope = undefined;
    var stream_b = EventStream.init(gpa_b, &ring_b);
    defer stream_b.deinit(io);

    // Envelope built with stream_a's helpers carries gpa_a identity.
    {
        var arena_a = stream_a.initArena();
        errdefer arena_a.deinit();
        const txt = try arena_a.allocator().dupe(u8, "from-a");
        const env_a = stream_a.createEnvelope(arena_a.state, .{
            .text_delta = .{ .text = txt, .final = true },
        });
        if (comptime agent.event_stream.check_allocator_owner) {
            try testing.expect(env_a.matchesOwner(gpa_a));
            try testing.expect(!env_a.matchesOwner(gpa_b));
        }
        try testing.expectEqual(PushStatus.pushed, stream_a.tryPush(io, env_a));
    }

    // Legacy untagged EventEnvelope struct literal gets stamped with stream_b's gpa_b on push.
    {
        var arena_b = std.heap.ArenaAllocator.init(gpa_b);
        errdefer arena_b.deinit();
        const txt = try arena_b.allocator().dupe(u8, "from-b");
        const env_b: EventEnvelope = .{
            .arena = arena_b.state,
            .event = .{ .text_delta = .{ .text = txt, .final = false } },
        };
        try testing.expectEqual(PushStatus.pushed, stream_b.tryPush(io, env_b));
    }

    var got_a = stream_a.tryNext(io) orelse return error.TestExpectedEqual;
    defer got_a.deinit(gpa_a);
    try testing.expectEqualStrings("from-a", got_a.event.text_delta.text);
    if (comptime agent.event_stream.check_allocator_owner) {
        try testing.expect(got_a.matchesOwner(gpa_a));
        try testing.expect(!got_a.matchesOwner(gpa_b));
    }

    var got_b = stream_b.tryNext(io) orelse return error.TestExpectedEqual;
    defer got_b.deinit(gpa_b);
    try testing.expectEqualStrings("from-b", got_b.event.text_delta.text);
    if (comptime agent.event_stream.check_allocator_owner) {
        try testing.expect(got_b.matchesOwner(gpa_b));
        try testing.expect(!got_b.matchesOwner(gpa_a));
    }

    // Verify stateless global allocators (smp_allocator) also work cleanly under Debug/ReleaseSafe.
    var ring_smp: [2]EventEnvelope = undefined;
    var stream_smp = EventStream.init(std.heap.smp_allocator, &ring_smp);
    defer stream_smp.deinit(io);
    {
        var arena_smp = stream_smp.initArena();
        errdefer arena_smp.deinit();
        const txt = try arena_smp.allocator().dupe(u8, "from-smp");
        const env_smp = stream_smp.createEnvelope(arena_smp.state, .{
            .text_delta = .{ .text = txt, .final = true },
        });
        if (comptime agent.event_stream.check_allocator_owner) {
            try testing.expect(env_smp.matchesOwner(std.heap.smp_allocator));
            try testing.expect(!env_smp.matchesOwner(gpa_a));
        }
        try testing.expectEqual(PushStatus.pushed, stream_smp.tryPush(io, env_smp));
    }
    var got_smp = stream_smp.tryNext(io) orelse return error.TestExpectedEqual;
    defer got_smp.deinit(std.heap.smp_allocator);
    try testing.expectEqualStrings("from-smp", got_smp.event.text_delta.text);
}

test "types: tightened isValidNativeId, Term, sanitizeBoundUtf8, mergeUsage, and clone OOM safety" {
    const types = agent.types;

    // 1. Tightened isValidNativeId rules
    try testing.expect(types.isValidNativeId("01950000-0000-7000-8000-000000000001"));
    try testing.expect(types.isValidNativeId("claude_session.123:abc"));
    var max_id_buf: [types.max_native_id_bytes]u8 = undefined;
    @memset(&max_id_buf, 'a');
    var over_id_buf: [types.max_native_id_bytes + 1]u8 = undefined;
    @memset(&over_id_buf, 'a');
    try testing.expect(types.isValidNativeId(&max_id_buf));
    try testing.expect(!types.isValidNativeId(""));
    try testing.expect(!types.isValidNativeId(&over_id_buf));
    try testing.expect(!types.isValidNativeId("   "));
    try testing.expect(!types.isValidNativeId("bad\x00id"));
    try testing.expect(!types.isValidNativeId("bad\nid"));
    try testing.expect(!types.isValidNativeId("bad\tid"));
    try testing.expect(!types.isValidNativeId("bad\x7fid"));
    try testing.expect(!types.isValidNativeId("bad/id"));
    try testing.expect(!types.isValidNativeId("bad\\id"));
    try testing.expect(!types.isValidNativeId(".."));
    try testing.expect(!types.isValidNativeId("foo..bar"));
    try testing.expect(!types.isValidNativeId(&[_]u8{ 0xff, 0xfe }));

    // 2. Term
    const zero_exit: types.Term = .{ .exited = 0 };
    const nonzero_exit: types.Term = .{ .exited = 2 };
    const sig_term: types.Term = .{ .signal = 15 };
    const unk_term: types.Term = .{ .unknown = 99 };
    try testing.expect(zero_exit.isZeroExit());
    try testing.expect(!nonzero_exit.isZeroExit());
    try testing.expect(!sig_term.isZeroExit());
    try testing.expect(!unk_term.isZeroExit());

    // 3. sanitizeBoundUtf8
    const gpa = testing.allocator;
    {
        const sanitized = try types.sanitizeBoundUtf8(gpa, "hi\xffworld", 32);
        defer gpa.free(sanitized);
        try testing.expectEqualStrings("hi\u{FFFD}world", sanitized);
    }
    {
        const bounded = try types.sanitizeBoundUtf8(gpa, "abcdefghij", 7);
        defer gpa.free(bounded);
        try testing.expectEqualStrings("abcd...", bounded);
    }

    // 4. mergeUsage + Usage.merge + GPA OOM safety on Continuation.clone and Usage.clone
    const usage_a: types.Usage = .{ .models = .{ .entries = &.{
        .{ .key = "gpt-5", .value = .{ .tokens = .{ .input = 10, .output = 2 }, .cost_usd = 0.05 } },
    } } };
    const usage_b: types.Usage = .{ .models = .{ .entries = &.{
        .{ .key = "gpt-5", .value = .{ .tokens = .{ .input = 5, .output = 3 }, .cost_usd = 0.02 } },
        .{ .key = "claude-4", .value = .{ .tokens = .{ .input = 20, .output = 4 }, .cost_usd = null } },
    } } };
    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const merged = try usage_a.merge(arena.allocator(), usage_b);
        try testing.expectEqual(@as(usize, 2), merged.models.len());
        const m_gpt = merged.models.get("gpt-5").?;
        try testing.expectEqual(@as(u64, 15), m_gpt.tokens.input);
        try testing.expectEqual(@as(u64, 5), m_gpt.tokens.output);
        try testing.expectApproxEqAbs(@as(f64, 0.07), m_gpt.cost_usd.?, 1e-9);
        try testing.expectEqual(@as(u64, 20), merged.models.get("claude-4").?.tokens.input);
    }

    // Exhaustive mid-clone OOM checks via FailingAllocator on GPA (must leak 0 bytes).
    const cont: types.Continuation = .{ .codex_exec = .{
        .codex_home = "/tmp/codex-home",
        .thread_id = "01950000-0000-7000-8000-000000000001",
        .rollout_relpath = "sessions/2026/rollout.jsonl",
    } };
    for (0..3) |fail_idx| {
        var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = fail_idx });
        try testing.expectError(error.OutOfMemory, cont.clone(failing.allocator()));
    }
    for (0..3) |fail_idx| {
        var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = fail_idx });
        try testing.expectError(error.OutOfMemory, usage_b.clone(failing.allocator()));
    }
    for (0..4) |fail_idx| {
        var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = fail_idx });
        try testing.expectError(error.OutOfMemory, types.mergeUsage(failing.allocator(), usage_a, usage_b));
    }

    // 5. Pure-data checkCodexNativeArgs
    try types.checkCodexNativeArgs(&.{ "--search", "-c", "foo=bar" }, gpa, null);
    var err_msg: []const u8 = "";
    defer if (err_msg.len > 0) gpa.free(err_msg);
    try testing.expectError(
        error.ForbiddenHarnessArg,
        types.checkCodexNativeArgs(&.{"-mfoo"}, gpa, &err_msg),
    );
    try testing.expect(err_msg.len > 0);
}
