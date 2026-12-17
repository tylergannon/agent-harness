//! In-process Linux POSIX process supervision (pure Zig 0.17.1, zero libc).
//!
//! Spawns child processes in-process via raw Linux syscalls (`fork`, `setpgid`,
//! `prctl(PR_SET_PDEATHSIG, SIGTERM)`, `getppid` race check, signal reset,
//! collision-safe `dup2`, `chdir`, `execve`, and an 8-byte `O_CLOEXEC`
//! `err_pipe`), and supervises them in a single event-driven `poll()` loop
//! multiplexing `err_pipe`, `stdin`, `stdout`, `stderr`, `pidfd`, a 1-byte
//! async-signal-safe wake pipe, and an optional pipe-only `stdin_eof_fd`.
//!
//! ## Platform support
//! Linux is the qualified target. Non-Linux platforms compile a minimal stub
//! whose operations return `error.UnsupportedPlatform`.
//!
//! ## Exclusive reaping contract
//! `waitid(.PID, pid, ..., W.EXITED | W.NOHANG | W.NOWAIT, null)` reserves the
//! child leader's PID and PGID during process-group teardown so unconditional
//! `kill(-pgid, SIGKILL)` is PID-reuse-safe. Embedders MUST NOT ignore
//! `SIGCHLD`, set `SA_NOCLDWAIT`, or run a competing `waitpid(-1, ...)` reaper
//! in the same process. Never signal a PID after `ECHILD` or reaping.
//!
//! ## Thread-affinity rule
//! Linux `PR_SET_PDEATHSIG` is thread-scoped (fires when the spawning OS thread
//! exits) and signals only the direct child leader. Spawn, `poll()`, and reap
//! execute on the same OS thread.
//!
//! ## Signal policy
//! This module NEVER sets `SIGPIPE = SIG_IGN` (preserving `std.Io.Threaded`'s
//! signal handlers in the parent). In the child before `execve`, `SIGINT`,
//! `SIGTERM`, `SIGHUP`, and `SIGPIPE` are reset to `SIG_DFL` and the signal
//! mask is unblocked.

const std = @import("std");
const builtin = @import("builtin");

pub const is_linux = builtin.os.tag == .linux;
pub const PlatformError = error{UnsupportedPlatform};
pub const fd_t = if (is_linux) std.os.linux.fd_t else i32;

pub const DEFAULT_PATH: []const u8 = "/usr/local/bin:/usr/bin:/bin";
pub const MAX_EVENT_BYTES: usize = 32 * 1024 * 1024;
pub const MAX_DIAGNOSTIC_BYTES: usize = 16 * 1024;
pub const MAX_BYTES_PER_FD_PER_POLL: usize = 64 * 1024;
pub const LINE_BUF_SHRINK_THRESHOLD: usize = 256 * 1024;
pub const LINE_BUF_TARGET_CAPACITY: usize = 64 * 1024;
pub const DEFAULT_INTERRUPT_GRACE_MS: u64 = 5_000;
pub const DEFAULT_POST_EXIT_DRAIN_MS: u64 = 5_000;
pub const DEFAULT_CANCELED_DRAIN_MS: u64 = 100;

pub const Signal = enum(u32) {
    hup = 1,
    int = 2,
    kill = 9,
    term = 15,
    _,
};

pub const Term = union(enum) {
    exited: u8,
    signal: u32,
    unknown: u32,

    pub fn isZeroExit(self: Term) bool {
        return switch (self) {
            .exited => |code| code == 0,
            else => false,
        };
    }
};

pub const SpawnStage = enum(u32) {
    unknown = 0,
    setpgid = 1,
    prctl = 2,
    dup = 3,
    chdir = 4,
    exec = 5,
    _,
};

pub const SpawnFailure = struct {
    stage: SpawnStage,
    errno_code: u32,

    pub fn isNotFound(self: SpawnFailure) bool {
        return is_linux and self.errno_code == @backingInt(std.os.linux.E.NOENT);
    }

    pub fn isAccessDenied(self: SpawnFailure) bool {
        return is_linux and (self.errno_code == @backingInt(std.os.linux.E.ACCES) or
            self.errno_code == @backingInt(std.os.linux.E.PERM));
    }
};

pub const StopReason = enum {
    /// Child leader exited without abort/cancel/timeout (check `term` for exit code/signal).
    exited,
    /// Canceled via the 1-byte wake pipe (`wake_fd`).
    canceled,
    /// Canceled via pipe EOF on `stdin_eof_fd`.
    stdin_eof,
    /// Overall monotonic deadline expired.
    timeout,
    /// `on_stdout_line` returned `error.ProtocolError`.
    protocol_error,
    /// `on_stdout_line` returned `error.ObserverFailed`.
    observer_error,
    /// A stdout line exceeded `max_event_bytes`.
    stdout_line_too_long,
};

pub const CallbackError = error{
    ProtocolError,
    ObserverFailed,
    OutOfMemory,
};

/// Synchronous stdout line callback.
/// The `line` slice (excluding trailing `\n`) is borrowed and valid only for
/// the duration of `onLine`. Callers that retain bytes must copy them.
pub const LineCallback = struct {
    context: *anyopaque,
    onLine: *const fn (ctx: *anyopaque, line: []const u8) CallbackError!void,
};

pub const RunError = error{
    UnsupportedPlatform,
    InvalidArg,
    SpawnFailed,
    OutOfMemory,
    SystemResources,
    Unexpected,
};

/// Thread-safe, async-signal-safe handle for triggering a `WakePipe`.
pub const CancelHandle = struct {
    write_fd: fd_t,

    pub fn trigger(self: CancelHandle) void {
        WakePipe.triggerFd(self.write_fd);
    }
};

/// 1-byte nonblocking, `O_CLOEXEC` wake pipe for async-signal-safe and
/// cross-thread cancellation without polling loops.
pub const WakePipe = struct {
    read_fd: fd_t = -1,
    write_fd: fd_t = -1,

    pub const InitError = error{
        UnsupportedPlatform,
        SystemResources,
        Unexpected,
    };

    pub fn init() InitError!WakePipe {
        if (!is_linux) return error.UnsupportedPlatform;
        const linux = std.os.linux;
        var fds: [2]linux.fd_t = .{ -1, -1 };
        const rc = linux.pipe2(&fds, .{ .CLOEXEC = true, .NONBLOCK = true });
        switch (linux.errno(rc)) {
            .SUCCESS => return .{ .read_fd = fds[0], .write_fd = fds[1] },
            .MFILE, .NFILE, .NOMEM => return error.SystemResources,
            else => return error.Unexpected,
        }
    }

    pub fn deinit(self: *WakePipe) void {
        closeAndInvalidate(&self.read_fd);
        closeAndInvalidate(&self.write_fd);
    }

    pub fn handle(self: WakePipe) CancelHandle {
        return .{ .write_fd = self.write_fd };
    }

    pub fn trigger(self: WakePipe) void {
        triggerFd(self.write_fd);
    }

    pub fn drain(self: WakePipe) void {
        drainFd(self.read_fd);
    }

    /// Async-signal-safe 1-byte write to `write_fd`. Ignores `EAGAIN`/`EPIPE`.
    pub fn triggerFd(write_fd: fd_t) void {
        if (!is_linux or write_fd < 0) return;
        const linux = std.os.linux;
        const byte: [1]u8 = .{1};
        while (true) {
            const rc = linux.write(write_fd, &byte, 1);
            switch (linux.errno(rc)) {
                .INTR => continue,
                else => return,
            }
        }
    }

    /// Nonblocking drain of all pending wake bytes from `read_fd`.
    pub fn drainFd(read_fd: fd_t) void {
        if (!is_linux or read_fd < 0) return;
        const linux = std.os.linux;
        var buf: [64]u8 = undefined;
        while (true) {
            const rc = linux.read(read_fd, &buf, buf.len);
            switch (linux.errno(rc)) {
                .SUCCESS => if (rc == 0) return,
                .INTR => continue,
                .AGAIN => return,
                else => return,
            }
        }
    }
};

