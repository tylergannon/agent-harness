//! Portable POSIX process supervision built on `os.ProcessGroup` + native `std.Io`.
//!
//! Spawns child processes via `os.ProcessGroup.ChildGroup.spawn` (Linux zero-libc syscalls
//! and macOS libSystem ABI) with blocking `O_CLOEXEC` pipes, then runs concurrent `std.Io`
//! tasks for stdin writing, stdout line framing / tail capture, stderr tail capture,
//! non-reaping leader wait (`waitExit`), and an event-driven inactivity/deadline watchdog.
//!
//! Guarantees:
//! - Instant cooperative `std.Io` cancellation (no 50 ms poll loop).
//! - Inactivity supervision (`idle_timeout_ms`): resets on every non-empty stdout or stderr
//!   chunk so active long-running agents are never guillotined.
//! - PID-reuse-safe process-group teardown (`WNOWAIT` reserves `pid`/`pgid` through
//!   graceful signal -> bounded grace -> unconditional `SIGKILL` to `-pgid` -> single reap).
//! - Bounded post-exit pipe drain (`post_exit_drain_ms`): cancels blocked `readStreaming`
//!   tasks cleanly if a surviving grandchild keeps stdout/stderr open.
//! - Guaranteed cleanup via LIFO `defer`s: zero zombies, zero FD leaks, zero memory leaks.

const std = @import("std");
const types = @import("../types.zig");
const os = @import("../os.zig");

pub const DEFAULT_PATH: []const u8 = os.DEFAULT_PATH;
pub const MAX_EVENT_BYTES: usize = 32 * 1024 * 1024;
pub const MAX_DIAGNOSTIC_BYTES: usize = 16 * 1024;
pub const LINE_BUF_SHRINK_THRESHOLD: usize = 256 * 1024;
pub const LINE_BUF_TARGET_CAPACITY: usize = 64 * 1024;
pub const DEFAULT_INTERRUPT_GRACE_MS: u64 = 5_000;
pub const DEFAULT_POST_EXIT_DRAIN_MS: u64 = 5_000;
pub const DEFAULT_CANCELED_DRAIN_MS: u64 = 100;

pub const Signal = os.ProcessGroup.Signal;
pub const Term = types.Term;
pub const SpawnStage = os.ProcessGroup.SpawnStage;
pub const SpawnFailure = os.ProcessGroup.SpawnFailure;

pub const StopReason = enum {
    /// Child leader exited without abort/cancel/timeout (check `term` for exit code/signal).
    exited,
    /// Canceled cooperatively via `std.Io` cancellation or early line-sink stop.
    canceled,
    /// Explicit overall monotonic deadline expired.
    timeout,
    /// No stdout or stderr activity for `idle_timeout_ms`.
    idle_timeout,
    /// Line sink returned `error.ProtocolError`.
    protocol_error,
    /// A stdout line exceeded `max_event_bytes`.
    stdout_line_too_long,
};

pub const LineError = error{
    ProtocolError,
    OutOfMemory,
};

pub const RunError = error{
    InvalidArg,
    SpawnFailed,
    OutOfMemory,
    SystemResources,
    Unexpected,
};

/// Optional fault-injection hooks for deterministic post-fork / pre-exec transport tests.
/// Leave `null` in production.
pub const FaultHooks = struct {
    fail_after_fork: bool = false,
    fail_before_exec_errno: ?u32 = null,
    fail_poll_after_exec: bool = false,
};

