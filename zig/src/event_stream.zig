//! Owned-PULL `EventStream`, `EventEnvelope`, and canonical 11-variant `Event` tagged union.
//!
//! ## Three Promises (Ownership & Concurrency)
//! 1. **Allocate by lifetime:** Every `EventEnvelope` owns its own 16-byte
//!    `std.heap.ArenaAllocator.State` backing every string slice inside `event`.
//!    Consumers release it with one call: `envelope.deinit(gpa)`.
//! 2. **Communicate by value:** Producers transfer ownership of `EventEnvelope`
//!    into `EventStream.push(io, envelope)`. On `error.Closed`, `error.Canceled`,
//!    or OOM, the envelope is freed immediately, `dropped` is incremented, and
//!    `io.recancel()` re-arms cancellation on `error.Canceled`.
//! 3. **Join before returning:** `EventStream.deinit(io)` closes the underlying
//!    `std.Io.Queue(EventEnvelope)` and drains/frees every unread envelope via
//!    `getOneUncancelable(io)` so leaks on cancel or early `break` are impossible.

const std = @import("std");
const types = @import("types.zig");

/// Conservative default ring-buffer capacity (16–32 slots) to bound peak memory
/// against large tool outputs while absorbing disk-write bursts.
pub const default_capacity: usize = 32;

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

    pub const Kind = std.meta.Tag(@This());

    pub fn kind(self: Event) Kind {
        return std.meta.activeTag(self);
    }
};

/// Self-contained event owning the arena state that backs every slice in `event`.
pub const EventEnvelope = struct {
    arena: std.heap.ArenaAllocator.State = .{},
    event: Event,

    /// One-shot cleanup of all allocations owned by this envelope.
    pub fn deinit(self: *EventEnvelope, gpa: std.mem.Allocator) void {
        var promoted = self.arena.promote(gpa);
        promoted.deinit();
        self.* = undefined;
    }
};

/// Bounded Owned-PULL event stream backed by a caller-supplied ring buffer and
/// `std.Io.Queue(EventEnvelope)`.
///
/// Single polite blocking policy: `push` blocks via `putOne(io, envelope)` when the
/// ring is full. It is infallible to producers: on `error.Closed` or `error.Canceled`
/// it frees the envelope, increments `dropped`, and calls `io.recancel()` on cancel.
///
/// Any concurrent consumer exiting early MUST call `defer stream.close(io)` so a
/// producer blocked on a full ring unblocks immediately.
pub const EventStream = struct {
    gpa: std.mem.Allocator,
    queue: std.Io.Queue(EventEnvelope),
    dropped: std.atomic.Value(u64) = .init(0),

    pub fn init(gpa: std.mem.Allocator, buffer: []EventEnvelope) EventStream {
        std.debug.assert(buffer.len > 0);
        return .{
            .gpa = gpa,
            .queue = .init(buffer),
            .dropped = .init(0),
        };
    }

    /// Allocator used to create and free `EventEnvelope` arenas carried on this stream.
    pub fn allocator(self: *const EventStream) std.mem.Allocator {
        return self.gpa;
    }

    /// Politely pushes `envelope` onto the bounded queue, taking ownership on all paths.
    /// Infallible: on `error.Closed` or `error.Canceled`, frees `envelope`, increments
    /// `dropped`, and re-arms cancellation on `error.Canceled`.
    pub fn push(self: *EventStream, io: std.Io, envelope: EventEnvelope) void {
        self.queue.putOne(io, envelope) catch |err| {
            var owned = envelope;
            owned.deinit(self.gpa);
            _ = self.dropped.fetchAdd(1, .monotonic);
            switch (err) {
                error.Closed => {},
                error.Canceled => io.recancel(),
            }
        };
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

    /// Pulls the next `EventEnvelope` without introducing a cancelation point.
    pub fn nextUncancelable(self: *EventStream, io: std.Io) std.Io.QueueClosedError!EventEnvelope {
        return self.queue.getOneUncancelable(io);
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

    /// Number of envelopes dropped due to close, cancellation, or producer OOM.
    pub fn droppedCount(self: *const EventStream) u64 {
        return self.dropped.load(.monotonic);
    }
};