pub const CancelPipe = WakePipe;

/// Optional fault-injection hooks for deterministic post-fork transport failure tests.
/// Leave `null` in production.
pub const FaultHooks = struct {
    fail_after_fork: bool = false,
    fail_poll_after_exec: bool = false,
};

pub const RunOptions = struct {
    argv: []const []const u8,
    cwd: ?[]const u8 = null,
    /// Explicit child environment map. When null, `environ` is used (default empty).
    environ_map: ?*const std.process.Environ.Map = null,
    /// Fallback environment block used only when `environ_map == null`.
    environ: std.process.Environ = .empty,
    /// Parent `PATH` used ONLY to resolve `argv[0]` when `argv[0]` contains no `'/'`.
    /// Never falls back to the child's allowlisted `PATH`.
    /// When null, `DEFAULT_PATH` is used.
    parent_path: ?[]const u8 = null,
    /// Bytes written nonblockingly to child stdin after `execve` is confirmed, then closed.
    stdin_data: []const u8 = &.{},
    /// Optional synchronous `\n`-terminated stdout line callback.
    /// When null, stdout tail is captured up to `max_stdout_capture_bytes`.
    on_stdout_line: ?LineCallback = null,
    /// Maximum allowed bytes per stdout line when `on_stdout_line != null` (default 32 MiB).
    max_event_bytes: usize = MAX_EVENT_BYTES,
    /// Maximum stdout bytes retained when `on_stdout_line == null` (default 16 KiB).
    max_stdout_capture_bytes: usize = MAX_DIAGNOSTIC_BYTES,
    /// Maximum stderr tail bytes retained (default 16 KiB).
    max_diagnostic_bytes: usize = MAX_DIAGNOSTIC_BYTES,
    /// Absolute monotonic (`.awake`) deadline. If both `deadline` and `timeout_ms`
    /// are provided, the earlier deadline applies.
    deadline: ?std.Io.Timestamp = null,
    /// Relative timeout in milliseconds from `run()` entry (converted once to `.awake`).
    timeout_ms: ?u64 = null,
    /// Optional nonblocking read end of a 1-byte wake pipe. Borrowed; NOT closed by `run()`.
    wake_fd: ?fd_t = null,
    /// Optional pipe stdin fd for `--cancel-on-stdin-eof`. Caller must verify it is a pipe/FIFO.
    /// Borrowed; NOT closed by `run()`.
    stdin_eof_fd: ?fd_t = null,
    /// Initial graceful signal sent to `-pgid` on abort/cancel/timeout (default `SIGTERM`).
    graceful_signal: Signal = .term,
    /// Grace window before unconditional `SIGKILL` to `-pgid` (default 5 s).
    interrupt_grace_ms: u64 = DEFAULT_INTERRUPT_GRACE_MS,
    /// Bounded post-exit pipe drain window on normal exit (default 5 s).
    post_exit_drain_ms: u64 = DEFAULT_POST_EXIT_DRAIN_MS,
    /// Bounded post-SIGKILL pipe drain window on abort/cancel/timeout (default 100 ms).
    canceled_drain_ms: u64 = DEFAULT_CANCELED_DRAIN_MS,
    /// Optional output slot populated when `run()` returns `error.SpawnFailed`.
    spawn_failure: ?*SpawnFailure = null,
    /// Optional output slot set to `true` once `fork()` succeeds in the parent and
    /// cleared back to `false` ONLY on a confirmed pre-exec `error.SpawnFailed` reported
    /// via `err_pipe`. Any error returned while `dispatched.* == true` is ambiguous
    /// post-dispatch and must NEVER be classified as a definite pre-exec failure.
    dispatched: ?*bool = null,
    /// Optional fault-injection hooks for deterministic post-fork testing.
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
    poll_iterations: u64 = 0,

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

/// Compute remaining milliseconds until `deadline`, clamped safely to `i32` for `linux.poll`.
/// Returns `-1` when `deadline == null` (infinite wait), `0` when expired, and at least `1`
/// whenever `deadline > now` so sub-millisecond remainders do not busy-spin.
pub fn remainingTimeoutMs(now: std.Io.Timestamp, deadline: ?std.Io.Timestamp) i32 {
    const dl = deadline orelse return -1;
    const rem_ns: i96 = dl.nanoseconds - now.nanoseconds;
    if (rem_ns <= 0) return 0;
    const rem_ms: i96 = @divTrunc(rem_ns + (std.time.ns_per_ms - 1), std.time.ns_per_ms);
    const max_i32: i96 = std.math.maxInt(i32);
    if (rem_ms >= max_i32) return std.math.maxInt(i32);
    return @intCast(rem_ms);
}

fn earlierDeadline(a: ?std.Io.Timestamp, b: ?std.Io.Timestamp) ?std.Io.Timestamp {
    if (a == null) return b;
    if (b == null) return a;
    return if (a.?.nanoseconds <= b.?.nanoseconds) a else b;
}

/// Spawn and supervise a child process to completion, cancellation, or timeout.
/// Every spawned child is guaranteed to be reaped exactly once before returning,
/// and all internally created file descriptors are closed on every exit path.
pub fn run(gpa: std.mem.Allocator, io: std.Io, options: RunOptions) RunError!RunResult {
    if (!is_linux) return error.UnsupportedPlatform;
    return runLinux(gpa, io, options);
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
            const initial = @min(self.cap, @max(data.len, 256));
            self.buf = try gpa.alloc(u8, initial);
        }
        if (!self.wrapped and self.len + data.len <= self.cap) {
            if (self.len + data.len > self.buf.len) {
                const new_size = @min(self.cap, @max(self.buf.len * 2, self.len + data.len));
                self.buf = try gpa.realloc(self.buf, new_size);
            }
            @memcpy(self.buf[self.len .. self.len + data.len], data);
            self.len += data.len;
            self.pos = self.len % self.cap;
            return;
        }

        if (self.buf.len < self.cap) {
            self.buf = try gpa.realloc(self.buf, self.cap);
        }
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
        if (self.pos > 0) {
            @memcpy(out[tail_len..self.cap], self.buf[0..self.pos]);
        }
        self.deinit(gpa);
        return out;
    }
};

// ============================================================================
// Linux implementation
// ============================================================================

fn closeAndInvalidate(fd: *fd_t) void {
    if (!is_linux) {
        fd.* = -1;
        return;
    }
    if (fd.* >= 0) {
        _ = std.os.linux.close(fd.*);
        fd.* = -1;
    }
}