pub const RunOptions = struct {
    argv: []const []const u8,
    cwd: ?[]const u8 = null,
    environ_map: ?*const std.process.Environ.Map = null,
    environ: std.process.Environ = .empty,
    /// Parent `PATH` used ONLY to resolve `argv[0]` when `argv[0]` contains no `'/'`.
    parent_path: ?[]const u8 = null,
    stdin_data: []const u8 = &.{},
    max_event_bytes: usize = MAX_EVENT_BYTES,
    max_stdout_capture_bytes: usize = MAX_DIAGNOSTIC_BYTES,
    max_diagnostic_bytes: usize = MAX_DIAGNOSTIC_BYTES,
    /// Inactivity timeout in milliseconds with zero stdout/stderr bytes (`null` = unlimited).
    idle_timeout_ms: ?u64 = null,
    /// Explicit absolute monotonic (`.awake`) hard deadline (used by short non-turn ops).
    deadline: ?std.Io.Timestamp = null,
    /// Explicit relative hard timeout in milliseconds (used by short non-turn ops).
    timeout_ms: ?u64 = null,
    graceful_signal: Signal = .term,
    interrupt_grace_ms: u64 = DEFAULT_INTERRUPT_GRACE_MS,
    post_exit_drain_ms: u64 = DEFAULT_POST_EXIT_DRAIN_MS,
    canceled_drain_ms: u64 = DEFAULT_CANCELED_DRAIN_MS,
    spawn_failure: ?*SpawnFailure = null,
    dispatched: ?*bool = null,
    faults: ?*const FaultHooks = null,
};

pub const RunResult = struct {
    exec_confirmed: bool,
    stop_reason: StopReason,
    term: Term,
    stdout: []u8 = &.{},
    stdout_truncated: bool = false,
    has_partial_stdout_line: bool = false,
    stderr: []u8 = &.{},
    stderr_truncated: bool = false,
    post_exit_drain_timed_out: bool = false,

    pub fn deinit(self: *RunResult, gpa: std.mem.Allocator) void {
        if (self.stdout.len > 0) gpa.free(self.stdout);
        if (self.stderr.len > 0) gpa.free(self.stderr);
        self.* = undefined;
    }
};

/// Convert a relative millisecond duration from `now` into an absolute `.awake` deadline.
pub fn deadlineFromMs(now: std.Io.Timestamp, ms: u64) std.Io.Timestamp {
    return now.addDuration(.{ .nanoseconds = @as(i96, ms) * std.time.ns_per_ms });
}

fn earlierDeadline(a: ?std.Io.Timestamp, b: ?std.Io.Timestamp) ?std.Io.Timestamp {
    if (a == null) return b;
    if (b == null) return a;
    return if (a.?.nanoseconds <= b.?.nanoseconds) a else b;
}

/// Combine an optional absolute `.awake` deadline and an optional relative millisecond
/// timeout into a single effective absolute `.awake` deadline (the earlier of the two).
pub fn computeDeadline(
    io: std.Io,
    deadline: ?std.Io.Timestamp,
    timeout_ms: ?u64,
) ?std.Io.Timestamp {
    const rel_deadline: ?std.Io.Timestamp = if (timeout_ms) |ms|
        deadlineFromMs(std.Io.Clock.awake.now(io), ms)
    else
        null;
    return earlierDeadline(deadline, rel_deadline);
}

fn elapsedNs(start: std.Io.Timestamp, now: std.Io.Timestamp) i64 {
    const diff = now.nanoseconds - start.nanoseconds;
    if (diff <= 0) return 0;
    return @intCast(@min(diff, std.math.maxInt(i64)));
}

fn msToIdleNs(ms: u64) i64 {
    const clamped: i64 = @intCast(@min(ms, std.math.maxInt(i64)));
    return std.math.mul(i64, clamped, std.time.ns_per_ms) catch std.math.maxInt(i64);
}

fn isNoopSink(comptime S: type) bool {
    return S == void or S == @TypeOf(.{});
}

fn callLineSink(sink: anytype, line: []const u8) LineError!bool {
    const res = sink.onLine(line);
    const R = @TypeOf(res);
    if (R == void) return true;
    if (R == bool) return res;
    const unwrapped = try res;
    if (@TypeOf(unwrapped) == void) return true;
    return unwrapped;
}

fn cancelFut(io: std.Io, fut: *?std.Io.Future(void)) void {
    if (fut.*) |*f| {
        f.cancel(io);
        fut.* = null;
    }
}

fn awaitFut(io: std.Io, fut: *?std.Io.Future(void)) void {
    if (fut.*) |*f| {
        f.await(io);
        fut.* = null;
    }
}

fn waitEventMs(io: std.Io, ev: *std.Io.Event, ms: u64) void {
    ev.waitTimeout(io, .{
        .duration = .{
            .raw = .fromMilliseconds(@intCast(@min(ms, std.math.maxInt(i64)))),
            .clock = .awake,
        },
    }) catch {};
}

