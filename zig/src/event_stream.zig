//! Owned-PULL `EventStream`, `EventEnvelope`, and canonical 11-variant `Event` tagged union.
//!
//! ## Three Promises (Ownership & Concurrency)
//! 1. **Allocate by lifetime:** Every `EventEnvelope` owns its own 16-byte
//!    `std.heap.ArenaAllocator.State` backing every string slice inside `event`.
//!    The arena MUST be backed by `stream.gpa` (which MUST be thread-safe because
//!    producers and consumers allocate and free envelopes concurrently). Consumers
//!    release each envelope with one call: `envelope.deinit(gpa)`.
//! 2. **Communicate by value:** Producers transfer ownership of `EventEnvelope`
//!    into `EventStream.push` / `pushStatus` / `tryPush`. All push methods are
//!    infallible (producers call `recordDrop()` on allocation OOM). On `error.Closed`,
//!    `error.Canceled`, or full ring (`tryPush`), the envelope is freed immediately
//!    with `stream.gpa`, `dropped` is incremented, and `push` / `pushStatus` re-arm
//!    cancellation via `io.recancel()` on `error.Canceled`.
//! 3. **Join before returning:** `EventStream.deinit(io)` closes the underlying
//!    `std.Io.Queue(EventEnvelope)` and drains/frees every unread envelope via
//!    `getOneUncancelable(io)` so leaks on cancel or early `break` are impossible.

const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");

/// Conservative default ring-buffer capacity (32 slots) to bound peak memory
/// against large tool outputs while absorbing disk-write bursts.
pub const default_capacity: usize = 32;

/// Whether Debug/ReleaseSafe allocator-identity checks are enabled on `EventEnvelope`.
pub const check_allocator_owner: bool = std.debug.runtime_safety;

const AllocatorId = struct {
    ptr: usize,
    vtable: usize,

    fn isStatelessVtable(vtable: *const std.mem.Allocator.VTable) bool {
        if (vtable == std.heap.page_allocator.vtable) return true;
        if (vtable == std.heap.smp_allocator.vtable) return true;
        if (comptime builtin.link_libc) {
            if (vtable == std.heap.c_allocator.vtable) return true;
        }
        return false;
    }

    fn from(gpa: std.mem.Allocator) AllocatorId {
        return .{
            .ptr = if (isStatelessVtable(gpa.vtable)) 0 else @intFromPtr(gpa.ptr),
            .vtable = @intFromPtr(gpa.vtable),
        };
    }

    fn eql(a: AllocatorId, b: AllocatorId) bool {
        return a.vtable == b.vtable and a.ptr == b.ptr;
    }
};

/// Outcome of an infallible `EventStream.pushStatus` or `EventStream.tryPush` call.
pub const PushStatus = enum {
    pushed,
    dropped_closed,
    dropped_canceled,
    dropped_full,
};