fn runLinux(gpa: std.mem.Allocator, io: std.Io, options: RunOptions) RunError!RunResult {
    const linux = std.os.linux;

    if (options.dispatched) |d| d.* = false;

    // 1. Validate inputs before allocating or creating pipes.
    if (options.argv.len == 0 or options.argv[0].len == 0) return error.InvalidArg;
    for (options.argv) |arg| {
        if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.InvalidArg;
    }
    if (options.cwd) |cwd| {
        if (cwd.len == 0 or std.mem.indexOfScalar(u8, cwd, 0) != null) return error.InvalidArg;
    }
    if (options.parent_path) |pp| {
        if (std.mem.indexOfScalar(u8, pp, 0) != null) return error.InvalidArg;
    }
    if (options.environ_map) |env_map| {
        for (env_map.keys(), env_map.values()) |k, v| {
            if (k.len == 0 or
                std.mem.indexOfScalar(u8, k, 0) != null or
                std.mem.indexOfScalar(u8, k, '=') != null or
                std.mem.indexOfScalar(u8, v, 0) != null)
            {
                return error.InvalidArg;
            }
        }
    }

    // Compute overall absolute monotonic deadline once at entry.
    const start_now = std.Io.Clock.awake.now(io);
    const rel_deadline: ?std.Io.Timestamp = if (options.timeout_ms) |ms|
        deadlineFromMs(start_now, ms)
    else
        null;
    const overall_deadline = earlierDeadline(options.deadline, rel_deadline);

    // 2. Prepare all pre-fork memory in a dedicated temporary arena (zero alloc post-fork).
    var pre_fork_arena = std.heap.ArenaAllocator.init(gpa);
    defer pre_fork_arena.deinit();
    const arena = pre_fork_arena.allocator();

    const argv_ptrs = try arena.allocSentinel(?[*:0]const u8, options.argv.len, null);
    for (options.argv, 0..) |arg, i| {
        argv_ptrs[i] = (try arena.dupeSentinel(u8, arg, 0)).ptr;
    }

    const candidates = try buildExecCandidates(arena, options.argv[0], options.parent_path);
    if (candidates.len == 0) {
        if (options.spawn_failure) |sf| {
            sf.* = .{ .stage = .exec, .errno_code = @backingInt(linux.E.NOENT) };
        }
        return error.SpawnFailed;
    }

    const env_block: std.process.Environ.PosixBlock = if (options.environ_map) |env_map|
        try env_map.createPosixBlock(arena, .{})
    else
        options.environ.block;

    const cwd_z: ?[*:0]const u8 = if (options.cwd) |cwd|
        (try arena.dupeSentinel(u8, cwd, 0)).ptr
    else
        null;

    // 3. Create stdin, stdout, stderr, and 8-byte err_pipe with O_CLOEXEC.
    var stdin_pipe = try createCloexecPipe();
    errdefer closePipe(&stdin_pipe);

    var stdout_pipe = try createCloexecPipe();
    errdefer closePipe(&stdout_pipe);

    var stderr_pipe = try createCloexecPipe();
    errdefer closePipe(&stderr_pipe);

    var err_pipe = try createCloexecPipe();
    errdefer closePipe(&err_pipe);

    // 4. Mask SIGINT/SIGTERM/SIGHUP across fork and capture parent_pid for PDEATHSIG race check.
    const parent_pid: linux.pid_t = linux.getpid();
    var block_mask = linux.sigemptyset();
    linux.sigaddset(&block_mask, .INT);
    linux.sigaddset(&block_mask, .TERM);
    linux.sigaddset(&block_mask, .HUP);
    var saved_mask = linux.sigemptyset();
    _ = linux.sigprocmask(linux.SIG.BLOCK, &block_mask, &saved_mask);

    const fork_rc = linux.fork();
    const fork_err = linux.errno(fork_rc);

    if (fork_err == .SUCCESS and fork_rc == 0) {
        // ==================== CHILD PROCESS ====================
        // Strictly raw Linux syscalls only — zero allocator, locks, or logging.
        childExec(
            parent_pid,
            stdin_pipe,
            stdout_pipe,
            stderr_pipe,
            err_pipe,
            cwd_z,
            candidates,
            argv_ptrs.ptr,
            env_block.slice.ptr,
        );
    }

    // ==================== PARENT PROCESS ====================
    // Immediately restore parent signal mask regardless of fork result.
    _ = linux.sigprocmask(linux.SIG.SETMASK, &saved_mask, null);

    switch (fork_err) {
        .SUCCESS => {},
        .AGAIN, .NOMEM => return error.SystemResources,
        else => return error.Unexpected,
    }

    const child_pid: linux.pid_t = @intCast(fork_rc);
    // Child process now exists; preserve dispatch certainty across any subsequent transport error
    // unless `err_pipe` proves a definite pre-exec `SpawnFailed`.
    if (options.dispatched) |d| d.* = true;

    // Eliminate fork/setpgid race before any signaling can occur.
    _ = linux.setpgid(child_pid, child_pid);

    // Transfer parent pipe ends into ChildState and close child ends immediately.
    var child: ChildState = .{
        .pid = child_pid,
        .pidfd = -1,
        .err_fd = err_pipe[0],
        .stdin_fd = stdin_pipe[1],
        .stdout_fd = stdout_pipe[0],
        .stderr_fd = stderr_pipe[0],
        .reaped = false,
    };
    // Prevent earlier pipe errdefers from double-closing transferred fds.
    stdin_pipe[1] = -1;
    stdout_pipe[0] = -1;
    stderr_pipe[0] = -1;
    err_pipe[0] = -1;
    // Close child pipe ends in parent immediately.
    closeAndInvalidate(&stdin_pipe[0]);
    closeAndInvalidate(&stdout_pipe[1]);
    closeAndInvalidate(&stderr_pipe[1]);
    closeAndInvalidate(&err_pipe[1]);

    // ARM CHILD CLEANUP IMMEDIATELY AFTER FORK (before pidfd_open or any fallible call).
    // Guarantees zero leaked live children, zero zombies, and zero leaked fds on any error path.
    defer child.cleanupIfUnreaped(
        io,
        options.graceful_signal,
        options.interrupt_grace_ms,
        options.canceled_drain_ms,
    );

    // Parent no longer needs pre-fork strings/envp.
    pre_fork_arena.deinit();
    pre_fork_arena = std.heap.ArenaAllocator.init(gpa);

    if (options.faults) |f| {
        if (f.fail_after_fork) return error.SystemResources;
    }

    // Open pidfd for event-driven leader exit notification (O_CLOEXEC by kernel default).
    const pidfd_rc = linux.pidfd_open(child.pid, 0);
    switch (linux.errno(pidfd_rc)) {
        .SUCCESS => child.pidfd = @intCast(pidfd_rc),
        .MFILE, .NFILE, .NOMEM => return error.SystemResources,
        else => return error.Unexpected,
    }

    // Set parent pipe ends nonblocking so poll()-driven I/O never blocks.
    try setNonBlocking(child.err_fd);
    try setNonBlocking(child.stdin_fd);
    try setNonBlocking(child.stdout_fd);
    try setNonBlocking(child.stderr_fd);

    // 5. Single event-driven poll() loop.
    var stderr_tail = RingTail.init(options.max_diagnostic_bytes);
    defer stderr_tail.deinit(gpa);

    var stdout_tail = RingTail.init(if (options.on_stdout_line == null) options.max_stdout_capture_bytes else 0);
    defer stdout_tail.deinit(gpa);

    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(gpa);

    var err_buf: [8]u8 = undefined;
    var err_len: usize = 0;
    var exec_confirmed = false;
    var spawn_failure: ?SpawnFailure = null;

    var stdin_offset: usize = 0;
    var has_partial_stdout_line = false;
    var leader_exited = false;
    var post_exit_deadline: ?std.Io.Timestamp = null;
    var post_exit_drain_timed_out = false;
    var abort_reason: ?StopReason = null;
    var oom_error = false;
    var poll_iterations: u64 = 0;

    // Local active poll descriptors (borrowed fds are never closed, only dropped from poll set).
    var active_pidfd: fd_t = child.pidfd;
    var active_wake_fd: fd_t = options.wake_fd orelse -1;
    var active_stdin_eof_fd: fd_t = options.stdin_eof_fd orelse -1;

    while (true) {
        // Exit loop once leader exited and all startup/stdio pipes reached EOF.
        if (leader_exited and child.err_fd < 0 and child.stdout_fd < 0 and child.stderr_fd < 0) {
            break;
        }

        const now = std.Io.Clock.awake.now(io);
        // Check deadline expirations before sleeping in poll().
        if (overall_deadline) |dl| {
            if (now.nanoseconds >= dl.nanoseconds) {
                abort_reason = .timeout;
                break;
            }
        }
        if (post_exit_deadline) |pdl| {
            if (now.nanoseconds >= pdl.nanoseconds) {
                post_exit_drain_timed_out = true;
                break;
            }
        }

        const eff_deadline = earlierDeadline(overall_deadline, post_exit_deadline);
        const timeout_ms = remainingTimeoutMs(now, eff_deadline);

        var pfds: [7]linux.pollfd = undefined;
        var n: usize = 0;

        var err_idx: ?usize = null;
        if (child.err_fd >= 0) {
            err_idx = n;
            pfds[n] = .{ .fd = child.err_fd, .events = linux.POLL.IN, .revents = 0 };
            n += 1;
        }
        var stdin_idx: ?usize = null;
        if (exec_confirmed and child.stdin_fd >= 0 and stdin_offset < options.stdin_data.len) {
            stdin_idx = n;
            pfds[n] = .{ .fd = child.stdin_fd, .events = linux.POLL.OUT, .revents = 0 };
            n += 1;
        }
        var stdout_idx: ?usize = null;
        if (child.stdout_fd >= 0) {
            stdout_idx = n;
            pfds[n] = .{ .fd = child.stdout_fd, .events = linux.POLL.IN, .revents = 0 };
            n += 1;
        }
        var stderr_idx: ?usize = null;
        if (child.stderr_fd >= 0) {
            stderr_idx = n;
            pfds[n] = .{ .fd = child.stderr_fd, .events = linux.POLL.IN, .revents = 0 };
            n += 1;
        }
        var wake_idx: ?usize = null;
        if (active_wake_fd >= 0) {
            wake_idx = n;
            pfds[n] = .{ .fd = active_wake_fd, .events = linux.POLL.IN, .revents = 0 };
            n += 1;
        }
        var stdin_eof_idx: ?usize = null;
        if (active_stdin_eof_fd >= 0) {
            stdin_eof_idx = n;
            pfds[n] = .{ .fd = active_stdin_eof_fd, .events = linux.POLL.IN | linux.POLL.HUP, .revents = 0 };
            n += 1;
        }
        var pidfd_idx: ?usize = null;
        if (active_pidfd >= 0) {
            pidfd_idx = n;
            pfds[n] = .{ .fd = active_pidfd, .events = linux.POLL.IN, .revents = 0 };
            n += 1;
        }

        if (n == 0) break;

        if (exec_confirmed) {
            if (options.faults) |f| {
                if (f.fail_poll_after_exec) return error.Unexpected;
            }
        }

        poll_iterations += 1;
        const poll_rc = linux.poll(&pfds, n, timeout_ms);
        switch (linux.errno(poll_rc)) {
            .INTR => continue, // Recompute remaining monotonic deadline on next iteration.
            .SUCCESS => {
                if (poll_rc == 0) {
                    // Timeout expired — determine which deadline fired.
                    const after = std.Io.Clock.awake.now(io);
                    if (overall_deadline) |dl| {
                        if (after.nanoseconds >= dl.nanoseconds) {
                            abort_reason = .timeout;
                            break;
                        }
                    }
                    if (post_exit_deadline) |pdl| {
                        if (after.nanoseconds >= pdl.nanoseconds) {
                            post_exit_drain_timed_out = true;
                            break;
                        }
                    }
                    continue;
                }
            },
            else => return error.Unexpected,
        }

        // 5a. Process err_pipe FIRST so spawn failures are detected before pidfd exit.
        if (err_idx) |idx| {
            const rev = pfds[idx].revents;
            if ((rev & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL)) != 0) {
                switch (drainErrPipe(&child.err_fd, &err_buf, &err_len)) {
                    .pending => {},
                    .exec_ok => {
                        exec_confirmed = true;
                        if (options.stdin_data.len == 0) {
                            closeAndInvalidate(&child.stdin_fd);
                        } else {
                            pumpStdin(&child.stdin_fd, options.stdin_data, &stdin_offset);
                        }
                    },
                    .failed => |sf| {
                        spawn_failure = sf;
                        break;
                    },
                    .io_error => return error.Unexpected,
                }
            }
        }

        // 5b. Check wake pipe (drain all bytes immediately so it never level-spins).
        if (wake_idx) |idx| {
            const rev = pfds[idx].revents;
            if ((rev & linux.POLL.IN) != 0) {
                WakePipe.drainFd(active_wake_fd);
                active_wake_fd = -1;
                abort_reason = .canceled;
                break;
            } else if ((rev & (linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL)) != 0) {
                // Write end closed with no wake byte: stop polling so we never spin.
                active_wake_fd = -1;
            }
        }

        // 5c. Check optional stdin_eof_fd (drop immediately on first EOF/HUP fire).
        if (stdin_eof_idx) |idx| {
            const rev = pfds[idx].revents;
            if ((rev & (linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL)) != 0) {
                active_stdin_eof_fd = -1;
                abort_reason = .stdin_eof;
                break;
            } else if ((rev & linux.POLL.IN) != 0) {
                if (probeStdinEof(active_stdin_eof_fd)) {
                    active_stdin_eof_fd = -1;
                    abort_reason = .stdin_eof;
                    break;
                }
            }
        }

        // 5d. Nonblocking stdin writes once exec is confirmed.
        if (stdin_idx) |idx| {
            const rev = pfds[idx].revents;
            if ((rev & (linux.POLL.ERR | linux.POLL.HUP | linux.POLL.NVAL)) != 0) {
                // Child closed stdin early (broken pipe): tolerate without error.
                closeAndInvalidate(&child.stdin_fd);
            } else if ((rev & linux.POLL.OUT) != 0) {
                pumpStdin(&child.stdin_fd, options.stdin_data, &stdin_offset);
            }
        }

        // 5e. Nonblocking stdout read + line framing or tail capture.
        if (stdout_idx) |idx| {
            const rev = pfds[idx].revents;
            if ((rev & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL)) != 0) {
                switch (pumpStdout(
                    &child.stdout_fd,
                    gpa,
                    options.on_stdout_line,
                    options.max_event_bytes,
                    &line_buf,
                    &stdout_tail,
                    &has_partial_stdout_line,
                )) {
                    .ok => {},
                    .line_too_long => {
                        abort_reason = .stdout_line_too_long;
                        break;
                    },
                    .protocol_error => {
                        abort_reason = .protocol_error;
                        break;
                    },
                    .observer_error => {
                        abort_reason = .observer_error;
                        break;
                    },
                    .oom => {
                        oom_error = true;
                        break;
                    },
                }
            }
        }

        // 5f. Nonblocking stderr read into bounded RingTail.
        if (stderr_idx) |idx| {
            const rev = pfds[idx].revents;
            if ((rev & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL)) != 0) {
                pumpStderr(&child.stderr_fd, gpa, &stderr_tail) catch {
                    oom_error = true;
                    break;
                };
            }
        }

        // 5g. Leader exit notification via pidfd + non-consuming waitid(WNOWAIT).
        if (pidfd_idx) |idx| {
            const rev = pfds[idx].revents;
            if ((rev & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL)) != 0) {
                // Drop pidfd from the poll set IMMEDIATELY so post-exit drain never spins CPU.
                active_pidfd = -1;
                switch (probeLeaderState(child.pid)) {
                    .exited => {
                        leader_exited = true;
                        closeAndInvalidate(&child.stdin_fd);
                        const exit_now = std.Io.Clock.awake.now(io);
                        post_exit_deadline = deadlineFromMs(exit_now, options.post_exit_drain_ms);
                    },
                    .echild => {
                        // Child already gone (ECHILD): mark reaped and never signal this PID again.
                        child.reaped = true;
                        leader_exited = true;
                        closeAndInvalidate(&child.stdin_fd);
                        const exit_now = std.Io.Clock.awake.now(io);
                        post_exit_deadline = deadlineFromMs(exit_now, options.post_exit_drain_ms);
                    },
                    .running => {
                        if ((rev & (linux.POLL.ERR | linux.POLL.NVAL)) != 0) {
                            leader_exited = true;
                            closeAndInvalidate(&child.stdin_fd);
                            const exit_now = std.Io.Clock.awake.now(io);
                            post_exit_deadline = deadlineFromMs(exit_now, options.post_exit_drain_ms);
                        }
                    },
                }
            }
        }
    }

    // Any unterminated bytes still buffered in `line_buf` when the poll loop exits
    // (whether via EOF, post-exit drain deadline expiry, or abort) mean stdout ended
    // with a truncated/partial line.
    if (options.on_stdout_line != null and line_buf.items.len > 0) {
        has_partial_stdout_line = true;
    }

    // 6. Settle child lifecycle according to exit path.

    // 6a. Definite pre-exec spawn failure: close pipes, reap immediately, return error.SpawnFailed.
    if (spawn_failure) |sf| {
        const old_cancel = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(old_cancel);
        child.closeAllFds();
        _ = child.reapOnce();
        if (options.spawn_failure) |out_sf| out_sf.* = sf;
        if (options.dispatched) |d| d.* = false;
        return error.SpawnFailed;
    }

    // 6b. Out-of-memory during I/O: abort group cleanly and propagate OOM.
    if (oom_error) {
        _ = terminateGroupAndReap(
            &child,
            io,
            gpa,
            null,
            options.graceful_signal,
            options.interrupt_grace_ms,
            0,
            leader_exited,
        );
        return error.OutOfMemory;
    }

    // 6c. Abort / cancel / timeout / protocol-error path:
    // Keep leader PID/PGID reserved through SIGTERM -> grace -> unconditional SIGKILL,
    // drain up to canceled_drain_ms, close pipes, then single consuming wait4 reap.
    if (abort_reason) |reason| {
        const term = terminateGroupAndReap(
            &child,
            io,
            gpa,
            &stderr_tail,
            options.graceful_signal,
            options.interrupt_grace_ms,
            options.canceled_drain_ms,
            leader_exited,
        );
        const stdout_truncated = stdout_tail.truncated;
        const stderr_truncated = stderr_tail.truncated;
        const owned_stdout = try stdout_tail.toOwnedSlice(gpa);
        errdefer if (owned_stdout.len > 0) gpa.free(owned_stdout);
        const owned_stderr = try stderr_tail.toOwnedSlice(gpa);
        return .{
            .exec_confirmed = exec_confirmed,
            .stop_reason = reason,
            .term = term,
            .stdout = owned_stdout,
            .stdout_truncated = stdout_truncated,
            .has_partial_stdout_line = has_partial_stdout_line,
            .stderr = owned_stderr,
            .stderr_truncated = stderr_truncated,
            .post_exit_drain_timed_out = post_exit_drain_timed_out,
            .poll_iterations = poll_iterations,
        };
    }

    // 6d. Normal exit path: do NOT kill surviving legitimate background descendants;
    // close pipes and perform single consuming cancel-protected wait4 reap.
    const term = blk: {
        const old_cancel = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(old_cancel);
        child.closeAllFds();
        break :blk child.reapOnce();
    };

    const stdout_truncated = stdout_tail.truncated;
    const stderr_truncated = stderr_tail.truncated;
    const owned_stdout = try stdout_tail.toOwnedSlice(gpa);
    errdefer if (owned_stdout.len > 0) gpa.free(owned_stdout);
    const owned_stderr = try stderr_tail.toOwnedSlice(gpa);

    return .{
        .exec_confirmed = exec_confirmed,
        .stop_reason = .exited,
        .term = term,
        .stdout = owned_stdout,
        .stdout_truncated = stdout_truncated,
        .has_partial_stdout_line = has_partial_stdout_line,
        .stderr = owned_stderr,
        .stderr_truncated = stderr_truncated,
        .post_exit_drain_timed_out = post_exit_drain_timed_out,
        .poll_iterations = poll_iterations,
    };
}