const StdoutStatus = enum {
    eof,
    canceled,
    timeout,
    idle_timeout,
    protocol_error,
    stdout_line_too_long,
    oom,
};

const StderrStatus = enum {
    eof,
    canceled,
    oom,
};

const LoopEvent = union(enum) {
    stdout_done: StdoutStatus,
    stderr_done: StderrStatus,
    leader_exited,
    watchdog_fired: StopReason,
    post_exit_timeout,
};

const RunContext = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    start_now: std.Io.Timestamp,
    overall_deadline: ?std.Io.Timestamp,
    idle_timeout_ns: ?i64,
    last_activity_ns: std.atomic.Value(i64) = .init(0),
    ev_q: std.Io.Queue(LoopEvent),
    leader_event: std.Io.Event = .unset,
    stderr_event: std.Io.Event = .unset,

    fn markActivity(self: *RunContext) void {
        self.last_activity_ns.store(elapsedNs(self.start_now, std.Io.Clock.awake.now(self.io)), .release);
    }
};

/// Spawn and supervise a child process to completion, cancellation, idle timeout, or deadline.
/// Pass `{}` for `line_sink` for capture-only mode, or any struct/pointer implementing
/// `onLine(self, line: []const u8)` for `\n`-delimited stdout line delivery.
/// Every spawned child is guaranteed to be reaped exactly once and all pipe descriptors closed.
pub fn run(gpa: std.mem.Allocator, io: std.Io, options: RunOptions, line_sink: anytype) RunError!RunResult {
    const has_line_sink = comptime !isNoopSink(@TypeOf(line_sink));
    if (options.dispatched) |d| d.* = false;

    // 1. Cooperative pre-fork cancellation and pre-fork expiration checks.
    io.checkCancel() catch {
        io.recancel();
        return .{ .exec_confirmed = false, .stop_reason = .canceled, .term = .{ .unknown = 0 } };
    };

    const entry_now = std.Io.Clock.awake.now(io);
    const rel_deadline: ?std.Io.Timestamp = if (options.timeout_ms) |ms| deadlineFromMs(entry_now, ms) else null;
    const overall_deadline = earlierDeadline(options.deadline, rel_deadline);
    if (overall_deadline) |dl| {
        if (entry_now.nanoseconds >= dl.nanoseconds) {
            return .{ .exec_confirmed = false, .stop_reason = .timeout, .term = .{ .unknown = 0 } };
        }
    }
    if (options.idle_timeout_ms) |idle_ms| {
        if (idle_ms == 0) {
            return .{ .exec_confirmed = false, .stop_reason = .idle_timeout, .term = .{ .unknown = 0 } };
        }
    }

    // 2. Spawn child leader in its own process group with blocking O_CLOEXEC pipes.
    var child = try os.ProcessGroup.ChildGroup.spawn(gpa, io, .{
        .argv = options.argv,
        .cwd = options.cwd,
        .env_map = options.environ_map,
        .environ = options.environ,
        .parent_path = options.parent_path,
        .stdin_pipe = true,
        .stdout_pipe = true,
        .stderr_pipe = true,
        .spawn_failure = options.spawn_failure,
        .dispatched = options.dispatched,
        .fail_before_exec_errno = if (options.faults) |f| f.fail_before_exec_errno else null,
        .fail_after_fork = if (options.faults) |f| f.fail_after_fork else false,
    });
    defer child.deinit(io);

    if (options.faults) |f| {
        if (f.fail_poll_after_exec) return error.Unexpected;
    }

    // Close stdin immediately when empty so child reads EOF.
    if (options.stdin_data.len == 0) {
        if (child.stdin) |f| {
            f.close(io);
            child.stdin = null;
        }
    }

    var stderr_tail = RingTail.init(options.max_diagnostic_bytes);
    defer stderr_tail.deinit(gpa);
    var stdout_tail = RingTail.init(if (!has_line_sink) options.max_stdout_capture_bytes else 0);
    defer stdout_tail.deinit(gpa);
    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(gpa);

    // 3. Launch concurrent std.Io supervision tasks (LIFO defers guarantee zero leaks/zombies).
    var ev_buf: [8]LoopEvent = undefined;
    var ctx: RunContext = .{
        .io = io,
        .gpa = gpa,
        .start_now = std.Io.Clock.awake.now(io),
        .overall_deadline = overall_deadline,
        .idle_timeout_ns = if (options.idle_timeout_ms) |ms| msToIdleNs(ms) else null,
        .ev_q = .init(&ev_buf),
    };

    var waiter_fut: ?std.Io.Future(void) = io.concurrent(waiterTask, .{ &ctx, &child }) catch
        return error.SystemResources;
    defer if (waiter_fut != null) {
        const prev = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(prev);
        child.killGroup(.kill);
        awaitFut(io, &waiter_fut);
    };

    var stdin_fut: ?std.Io.Future(void) = null;
    defer cancelFut(io, &stdin_fut);
    if (options.stdin_data.len > 0) {
        stdin_fut = io.concurrent(stdinTask, .{ io, child.stdin.?, options.stdin_data }) catch
            return error.SystemResources;
        child.stdin = null; // Ownership transferred to stdinTask.
    }

    var stdout_fut: ?std.Io.Future(void) = io.concurrent(
        stdoutTask(@TypeOf(line_sink)),
        .{ &ctx, child.stdout.?, line_sink, options.max_event_bytes, &line_buf, &stdout_tail },
    ) catch return error.SystemResources;
    defer cancelFut(io, &stdout_fut);

    var stderr_fut: ?std.Io.Future(void) = io.concurrent(
        stderrTask,
        .{ &ctx, child.stderr.?, &stderr_tail },
    ) catch return error.SystemResources;
    defer cancelFut(io, &stderr_fut);

    var watchdog_fut: ?std.Io.Future(void) = null;
    defer cancelFut(io, &watchdog_fut);
    if (ctx.overall_deadline != null or ctx.idle_timeout_ns != null) {
        watchdog_fut = io.concurrent(watchdogTask, .{&ctx}) catch return error.SystemResources;
    }

    var drain_timer_fut: ?std.Io.Future(void) = null;
    defer cancelFut(io, &drain_timer_fut);

    // 4. Event-driven coordinator loop (instant wakeup on exit, EOF, timeout, or cancel).
    var stdout_done = false;
    var stderr_done = false;
    var leader_exited = false;
    var post_exit_drain_timed_out = false;
    var abort_reason: ?StopReason = null;
    var oom_error = false;

    while (!(leader_exited and stdout_done and stderr_done)) {
        const ev = ctx.ev_q.getOne(io) catch |err| switch (err) {
            error.Canceled => {
                io.recancel();
                abort_reason = .canceled;
                break;
            },
            error.Closed => break,
        };
        switch (ev) {
            .stdout_done => |st| {
                stdout_done = true;
                awaitFut(io, &stdout_fut);
                switch (st) {
                    .eof => {},
                    .oom => {
                        oom_error = true;
                        break;
                    },
                    .canceled => {
                        abort_reason = .canceled;
                        break;
                    },
                    .timeout => {
                        abort_reason = .timeout;
                        break;
                    },
                    .idle_timeout => {
                        abort_reason = .idle_timeout;
                        break;
                    },
                    .protocol_error => {
                        abort_reason = .protocol_error;
                        break;
                    },
                    .stdout_line_too_long => {
                        abort_reason = .stdout_line_too_long;
                        break;
                    },
                }
            },
            .stderr_done => |st| {
                stderr_done = true;
                awaitFut(io, &stderr_fut);
                if (st == .oom) {
                    oom_error = true;
                    break;
                }
            },
            .leader_exited => {
                leader_exited = true;
                awaitFut(io, &waiter_fut);
                cancelFut(io, &stdin_fut);
                if (stdout_done and stderr_done) break;
                if (options.post_exit_drain_ms == 0) {
                    post_exit_drain_timed_out = true;
                    break;
                }
                if (drain_timer_fut == null) {
                    drain_timer_fut = io.concurrent(
                        sleepAndPushTask,
                        .{ &ctx, options.post_exit_drain_ms, LoopEvent.post_exit_timeout },
                    ) catch {
                        post_exit_drain_timed_out = true;
                        break;
                    };
                }
            },
            .watchdog_fired => |reason| {
                if (reason == .idle_timeout and leader_exited) continue;
                abort_reason = reason;
                break;
            },
            .post_exit_timeout => {
                post_exit_drain_timed_out = true;
                break;
            },
        }
    }

    // 5. Cancel-protected teardown and single consuming reap.
    const term: Term = blk: {
        const prev_cancel = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(prev_cancel);

        cancelFut(io, &watchdog_fut);
        cancelFut(io, &drain_timer_fut);
        cancelFut(io, &stdin_fut);

        if (oom_error or abort_reason != null) {
            cancelFut(io, &stdout_fut);
            if (child.stdout) |f| {
                f.close(io);
                child.stdout = null;
            }

            // Graceful signal to -pgid while leader PID/PGID is still reserved (WNOWAIT).
            child.killGroup(options.graceful_signal);
            if (!leader_exited and options.interrupt_grace_ms > 0) {
                waitEventMs(io, &ctx.leader_event, options.interrupt_grace_ms);
            }

            // Unconditional SIGKILL to -pgid terminates any surviving TERM-ignoring grandchildren
            // while PID/PGID is still reserved before consuming reap.
            child.killGroup(.kill);
            awaitFut(io, &waiter_fut);

            if (!oom_error and !stderr_done and options.canceled_drain_ms > 0) {
                waitEventMs(io, &ctx.stderr_event, options.canceled_drain_ms);
            }
            cancelFut(io, &stderr_fut);
        } else {
            // Normal exit: cancel any reader still blocked on a grandchild-held pipe without
            // signaling surviving legitimate background descendants.
            cancelFut(io, &stdout_fut);
            cancelFut(io, &stderr_fut);
            awaitFut(io, &waiter_fut);
        }

        child.closePipes(io);
        break :blk child.wait();
    };

    if (oom_error) return error.OutOfMemory;

    const has_partial_stdout_line = has_line_sink and line_buf.items.len > 0;
    const stdout_truncated = stdout_tail.truncated;
    const stderr_truncated = stderr_tail.truncated;
    const owned_stdout = try stdout_tail.toOwnedSlice(gpa);
    errdefer if (owned_stdout.len > 0) gpa.free(owned_stdout);
    const owned_stderr = try stderr_tail.toOwnedSlice(gpa);

    return .{
        .exec_confirmed = true,
        .stop_reason = abort_reason orelse .exited,
        .term = term,
        .stdout = owned_stdout,
        .stdout_truncated = stdout_truncated,
        .has_partial_stdout_line = has_partial_stdout_line,
        .stderr = owned_stderr,
        .stderr_truncated = stderr_truncated,
        .post_exit_drain_timed_out = post_exit_drain_timed_out,
    };
}

