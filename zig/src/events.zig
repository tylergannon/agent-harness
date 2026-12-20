//! Canonical 11-variant provider-neutral `Event` union and comptime inline `EventSink` helpers.
//!
//! Events are delivered inline on the provider's turn path, borrowing string slices from the
//! provider's per-line scratch arena for the duration of the `onEvent` call. Sinks that need
//! to retain strings beyond `onEvent` copy what they need into their own storage.

const std = @import("std");
const types = @import("types.zig");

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

/// No-op inline sink for callers that want to discard events explicitly.
pub const NoopEventSink = struct {
    pub fn onEvent(_: @This(), _: Event) void {}
};

/// Runtime-storable type for any comptime sink (normalizes comptime-only `@TypeOf(null)` to `void`).
pub fn SinkStorage(comptime T: type) type {
    return if (T == @TypeOf(null)) void else T;
}

/// Converts a comptime sink value into its runtime-storable representation.
pub fn toSinkStorage(sink: anytype) SinkStorage(@TypeOf(sink)) {
    return if (@TypeOf(sink) == @TypeOf(null)) {} else sink;
}

/// Returns `true` when `sink` is an active event consumer (not `void`, `null`,
/// a `null` optional, or `NoopEventSink`).
pub fn hasSink(sink: anytype) bool {
    const T = @TypeOf(sink);
    if (T == void or T == @TypeOf(null) or T == NoopEventSink or T == *NoopEventSink or T == *const NoopEventSink) {
        return false;
    }
    if (@typeInfo(T) == .optional) {
        if (sink) |inner| return hasSink(inner);
        return false;
    }
    return true;
}

/// Delivers `event` inline to `sink`, supporting `void`, `null`, optional sinks,
/// `NoopEventSink`, and any comptime sink exposing `onEvent(Event) void` or
/// `onEvent(Event) bool`.
///
/// Returns `true` to continue the turn, or `false` if the sink requested early abort.
pub fn emitEvent(sink: anytype, event: Event) bool {
    const T = @TypeOf(sink);
    if (T == void or T == @TypeOf(null) or T == NoopEventSink or T == *NoopEventSink or T == *const NoopEventSink) {
        return true;
    }
    if (@typeInfo(T) == .optional) {
        if (sink) |inner| return emitEvent(inner, event);
        return true;
    }
    const res = sink.onEvent(event);
    const R = @TypeOf(res);
    if (R == void) return true;
    if (R == bool) return res;
    @compileError("EventSink.onEvent must return void or bool, found " ++ @typeName(R));
}