// ============================================================================
// Pre-fork helpers
// ============================================================================

fn buildExecCandidates(
    arena: std.mem.Allocator,
    exe: []const u8,
    parent_path: ?[]const u8,
) std.mem.Allocator.Error![]const [*:0]const u8 {
    if (std.mem.indexOfScalar(u8, exe, '/') != null) {
        const single = try arena.alloc([*:0]const u8, 1);
        single[0] = (try arena.dupeSentinel(u8, exe, 0)).ptr;
        return single;
    }

    const path_env = parent_path orelse DEFAULT_PATH;
    if (path_env.len == 0) return &.{};

    var list: std.ArrayList([*:0]const u8) = .empty;
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        const cand = if (dir.len == 0)
            try std.fmt.allocPrintSentinel(arena, "./{s}", .{exe}, 0)
        else if (dir[dir.len - 1] == '/')
            try std.fmt.allocPrintSentinel(arena, "{s}{s}", .{ dir, exe }, 0)
        else
            try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir, exe }, 0);
        try list.append(arena, cand.ptr);
    }
    return list.items;
}

fn createCloexecPipe() RunError![2]fd_t {
    const linux = std.os.linux;
    var fds: [2]linux.fd_t = .{ -1, -1 };
    const rc = linux.pipe2(&fds, .{ .CLOEXEC = true });
    switch (linux.errno(rc)) {
        .SUCCESS => return fds,
        .MFILE, .NFILE, .NOMEM => return error.SystemResources,
        else => return error.Unexpected,
    }
}