// ============================================================================
// Concurrent std.Io tasks
// ============================================================================

fn stdinTask(io: std.Io, file: std.Io.File, data: []const u8) void {
    defer {
        const prev = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(prev);
        file.close(io);
    }
    file.writeStreamingAll(io, data) catch {};
}

fn waiterTask(ctx: *RunContext, child: *const os.ProcessGroup.ChildGroup) void {
    child.waitExit();
    ctx.leader_event.set(ctx.io);
    ctx.ev_q.putOneUncancelable(ctx.io, .leader_exited) catch {};
}

fn watchdogTask(ctx: *RunContext) void {
    while (true) {
        const now = std.Io.Clock.awake.now(ctx.io);
        var wait_ns: ?i96 = null;

        if (ctx.overall_deadline) |dl| {
            const rem = dl.nanoseconds - now.nanoseconds;
            if (rem <= 0) {
                ctx.ev_q.putOneUncancelable(ctx.io, .{ .watchdog_fired = .timeout }) catch {};
                return;
            }
            wait_ns = rem;
        }

        if (ctx.idle_timeout_ns) |idle_ns| {
            const now_rel: i64 = elapsedNs(ctx.start_now, now);
            const last_rel: i64 = ctx.last_activity_ns.load(.acquire);
            const idle_rem: i96 = @as(i96, last_rel) + @as(i96, idle_ns) - @as(i96, now_rel);
            if (idle_rem <= 0) {
                ctx.ev_q.putOneUncancelable(ctx.io, .{ .watchdog_fired = .idle_timeout }) catch {};
                return;
            }
            wait_ns = if (wait_ns) |w| @min(w, idle_rem) else idle_rem;
        }

        const sleep_ns = wait_ns orelse return;
        ctx.io.sleep(.{ .nanoseconds = sleep_ns }, .awake) catch return;
    }
}