/// Optional provider-native origin metadata carried alongside canonical events.
pub const NativeRef = struct {
    provider: types.Provider,
    kind: []const u8,
    id: ?[]const u8 = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const StepStatus = enum {
    completed,
    failed,
    canceled,
};

pub const Severity = enum {
    info,
    warning,
    @"error",
};

/// Canonical 11-variant provider-neutral event union.
/// Persistence metadata (`turn`, `seq`, `ts_rfc3339`) lives on `SessionStore`'s
/// JSONL row wrapper outside `Event`.
pub const Event = union(enum) {
    session_bound: struct {
        native_id: []const u8,
        native: ?NativeRef = null,

        pub const json_schema = .{ .require_nullable_fields = false };
    },
    step_started: struct {
        step_id: ?[]const u8 = null,
        native: ?NativeRef = null,

        pub const json_schema = .{ .require_nullable_fields = false };
    },
    step_ended: struct {
        status: StepStatus,
        step_id: ?[]const u8 = null,
        reason: ?[]const u8 = null,
        tokens: ?types.Tokens = null,
        cost_usd: ?f64 = null,
        native: ?NativeRef = null,

        pub const json_schema = .{ .require_nullable_fields = false };
    },
    text_delta: struct {
        text: []const u8,
        final: bool = false,
        native: ?NativeRef = null,

        pub const json_schema = .{ .require_nullable_fields = false };
    },
    reasoning_delta: struct {
        text: []const u8,
        final: bool = false,
        native: ?NativeRef = null,

        pub const json_schema = .{ .require_nullable_fields = false };
    },
    tool_started: struct {
        call_id: ?[]const u8 = null,
        name: []const u8,
        input_json: ?[]const u8 = null,
        native: ?NativeRef = null,

        pub const json_schema = .{ .require_nullable_fields = false };
    },
    tool_progress: struct {
        call_id: ?[]const u8 = null,
        name: ?[]const u8 = null,
        detail: []const u8,
        native: ?NativeRef = null,

        pub const json_schema = .{ .require_nullable_fields = false };
    },
    tool_finished: struct {
        call_id: ?[]const u8 = null,
        name: ?[]const u8 = null,
        ok: bool = true,
        output: ?[]const u8 = null,
        native: ?NativeRef = null,

        pub const json_schema = .{ .require_nullable_fields = false };
    },
    retry_scheduled: struct {
        attempt: ?u32 = null,
        delay_ms: ?u64 = null,
        reason: []const u8,
        native: ?NativeRef = null,

        pub const json_schema = .{ .require_nullable_fields = false };
    },
    diagnostic: struct {
        severity: Severity,
        message: []const u8,
        native: ?NativeRef = null,

        pub const json_schema = .{ .require_nullable_fields = false };
    },
    raw_native: struct {
        kind: []const u8,
        data_json: []const u8,
        native: ?NativeRef = null,

        pub const json_schema = .{ .require_nullable_fields = false };
    },
};

/// Self-contained event owning the arena state that backs every slice in `event`.
///
/// The underlying arena MUST be allocated from the same thread-safe `gpa` used to
/// initialize the carrying `EventStream` and passed to `EventEnvelope.deinit(gpa)`.
/// In Debug and ReleaseSafe builds, `debug_owner` enforces this contract and panics
/// on cross-allocator mismatch. In ReleaseFast/ReleaseSmall builds, `debug_owner` is
/// zero-sized (`void`).
pub const EventEnvelope = struct {
    arena: std.heap.ArenaAllocator.State = .{},
    event: Event,
    debug_owner: if (check_allocator_owner) ?AllocatorId else void = if (check_allocator_owner) null else {},

    /// Constructs an `EventEnvelope` tagged with the owning `gpa` identity in Debug/ReleaseSafe.
    pub fn init(gpa: std.mem.Allocator, arena: std.heap.ArenaAllocator.State, event: Event) EventEnvelope {
        return .{
            .arena = arena,
            .event = event,
            .debug_owner = if (check_allocator_owner) AllocatorId.from(gpa) else {},
        };
    }

    /// Returns `false` in Debug/ReleaseSafe if `self` has a recorded owner that differs from `gpa`.
    /// Always returns `true` when `debug_owner` is unset or in ReleaseFast/ReleaseSmall.
    pub fn matchesOwner(self: *const EventEnvelope, gpa: std.mem.Allocator) bool {
        if (comptime check_allocator_owner) {
            if (self.debug_owner) |owner| {
                return owner.eql(AllocatorId.from(gpa));
            }
        }
        return true;
    }

    /// Panics in Debug/ReleaseSafe if `self` has a recorded owner that differs from `gpa`.
    pub fn assertOwner(self: *const EventEnvelope, gpa: std.mem.Allocator) void {
        if (!self.matchesOwner(gpa)) {
            @panic("EventEnvelope allocator mismatch: envelope arena was created with a different allocator");
        }
    }

    /// One-shot cleanup of all allocations owned by this envelope.
    pub fn deinit(self: *EventEnvelope, gpa: std.mem.Allocator) void {
        self.assertOwner(gpa);
        var promoted = self.arena.promote(gpa);
        promoted.deinit();
        self.* = undefined;
    }
};

/// Bounded Owned-PULL event stream backed by a caller-supplied ring buffer and
/// `std.Io.Queue(EventEnvelope)`.
///
/// ## Allocator contract
/// - `gpa` MUST be thread-safe: producers allocate `EventEnvelope` arenas on worker
///   tasks while consumers (or `deinit`) free them on another task/thread.
/// - Every `EventEnvelope.arena` pushed onto this stream MUST be backed by `stream.gpa`.
///   Prefer `stream.initArena()` + `stream.createEnvelope(arena.state, event)` so
///   Debug/ReleaseSafe builds catch cross-allocator misuse immediately.
///
/// ## Backpressure and infallibility
/// - `push` / `pushStatus` use polite blocking via `putOne(io, envelope)` when the
///   ring is full. Both are infallible: on `error.Closed` or `error.Canceled`, the
///   envelope is freed via `self.gpa`, `dropped` is incremented, and `io.recancel()`
///   re-arms cancellation on `error.Canceled`.
/// - `tryPush` is non-blocking and uncancelable: it enqueues immediately if the queue
///   is open and has space (or a waiting consumer), otherwise frees the envelope,
///   increments `dropped`, and returns `.dropped_closed` or `.dropped_full`.
/// - `pushUntil` retries non-blocking enqueue until `deadline` (sleeping in short
///   cancelable slices while full) so a stalled consumer cannot starve a turn deadline.
/// - Producers that hit OOM before constructing an `EventEnvelope` call `recordDrop()`.
///
/// Any concurrent consumer exiting early MUST call `defer stream.close(io)` so a
/// producer blocked on a full ring unblocks immediately.
pub const EventStream = struct {
    gpa: std.mem.Allocator,
    queue: std.Io.Queue(EventEnvelope),
    dropped: std.atomic.Value(u64) = .init(0),

    /// Initializes a stream using a thread-safe `gpa` and caller-owned ring `buffer`.
    pub fn init(gpa: std.mem.Allocator, buffer: []EventEnvelope) EventStream {
        std.debug.assert(buffer.len > 0);
        return .{
            .gpa = gpa,
            .queue = .init(buffer),
            .dropped = .init(0),
        };
    }

    /// Thread-safe allocator used to create and free `EventEnvelope` arenas on this stream.
    pub fn allocator(self: *const EventStream) std.mem.Allocator {
        return self.gpa;
    }

    /// Initializes a per-event `ArenaAllocator` backed by `self.gpa`.
    pub fn initArena(self: *const EventStream) std.heap.ArenaAllocator {
        return std.heap.ArenaAllocator.init(self.gpa);
    }

    /// Wraps `arena` (created from `self.gpa`) and `event` into an owner-tagged `EventEnvelope`.
    pub fn createEnvelope(
        self: *const EventStream,
        arena: std.heap.ArenaAllocator.State,
        event: Event,
    ) EventEnvelope {
        return EventEnvelope.init(self.gpa, arena, event);
    }

    /// Politely pushes `envelope` onto the bounded queue, taking ownership on all paths,
    /// and reports whether it was `.pushed`, `.dropped_closed`, or `.dropped_canceled`.
    /// Infallible: on `error.Closed` or `error.Canceled`, frees `envelope`, increments
    /// `dropped`, and re-arms cancellation via `io.recancel()` on `error.Canceled`.
    pub fn pushStatus(self: *EventStream, io: std.Io, envelope: EventEnvelope) PushStatus {
        var owned = envelope;
        owned.assertOwner(self.gpa);
        if (comptime check_allocator_owner) {
            if (owned.debug_owner == null) {
                owned.debug_owner = AllocatorId.from(self.gpa);
            }
        }
        self.queue.putOne(io, owned) catch |err| {
            owned.deinit(self.gpa);
            _ = self.dropped.fetchAdd(1, .monotonic);
            return switch (err) {
                error.Closed => .dropped_closed,
                error.Canceled => blk: {
                    io.recancel();
                    break :blk .dropped_canceled;
                },
            };
        };
        return .pushed;
    }

    /// Convenience wrapper around `pushStatus` for callers that do not inspect the status.
    pub fn push(self: *EventStream, io: std.Io, envelope: EventEnvelope) void {
        _ = self.pushStatus(io, envelope);
    }

    /// Non-blocking, uncancelable push onto the bounded queue, taking ownership on all paths.
    /// Enqueues immediately if the stream is open and a slot (or waiting consumer) is
    /// available; otherwise frees `envelope`, increments `dropped`, and returns
    /// `.dropped_closed` or `.dropped_full`.
    pub fn tryPush(self: *EventStream, io: std.Io, envelope: EventEnvelope) PushStatus {
        var owned = envelope;
        owned.assertOwner(self.gpa);
        if (comptime check_allocator_owner) {
            if (owned.debug_owner == null) {
                owned.debug_owner = AllocatorId.from(self.gpa);
            }
        }
        const n = self.queue.putUncancelable(io, &.{owned}, 0) catch |err| switch (err) {
            error.Closed => {
                owned.deinit(self.gpa);
                _ = self.dropped.fetchAdd(1, .monotonic);
                return .dropped_closed;
            },
        };
        if (n == 1) return .pushed;
        owned.deinit(self.gpa);
        _ = self.dropped.fetchAdd(1, .monotonic);
        return .dropped_full;
    }

    /// Bounded-deadline push onto the queue, taking ownership on all paths.
    /// Enqueues immediately if space (or a waiting consumer) is available; if the ring
    /// is full, waits in short cancelable slices up to `deadline` so a stalled consumer
    /// cannot starve an active turn timeout. Returns `.pushed`, `.dropped_closed`,
    /// `.dropped_canceled` (re-arming cancellation via `io.recancel()`), or `.dropped_full`
    /// (when `deadline` expires while the ring remains full).
    pub fn pushUntil(
        self: *EventStream,
        io: std.Io,
        envelope: EventEnvelope,
        deadline: std.Io.Timestamp,
    ) PushStatus {
        var owned = envelope;
        owned.assertOwner(self.gpa);
        if (comptime check_allocator_owner) {
            if (owned.debug_owner == null) {
                owned.debug_owner = AllocatorId.from(self.gpa);
            }
        }
        const poll_slice_ns: i96 = 5 * std.time.ns_per_ms;
        while (true) {
            io.checkCancel() catch {
                io.recancel();
                owned.deinit(self.gpa);
                _ = self.dropped.fetchAdd(1, .monotonic);
                return .dropped_canceled;
            };
            const n = self.queue.putUncancelable(io, &.{owned}, 0) catch |err| switch (err) {
                error.Closed => {
                    owned.deinit(self.gpa);
                    _ = self.dropped.fetchAdd(1, .monotonic);
                    return .dropped_closed;
                },
            };
            if (n == 1) return .pushed;

            const now = std.Io.Clock.awake.now(io);
            const rem_ns: i96 = deadline.nanoseconds - now.nanoseconds;
            if (rem_ns <= 0) {
                owned.deinit(self.gpa);
                _ = self.dropped.fetchAdd(1, .monotonic);
                return .dropped_full;
            }
            const sleep_ns: i96 = @min(rem_ns, poll_slice_ns);
            io.sleep(.{ .nanoseconds = sleep_ns }, .awake) catch |err| switch (err) {
                error.Canceled => {
                    io.recancel();
                    owned.deinit(self.gpa);
                    _ = self.dropped.fetchAdd(1, .monotonic);
                    return .dropped_canceled;
                },
            };
        }
    }

    /// Records a producer-side drop when allocating an `EventEnvelope` hit OOM.
    pub fn recordDrop(self: *EventStream) void {
        _ = self.dropped.fetchAdd(1, .monotonic);
    }

    /// Pulls the next `EventEnvelope` (caller owns it and must call `env.deinit(gpa)`).
    /// Returns `error.Closed` once closed and drained, or `error.Canceled` if canceled.
    pub fn next(self: *EventStream, io: std.Io) (std.Io.QueueClosedError || std.Io.Cancelable)!EventEnvelope {
        return self.queue.getOne(io);
    }

    /// Non-blocking, uncancelable pull: returns the next buffered `EventEnvelope` immediately
    /// if one is available (without checking cancellation), or `null` if the queue is currently
    /// empty or closed-and-drained. Safe for draining buffered events after `io` cancellation.
    pub fn tryNext(self: *EventStream, io: std.Io) ?EventEnvelope {
        var buf: [1]EventEnvelope = undefined;
        const got = self.queue.getUncancelable(io, &buf, 0) catch |err| switch (err) {
            error.Closed => return null,
        };
        if (got == 0) return null;
        return buf[0];
    }

    /// Closes the stream. Producers get `error.Closed` immediately; consumers still
    /// observe buffered envelopes before seeing `error.Closed`.
    pub fn close(self: *EventStream, io: std.Io) void {
        self.queue.close(io);
    }

    /// Closes the stream and drains/frees every unread `EventEnvelope` uncancelably.
    /// Call only after all producers have joined (or while holding sole ownership).
    pub fn deinit(self: *EventStream, io: std.Io) void {
        self.queue.close(io);
        while (self.queue.getOneUncancelable(io)) |env| {
            var owned = env;
            owned.deinit(self.gpa);
        } else |err| switch (err) {
            error.Closed => {},
        }
    }

    /// Number of envelopes dropped due to close, cancellation, full-ring `tryPush`, or producer OOM.
    pub fn droppedCount(self: *const EventStream) u64 {
        return self.dropped.load(.monotonic);
    }
};