fn closePipe(fds: *[2]fd_t) void {
    closeAndInvalidate(&fds[0]);
    closeAndInvalidate(&fds[1]);
}

fn setNonBlocking(fd: fd_t) RunError!void {
    const linux = std.os.linux;
    const get_rc = linux.fcntl(fd, linux.F.GETFL, 0);
    if (linux.errno(get_rc) != .SUCCESS) return error.Unexpected;
    const nonblock_bit: usize = 1 << @bitOffsetOf(linux.O, "NONBLOCK");
    const set_rc = linux.fcntl(fd, linux.F.SETFL, get_rc | nonblock_bit);
    if (linux.errno(set_rc) != .SUCCESS) return error.Unexpected;
}

// ============================================================================
// Post-fork child path (strictly async-signal-safe raw Linux syscalls only)
// ============================================================================

fn childExec(
    parent_pid: std.os.linux.pid_t,
    stdin_pipe: [2]fd_t,
    stdout_pipe: [2]fd_t,
    stderr_pipe: [2]fd_t,
    err_pipe: [2]fd_t,
    cwd_z: ?[*:0]const u8,
    candidates: []const [*:0]const u8,
    argv_ptrs: [*:null]const ?[*:0]const u8,
    envp_ptrs: [*:null]const ?[*:0]const u8,
) noreturn {
    const linux = std.os.linux;

    var ep_fd = err_pipe[1];
    var in_fd = stdin_pipe[0];
    var out_fd = stdout_pipe[1];
    var err_fd = stderr_pipe[1];

    // 1. Place child in its own process group.
    {
        const rc = linux.setpgid(0, 0);
        const e = linux.errno(rc);
        // EACCES/EPERM can only happen if parent's setpgid already moved us or race;
        // setpgid(0,0) when already pgid==pid succeeds on Linux, so any error is fatal.
        if (e != .SUCCESS) childFail(ep_fd, .setpgid, e);
    }

    // 2. Request SIGTERM if parent OS thread dies + close parent-already-dead race window.
    {
        const rc = linux.prctl(
            @backingInt(linux.PR.SET_PDEATHSIG),
            @backingInt(linux.SIG.TERM),
            0,
            0,
            0,
        );
        const e = linux.errno(rc);
        if (e != .SUCCESS) childFail(ep_fd, .prctl, e);
        if (linux.getppid() != parent_pid) {
            linux.exit_group(127);
        }
    }

    // 3. Reset signal handlers (including SIGPIPE -> SIG_DFL) and unblock signal mask.
    {
        const dfl: linux.Sigaction = .{
            .handler = .{ .handler = linux.SIG.DFL },
            .mask = linux.sigemptyset(),
            .flags = 0,
        };
        for ([_]linux.SIG{ .INT, .TERM, .HUP, .PIPE }) |sig| {
            _ = linux.sigaction(sig, &dfl, null);
        }
        const empty_mask = linux.sigemptyset();
        _ = linux.sigprocmask(linux.SIG.SETMASK, &empty_mask, null);
    }

    // 4. Close parent pipe ends in child (all 8 pipe fds are distinct).
    _ = linux.close(stdin_pipe[1]);
    _ = linux.close(stdout_pipe[0]);
    _ = linux.close(stderr_pipe[0]);
    _ = linux.close(err_pipe[0]);

    // 5. Collision-safe dup2: relocate ANY of {ep_fd, in_fd, out_fd, err_fd} on 0..2
    // to >= 3 via F_DUPFD_CLOEXEC first. This guarantees:
    // - err_pipe[1] is never clobbered by dup2(..., 0/1/2) and keeps O_CLOEXEC.
    // - dup2(in_fd, 0), dup2(out_fd, 1), dup2(err_fd, 2) always have old != new,
    //   which guarantees O_CLOEXEC is cleared on fds 0, 1, and 2!
    if (ep_fd < 3) ep_fd = relocateAbove2(ep_fd, ep_fd);
    if (in_fd < 3) in_fd = relocateAbove2(in_fd, ep_fd);
    if (out_fd < 3) out_fd = relocateAbove2(out_fd, ep_fd);
    if (err_fd < 3) err_fd = relocateAbove2(err_fd, ep_fd);

    dup2OrFail(in_fd, 0, ep_fd);
    dup2OrFail(out_fd, 1, ep_fd);
    dup2OrFail(err_fd, 2, ep_fd);

    _ = linux.close(in_fd);
    _ = linux.close(out_fd);
    _ = linux.close(err_fd);

    // 6. Optional working directory change.
    if (cwd_z) |cwd| {
        const rc = linux.chdir(cwd);
        const e = linux.errno(rc);
        if (e != .SUCCESS) childFail(ep_fd, .chdir, e);
    }

    // 7. Execute first matching candidate path.
    var saved_err: ?linux.E = null;
    var last_err: linux.E = .NOENT;
    for (candidates) |cand| {
        const rc = linux.execve(cand, argv_ptrs, envp_ptrs);
        const e = linux.errno(rc);
        last_err = e;
        switch (e) {
            .NOENT, .NOTDIR => continue,
            .ACCES, .PERM, .ISDIR, .NOEXEC, .TXTBSY, .LOOP, .NAMETOOLONG => {
                if (saved_err == null) saved_err = e;
                continue;
            },
            else => childFail(ep_fd, .exec, e),
        }
    }

    childFail(ep_fd, .exec, saved_err orelse last_err);
}