fn sleepAndPushTask(ctx: *RunContext, delay_ms: u64, event: LoopEvent) void {
    ctx.io.sleep(.{ .nanoseconds = @as(i96, delay_ms) * std.time.ns_per_ms }, .awake) catch return;
    ctx.ev_q.putOneUncancelable(ctx.io, event) catch {};
}

fn stderrTask(ctx: *RunContext, file: std.Io.File, stderr_tail: *RingTail) void {
    var status: StderrStatus = .eof;
    var chunk: [8 * 1024]u8 = undefined;
    while (true) {
        const n = file.readStreaming(ctx.io, &.{&chunk}) catch |err| switch (err) {
            error.EndOfStream => break,
            error.Canceled => {
                status = .canceled;
                break;
            },
            else => break,
        };
        if (n == 0) continue;
        ctx.markActivity();
        stderr_tail.append(ctx.gpa, chunk[0..n]) catch {
            status = .oom;
            break;
        };
    }
    ctx.stderr_event.set(ctx.io);
    ctx.ev_q.putOneUncancelable(ctx.io, .{ .stderr_done = status }) catch {};
}

fn stdoutTask(comptime SinkType: type) fn (
    *RunContext,
    std.Io.File,
    SinkType,
    usize,
    *std.ArrayList(u8),
    *RingTail,
) void {
    return struct {
        fn runTask(
            ctx: *RunContext,
            file: std.Io.File,
            line_sink: SinkType,
            max_event_bytes: usize,
            line_buf: *std.ArrayList(u8),
            stdout_tail: *RingTail,
        ) void {
            const has_line_sink = comptime !isNoopSink(SinkType);
            var status: StdoutStatus = .eof;
            var chunk: [16 * 1024]u8 = undefined;

            while (true) {
                const n = file.readStreaming(ctx.io, &.{&chunk}) catch |err| switch (err) {
                    error.EndOfStream => break,
                    error.Canceled => {
                        status = .canceled;
                        break;
                    },
                    else => break,
                };
                if (n == 0) continue;
                ctx.markActivity();
                const bytes = chunk[0..n];
                if (has_line_sink) {
                    const line_st = processStdoutLines(ctx, line_sink, max_event_bytes, line_buf, bytes);
                    if (line_st != .eof) {
                        status = line_st;
                        break;
                    }
                } else {
                    stdout_tail.append(ctx.gpa, bytes) catch {
                        status = .oom;
                        break;
                    };
                }
            }
            ctx.ev_q.putOneUncancelable(ctx.io, .{ .stdout_done = status }) catch {};
        }
    }.runTask;
}