fn relocateAbove2(fd: fd_t, ep_fd: fd_t) fd_t {
    const linux = std.os.linux;
    while (true) {
        const rc = linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, 3);
        const e = linux.errno(rc);
        switch (e) {
            .SUCCESS => {
                const new_fd: fd_t = @intCast(rc);
                _ = linux.close(fd);
                return new_fd;
            },
            .INTR => continue,
            else => childFail(ep_fd, .dup, e),
        }
    }
}

fn dup2OrFail(old_fd: fd_t, new_fd: fd_t, ep_fd: fd_t) void {
    const linux = std.os.linux;
    while (true) {
        const rc = linux.dup2(old_fd, new_fd);
        const e = linux.errno(rc);
        switch (e) {
            .SUCCESS => return,
            .INTR => continue,
            else => childFail(ep_fd, .dup, e),
        }
    }
}

fn childFail(ep_fd: fd_t, stage: SpawnStage, err: std.os.linux.E) noreturn {
    const linux = std.os.linux;
    var payload: [8]u8 = undefined;
    std.mem.writeInt(u32, payload[0..4], @backingInt(stage), .little);
    std.mem.writeInt(u32, payload[4..8], @backingInt(err), .little);

    var off: usize = 0;
    while (off < payload.len) {
        const rc = linux.write(ep_fd, payload[off..].ptr, payload.len - off);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) break;
                off += rc;
            },
            .INTR => continue,
            else => break,
        }
    }
    linux.exit_group(127);
}

// ============================================================================
// Parent I/O & lifecycle helpers
// ============================================================================

const ChildState = struct {
    pid: if (is_linux) std.os.linux.pid_t else i32,
    pidfd: fd_t,
    err_fd: fd_t,
    stdin_fd: fd_t,
    stdout_fd: fd_t,
    stderr_fd: fd_t,
    reaped: bool,

    fn closeAllFds(self: *ChildState) void {
        closeAndInvalidate(&self.pidfd);
        closeAndInvalidate(&self.err_fd);
        closeAndInvalidate(&self.stdin_fd);
        closeAndInvalidate(&self.stdout_fd);
        closeAndInvalidate(&self.stderr_fd);
    }

    fn reapOnce(self: *ChildState) Term {
        if (self.reaped) return .{ .unknown = 0 };
        const linux = std.os.linux;
        var status: i32 = 0;
        while (true) {
            const rc = linux.wait4(self.pid, &status, 0, null);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    self.reaped = true;
                    return statusToTerm(@bitCast(status));
                },
                .INTR => continue,
                .CHILD => {
                    // Never signal after ECHILD.
                    self.reaped = true;
                    return .{ .unknown = 0 };
                },
                else => {
                    self.reaped = true;
                    return .{ .unknown = 0 };
                },
            }
        }
    }

    fn cleanupIfUnreaped(
        self: *ChildState,
        io: std.Io,
        graceful_signal: Signal,
        interrupt_grace_ms: u64,
        canceled_drain_ms: u64,
    ) void {
        if (!self.reaped) {
            _ = terminateGroupAndReap(
                self,
                io,
                std.heap.page_allocator, // unused when stderr_tail == null
                null,
                graceful_signal,
                interrupt_grace_ms,
                canceled_drain_ms,
                false,
            );
        } else {
            self.closeAllFds();
        }
    }
};

fn statusToTerm(status: u32) Term {
    const W = std.os.linux.W;
    if (W.IFEXITED(status)) {
        return .{ .exited = W.EXITSTATUS(status) };
    }
    if (W.IFSIGNALED(status)) {
        return .{ .signal = @backingInt(W.TERMSIG(status)) };
    }
    return .{ .unknown = status };
}

const LeaderState = enum {
    running,
    exited,
    echild,
};

fn probeLeaderState(pid: std.os.linux.pid_t) LeaderState {
    const linux = std.os.linux;
    var info: linux.siginfo_t = std.mem.zeroes(linux.siginfo_t);
    while (true) {
        const rc = linux.waitid(
            .PID,
            pid,
            &info,
            linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT,
            null,
        );
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (info.fields.common.first.piduid.pid == pid) return .exited;
                return .running;
            },
            .INTR => continue,
            .CHILD => return .echild,
            else => return .running,
        }
    }
}

fn signalToLinux(sig: Signal) std.os.linux.SIG {
    return @fromBackingInt(@backingInt(sig));
}