fn processStdoutLines(
    ctx: *const RunContext,
    line_sink: anytype,
    max_event_bytes: usize,
    line_buf: *std.ArrayList(u8),
    input: []const u8,
) StdoutStatus {
    var rest = input;
    while (rest.len > 0) {
        ctx.io.checkCancel() catch {
            ctx.io.recancel();
            return .canceled;
        };
        if (ctx.overall_deadline) |dl| {
            if (std.Io.Clock.awake.now(ctx.io).nanoseconds >= dl.nanoseconds) return .timeout;
        }
        if (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
            const segment = rest[0..nl];
            rest = rest[nl + 1 ..];

            const keep_going = if (line_buf.items.len == 0) blk: {
                if (segment.len > max_event_bytes) return .stdout_line_too_long;
                break :blk callLineSink(line_sink, segment) catch |err| return mapLineError(err);
            } else blk: {
                if (line_buf.items.len + segment.len > max_event_bytes) return .stdout_line_too_long;
                line_buf.appendSlice(ctx.gpa, segment) catch return .oom;
                const call_res = callLineSink(line_sink, line_buf.items);
                line_buf.clearRetainingCapacity();
                if (line_buf.capacity > LINE_BUF_SHRINK_THRESHOLD) {
                    line_buf.clearAndFree(ctx.gpa);
                    line_buf.ensureTotalCapacity(ctx.gpa, LINE_BUF_TARGET_CAPACITY) catch {};
                }
                break :blk call_res catch |err| return mapLineError(err);
            };
            if (!keep_going) {
                ctx.io.checkCancel() catch {
                    ctx.io.recancel();
                    return .canceled;
                };
                const now = std.Io.Clock.awake.now(ctx.io);
                if (ctx.overall_deadline) |dl| {
                    if (now.nanoseconds >= dl.nanoseconds) return .timeout;
                }
                if (ctx.idle_timeout_ns) |idle_ns| {
                    const now_rel = elapsedNs(ctx.start_now, now);
                    const last_rel = ctx.last_activity_ns.load(.acquire);
                    if (@as(i96, now_rel) - @as(i96, last_rel) >= @as(i96, idle_ns)) {
                        return .idle_timeout;
                    }
                }
                return .canceled;
            }
        } else {
            if (line_buf.items.len + rest.len > max_event_bytes) return .stdout_line_too_long;
            line_buf.appendSlice(ctx.gpa, rest) catch return .oom;
            break;
        }
    }
    return .eof;
}

fn mapLineError(err: LineError) StdoutStatus {
    return switch (err) {
        error.ProtocolError => .protocol_error,
        error.OutOfMemory => .oom,
    };
}

// ============================================================================
// Bounded ring-tail buffer (stderr diagnostics & optional stdout capture)
// ============================================================================

const RingTail = struct {
    buf: []u8 = &.{},
    cap: usize,
    len: usize = 0,
    pos: usize = 0,
    wrapped: bool = false,
    truncated: bool = false,

    fn init(cap: usize) RingTail {
        return .{ .cap = cap };
    }

    fn deinit(self: *RingTail, gpa: std.mem.Allocator) void {
        if (self.buf.len > 0) gpa.free(self.buf);
        self.* = .{ .cap = 0 };
    }

    fn append(self: *RingTail, gpa: std.mem.Allocator, data: []const u8) std.mem.Allocator.Error!void {
        if (data.len == 0) return;
        if (self.cap == 0) {
            self.truncated = true;
            return;
        }
        if (self.buf.len == 0) {
            self.buf = try gpa.alloc(u8, @min(self.cap, @max(data.len, 256)));
        }
        if (!self.wrapped and self.len + data.len <= self.cap) {
            if (self.len + data.len > self.buf.len) {
                self.buf = try gpa.realloc(self.buf, @min(self.cap, @max(self.buf.len * 2, self.len + data.len)));
            }
            @memcpy(self.buf[self.len .. self.len + data.len], data);
            self.len += data.len;
            self.pos = self.len % self.cap;
            return;
        }

        if (self.buf.len < self.cap) self.buf = try gpa.realloc(self.buf, self.cap);
        self.truncated = true;
        self.wrapped = true;
        self.len = self.cap;

        if (data.len >= self.cap) {
            @memcpy(self.buf[0..self.cap], data[data.len - self.cap ..]);
            self.pos = 0;
            return;
        }

        const first = @min(data.len, self.cap - self.pos);
        @memcpy(self.buf[self.pos .. self.pos + first], data[0..first]);
        const rem = data.len - first;
        if (rem > 0) {
            @memcpy(self.buf[0..rem], data[first..]);
            self.pos = rem;
        } else {
            self.pos = (self.pos + first) % self.cap;
        }
    }

    fn toOwnedSlice(self: *RingTail, gpa: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        if (self.len == 0) {
            self.deinit(gpa);
            return &.{};
        }
        if (!self.wrapped) {
            if (self.buf.len == self.len) {
                const out = self.buf;
                self.buf = &.{};
                self.len = 0;
                return out;
            }
            const out = try gpa.dupe(u8, self.buf[0..self.len]);
            self.deinit(gpa);
            return out;
        }
        const out = try gpa.alloc(u8, self.cap);
        const tail_len = self.cap - self.pos;
        @memcpy(out[0..tail_len], self.buf[self.pos..self.cap]);
        if (self.pos > 0) @memcpy(out[tail_len..self.cap], self.buf[0..self.pos]);
        self.deinit(gpa);
        return out;
    }
};