fn sendGroupSignal(pid: std.os.linux.pid_t, sig: std.os.linux.SIG, fallback_direct_pid: bool) void {
    if (pid <= 0) return;
    const linux = std.os.linux;
    const rc = linux.kill(-pid, sig);
    if (linux.errno(rc) == .SRCH and fallback_direct_pid) {
        // Fallback only if child had not entered pgid yet; never signal -0 or -1.
        _ = linux.kill(pid, sig);
    }
}

fn terminateGroupAndReap(
    child: *ChildState,
    io: std.Io,
    gpa: std.mem.Allocator,
    stderr_tail: ?*RingTail,
    graceful_signal: Signal,
    interrupt_grace_ms: u64,
    canceled_drain_ms: u64,
    leader_already_exited: bool,
) Term {
    const linux = std.os.linux;
    const old_cancel = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(old_cancel);

    closeAndInvalidate(&child.err_fd);
    closeAndInvalidate(&child.stdin_fd);

    if (child.reaped) {
        child.closeAllFds();
        return .{ .unknown = 0 };
    }

    var leader_exited = leader_already_exited;
    if (!leader_exited) {
        switch (probeLeaderState(child.pid)) {
            .running => {},
            .exited => leader_exited = true,
            .echild => {
                // Never signal after ECHILD.
                child.reaped = true;
                child.closeAllFds();
                return .{ .unknown = 0 };
            },
        }
    }

    // 1. Send graceful signal to process group while leader PID/PGID is still reserved.
    sendGroupSignal(child.pid, signalToLinux(graceful_signal), !leader_exited);

    // 2. Wait up to interrupt_grace_ms on pidfd while draining pipes to avoid pipe-full deadlock.
    if (!leader_exited and interrupt_grace_ms > 0 and child.pidfd >= 0) {
        const grace_deadline = deadlineFromMs(std.Io.Clock.awake.now(io), interrupt_grace_ms);
        while (!leader_exited) {
            const now = std.Io.Clock.awake.now(io);
            const timeout_ms = remainingTimeoutMs(now, grace_deadline);
            if (timeout_ms == 0) {
                switch (probeLeaderState(child.pid)) {
                    .running => {},
                    .exited => leader_exited = true,
                    .echild => {
                        // Never signal after ECHILD.
                        child.reaped = true;
                        child.closeAllFds();
                        return .{ .unknown = 0 };
                    },
                }
                break;
            }

            var pfds: [3]linux.pollfd = undefined;
            var n: usize = 0;
            const pidfd_idx = n;
            pfds[n] = .{ .fd = child.pidfd, .events = linux.POLL.IN, .revents = 0 };
            n += 1;

            var out_idx: ?usize = null;
            if (child.stdout_fd >= 0) {
                out_idx = n;
                pfds[n] = .{ .fd = child.stdout_fd, .events = linux.POLL.IN, .revents = 0 };
                n += 1;
            }
            var err_idx: ?usize = null;
            if (child.stderr_fd >= 0) {
                err_idx = n;
                pfds[n] = .{ .fd = child.stderr_fd, .events = linux.POLL.IN, .revents = 0 };
                n += 1;
            }

            const rc = linux.poll(&pfds, n, timeout_ms);
            switch (linux.errno(rc)) {
                .INTR => continue, // Recompute grace_deadline on next iteration.
                .SUCCESS => {
                    if (rc == 0) {
                        switch (probeLeaderState(child.pid)) {
                            .running => {},
                            .exited => leader_exited = true,
                            .echild => {
                                child.reaped = true;
                                child.closeAllFds();
                                return .{ .unknown = 0 };
                            },
                        }
                        break;
                    }
                    if (out_idx) |idx| {
                        if ((pfds[idx].revents & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL)) != 0) {
                            drainDiscardFd(&child.stdout_fd);
                        }
                    }
                    if (err_idx) |idx| {
                        if ((pfds[idx].revents & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL)) != 0) {
                            drainStderrBestEffort(&child.stderr_fd, gpa, stderr_tail);
                        }
                    }
                    if ((pfds[pidfd_idx].revents & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL)) != 0) {
                        switch (probeLeaderState(child.pid)) {
                            .running => {},
                            .exited => {
                                leader_exited = true;
                                break;
                            },
                            .echild => {
                                child.reaped = true;
                                child.closeAllFds();
                                return .{ .unknown = 0 };
                            },
                        }
                    }
                },
                else => break,
            }
        }
    }

    // 3. Unconditionally send SIGKILL to -pgid EVEN IF leader already exited!
    // Because we have not called wait4 yet (only WNOWAIT), pgid == child.pid is
    // still reserved by the kernel and cannot be reused. This terminates any
    // TERM-ignoring grandchildren in the process group.
    sendGroupSignal(child.pid, .KILL, !leader_exited);

    // 4. Bounded post-SIGKILL pipe drain (default 100 ms).
    if (canceled_drain_ms > 0 and (child.stdout_fd >= 0 or child.stderr_fd >= 0)) {
        const drain_deadline = deadlineFromMs(std.Io.Clock.awake.now(io), canceled_drain_ms);
        while (child.stdout_fd >= 0 or child.stderr_fd >= 0) {
            const now = std.Io.Clock.awake.now(io);
            const timeout_ms = remainingTimeoutMs(now, drain_deadline);
            if (timeout_ms == 0) break;

            var pfds: [2]linux.pollfd = undefined;
            var n: usize = 0;
            var out_idx: ?usize = null;
            if (child.stdout_fd >= 0) {
                out_idx = n;
                pfds[n] = .{ .fd = child.stdout_fd, .events = linux.POLL.IN, .revents = 0 };
                n += 1;
            }
            var err_idx: ?usize = null;
            if (child.stderr_fd >= 0) {
                err_idx = n;
                pfds[n] = .{ .fd = child.stderr_fd, .events = linux.POLL.IN, .revents = 0 };
                n += 1;
            }
            if (n == 0) break;

            const rc = linux.poll(&pfds, n, timeout_ms);
            switch (linux.errno(rc)) {
                .INTR => continue,
                .SUCCESS => {
                    if (rc == 0) break;
                    if (out_idx) |idx| {
                        if ((pfds[idx].revents & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL)) != 0) {
                            drainDiscardFd(&child.stdout_fd);
                        }
                    }
                    if (err_idx) |idx| {
                        if ((pfds[idx].revents & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL)) != 0) {
                            drainStderrBestEffort(&child.stderr_fd, gpa, stderr_tail);
                        }
                    }
                },
                else => break,
            }
        }
    }

    // 5. Close all remaining descriptors and perform the single consuming wait4 reap.
    child.closeAllFds();
    return child.reapOnce();
}

const ErrPipeState = union(enum) {
    pending,
    exec_ok,
    failed: SpawnFailure,
    io_error,
};

fn drainErrPipe(err_fd: *fd_t, buf: *[8]u8, len: *usize) ErrPipeState {
    const linux = std.os.linux;
    while (err_fd.* >= 0) {
        const rem = buf.len - len.*;
        if (rem == 0) {
            closeAndInvalidate(err_fd);
            return .{ .failed = decodeSpawnFailure(buf.*) };
        }
        const rc = linux.read(err_fd.*, buf[len.*..].ptr, rem);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) {
                    closeAndInvalidate(err_fd);
                    if (len.* == 0) return .exec_ok;
                    if (len.* == 8) return .{ .failed = decodeSpawnFailure(buf.*) };
                    return .{ .failed = .{ .stage = .unknown, .errno_code = 0 } };
                }
                len.* += rc;
                if (len.* == 8) {
                    closeAndInvalidate(err_fd);
                    return .{ .failed = decodeSpawnFailure(buf.*) };
                }
            },
            .INTR => continue,
            .AGAIN => return .pending,
            else => {
                closeAndInvalidate(err_fd);
                if (len.* > 0) {
                    return .{ .failed = .{ .stage = .unknown, .errno_code = 0 } };
                }
                return .io_error;
            },
        }
    }
    return .pending;
}

fn decodeSpawnFailure(buf: [8]u8) SpawnFailure {
    const stage_raw = std.mem.readInt(u32, buf[0..4], .little);
    const errno_raw = std.mem.readInt(u32, buf[4..8], .little);
    return .{
        .stage = @fromBackingInt(@intCast(stage_raw)),
        .errno_code = errno_raw,
    };
}

fn probeStdinEof(fd: fd_t) bool {
    const linux = std.os.linux;
    var discard: [256]u8 = undefined;
    while (true) {
        const rc = linux.read(fd, &discard, discard.len);
        switch (linux.errno(rc)) {
            .SUCCESS => return rc == 0,
            .INTR => continue,
            .AGAIN => return false,
            else => return true,
        }
    }
}

fn pumpStdin(stdin_fd: *fd_t, data: []const u8, offset: *usize) void {
    const linux = std.os.linux;
    var written: usize = 0;
    while (stdin_fd.* >= 0 and offset.* < data.len and written < MAX_BYTES_PER_FD_PER_POLL) {
        const budget = MAX_BYTES_PER_FD_PER_POLL - written;
        const rem = data.len - offset.*;
        const slice = data[offset.* .. offset.* + @min(rem, budget)];
        const rc = linux.write(stdin_fd.*, slice.ptr, slice.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) {
                    closeAndInvalidate(stdin_fd);
                    return;
                }
                offset.* += rc;
                written += rc;
                if (offset.* >= data.len) {
                    closeAndInvalidate(stdin_fd);
                    return;
                }
            },
            .INTR => continue,
            .AGAIN => return,
            // Tolerate EPIPE / ECONNRESET when child closes stdin early.
            .PIPE, .CONNRESET => {
                closeAndInvalidate(stdin_fd);
                return;
            },
            else => {
                closeAndInvalidate(stdin_fd);
                return;
            },
        }
    }
}

const StdoutPumpStatus = enum {
    ok,
    line_too_long,
    protocol_error,
    observer_error,
    oom,
};

fn pumpStdout(
    stdout_fd: *fd_t,
    gpa: std.mem.Allocator,
    callback: ?LineCallback,
    max_event_bytes: usize,
    line_buf: *std.ArrayList(u8),
    stdout_tail: *RingTail,
    has_partial_line: *bool,
) StdoutPumpStatus {
    const linux = std.os.linux;
    var chunk: [16 * 1024]u8 = undefined;
    var total_read: usize = 0;
    while (stdout_fd.* >= 0 and total_read < MAX_BYTES_PER_FD_PER_POLL) {
        const to_read = @min(chunk.len, MAX_BYTES_PER_FD_PER_POLL - total_read);
        const rc = linux.read(stdout_fd.*, &chunk, to_read);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) {
                    closeAndInvalidate(stdout_fd);
                    if (callback != null and line_buf.items.len > 0) {
                        has_partial_line.* = true;
                    }
                    return .ok;
                }
                total_read += rc;
                const bytes = chunk[0..rc];
                if (callback) |cb| {
                    const status = processStdoutLines(gpa, cb, max_event_bytes, line_buf, bytes);
                    if (status != .ok) return status;
                } else {
                    stdout_tail.append(gpa, bytes) catch return .oom;
                }
            },
            .INTR => continue,
            .AGAIN => return .ok,
            else => {
                closeAndInvalidate(stdout_fd);
                return .ok;
            },
        }
    }
    return .ok;
}

fn processStdoutLines(
    gpa: std.mem.Allocator,
    cb: LineCallback,
    max_event_bytes: usize,
    line_buf: *std.ArrayList(u8),
    input: []const u8,
) StdoutPumpStatus {
    var rest = input;
    while (rest.len > 0) {
        if (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
            const segment = rest[0..nl];
            rest = rest[nl + 1 ..];

            if (line_buf.items.len == 0) {
                if (segment.len > max_event_bytes) return .line_too_long;
                cb.onLine(cb.context, segment) catch |err| return mapCallbackError(err);
            } else {
                if (line_buf.items.len + segment.len > max_event_bytes) return .line_too_long;
                line_buf.appendSlice(gpa, segment) catch return .oom;
                const call_res = cb.onLine(cb.context, line_buf.items);
                line_buf.clearRetainingCapacity();
                if (line_buf.capacity > LINE_BUF_SHRINK_THRESHOLD) {
                    line_buf.clearAndFree(gpa);
                    line_buf.ensureTotalCapacity(gpa, LINE_BUF_TARGET_CAPACITY) catch {};
                }
                call_res catch |err| return mapCallbackError(err);
            }
        } else {
            if (line_buf.items.len + rest.len > max_event_bytes) return .line_too_long;
            line_buf.appendSlice(gpa, rest) catch return .oom;
            break;
        }
    }
    return .ok;
}

fn mapCallbackError(err: CallbackError) StdoutPumpStatus {
    return switch (err) {
        error.ProtocolError => .protocol_error,
        error.ObserverFailed => .observer_error,
        error.OutOfMemory => .oom,
    };
}

fn pumpStderr(
    stderr_fd: *fd_t,
    gpa: std.mem.Allocator,
    stderr_tail: *RingTail,
) std.mem.Allocator.Error!void {
    const linux = std.os.linux;
    var chunk: [8 * 1024]u8 = undefined;
    var total_read: usize = 0;
    while (stderr_fd.* >= 0 and total_read < MAX_BYTES_PER_FD_PER_POLL) {
        const to_read = @min(chunk.len, MAX_BYTES_PER_FD_PER_POLL - total_read);
        const rc = linux.read(stderr_fd.*, &chunk, to_read);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) {
                    closeAndInvalidate(stderr_fd);
                    return;
                }
                total_read += rc;
                try stderr_tail.append(gpa, chunk[0..rc]);
            },
            .INTR => continue,
            .AGAIN => return,
            else => {
                closeAndInvalidate(stderr_fd);
                return;
            },
        }
    }
}

fn drainStderrBestEffort(stderr_fd: *fd_t, gpa: std.mem.Allocator, stderr_tail: ?*RingTail) void {
    const linux = std.os.linux;
    var chunk: [4 * 1024]u8 = undefined;
    var total_read: usize = 0;
    while (stderr_fd.* >= 0 and total_read < MAX_BYTES_PER_FD_PER_POLL) {
        const to_read = @min(chunk.len, MAX_BYTES_PER_FD_PER_POLL - total_read);
        const rc = linux.read(stderr_fd.*, &chunk, to_read);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) {
                    closeAndInvalidate(stderr_fd);
                    return;
                }
                total_read += rc;
                if (stderr_tail) |tail| {
                    tail.append(gpa, chunk[0..rc]) catch {};
                }
            },
            .INTR => continue,
            .AGAIN => return,
            else => {
                closeAndInvalidate(stderr_fd);
                return;
            },
        }
    }
}

fn drainDiscardFd(fd: *fd_t) void {
    const linux = std.os.linux;
    var chunk: [4 * 1024]u8 = undefined;
    var total_read: usize = 0;
    while (fd.* >= 0 and total_read < MAX_BYTES_PER_FD_PER_POLL) {
        const to_read = @min(chunk.len, MAX_BYTES_PER_FD_PER_POLL - total_read);
        const rc = linux.read(fd.*, &chunk, to_read);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) {
                    closeAndInvalidate(fd);
                    return;
                }
                total_read += rc;
            },
            .INTR => continue,
            .AGAIN => return,
            else => {
                closeAndInvalidate(fd);
                return;
            },
        }
    }
}
