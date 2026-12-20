//! Core `Workflow` data and error types.
//!
//! Upstream harness types (`Usage`, `Access`, `Effort`, `Provider`, `WireDiagnostic`, ...) are
//! reused directly from `../types.zig` and `../agent_harness.zig`, never re-declared here.

const std = @import("std");
const codec = @import("codec");
const shared = @import("../types.zig");
const ah = @import("../agent_harness.zig");
const event_stream = @import("../event_stream.zig");

/// Concrete driver configuration a logical workflow role resolves to.
pub const RoleBinding = struct {
    provider: shared.Provider = .codex,
    model: []const u8,
    effort: ?shared.Effort = null,
    /// Required explicit per-turn access for every turn on sessions of this role.
    access: shared.Access,
    /// Remote host target (Rex Phase 1). Drivers without remote support reject non-null.
    host: ?[]const u8 = null,
    /// Overrides the driver's default provider executable.
    program: ?[]const u8 = null,
    /// Overrides the driver's default provider home directory.
    codex_home: ?[]const u8 = null,
    /// Inactivity timeout for turns of this role (`null` falls back to `RunOptions.idle_timeout_ms`).
    idle_timeout_ms: ?u64 = null,
};

pub const RoleEntry = struct { role: []const u8, binding: RoleBinding };

/// All slices are borrowed and MUST outlive the `Run`.
pub const RunOptions = struct {
    /// Directory created if missing. An existing `run.jsonl` fails with PathAlreadyExists.
    evidence_dir: []const u8,
    /// Target workspace directory handed to drivers; separate from `evidence_dir`.
    workdir: []const u8,
    roles: []const RoleEntry,
    /// Optional Owned-PULL stream receiving provider events for every turn of the run.
    events: ?*event_stream.EventStream = null,
    max_prompt_bytes: usize = 1024 * 1024,
    /// Total typed attempts per `generate` call (first try plus wire repairs).
    max_wire_repair_attempts: u32 = 3,
    /// Shared deadline for native closes. In-flight turns always drain before local teardown.
    close_timeout_ms: u64 = 15_000,
    /// Inactivity timeout per turn. `null` is unlimited: there is no blanket wall-clock cap.
    idle_timeout_ms: ?u64 = null,
};

/// Which visible lexical context keys a turn renders after the call-site prompt.
pub const ContextFilter = union(enum) {
    all,
    none,
    /// Every listed key must be visible from the active scope (`error.UnknownContextKey`).
    only: []const []const u8,
};

pub const PromptOptions = struct {
    context: ContextFilter = .all,
    /// Receives the returned prose and `detail_out` slices (default: the active scope's arena).
    result_alloc: ?std.mem.Allocator = null,
    detail_out: ?*TurnDetail = null,
};

pub const GenerateOptions = struct {
    context: ContextFilter = .all,
    /// Receives the decoded `T` and `detail_out` slices (default: the active scope's arena).
    result_alloc: ?std.mem.Allocator = null,
    detail_out: ?*TurnDetail = null,
    /// Total attempts (default `RunOptions.max_wire_repair_attempts`, floored at 1).
    max_attempts: ?u32 = null,
};

/// How one logical turn settled. `resource_error` is a local allocation or decode fault, never a wire rejection.
pub const TurnEnd = enum { completed, failed, uncertain, invalid_schema, invalid_output, resource_error };

/// Optional caller-owned turn metadata. Slices are copied into the turn's result allocator
/// (best effort: on OOM a field stays `null`, or `diagnostic.path` empty, so detail never masks the outcome).
pub const TurnDetail = struct {
    outcome: TurnEnd = .failed,
    generation: u32 = 0,
    attempts: u32 = 0,
    reason: ?[]const u8 = null,
    /// Wire diagnostic when the turn settles as `.invalid_output` (path copied).
    diagnostic: ?ah.WireDiagnostic = null,
    /// Usage of the final attempt.
    usage: ?shared.Usage = null,
};

/// A session whose native release failed or could not be confirmed during `scope.end()`.
pub const CloseErrorRecord = struct { scope: []const u8, role: []const u8, session: u32, message: []const u8 };

/// What a driver needs to lazily create one native session. Slices are borrowed for the call.
pub const OpenSessionSpec = struct { role: []const u8, binding: RoleBinding, workdir: []const u8 };

/// `InvalidContextValue`: a `setJson` value `Codec(T)` cannot encode (invalid UTF-8, non-finite float, ...).
pub const ScopeError = error{ ScopeEnded, ScopeBusy, InvalidScopeName, InvalidRole, OutOfMemory } ||
    error{ InvalidContextKey, InvalidContextValue, DuplicateContextKey };

pub const DriverOpenError = error{ UnsupportedProvider, UnsupportedHost, OutOfMemory };

/// Validation errors guarantee zero provider work. OutOfMemory may also come
/// from local result allocation or decoding after dispatch.
pub const PreDispatchError = DriverOpenError || error{ ScopeEnded, SessionOutOfScope, SessionClosed, SessionUncertain } ||
    error{ SessionBusy, UnknownContextKey, PromptTooLarge };

pub const PromptError = PreDispatchError || error{ TurnFailed, TurnUncertain };

pub const GenerateError = PromptError || codec.ResourceError || error{ InvalidSchema, InvalidOutput };

/// One `run.jsonl` lifecycle record (`type` discriminator first, then fields in declaration order).
pub const RunEvent = union(enum) {
    run_started: struct { evidence_dir: []const u8, workdir: []const u8 },
    run_ended: struct { usage: shared.Usage, close_errors: u64, dropped_close_errors: u64, log_errors: u64 },
    scope_began: struct { scope: []const u8 },
    scope_ended: struct { scope: []const u8 },
    value_set: struct { scope: []const u8, key: []const u8, bytes: u64 },
    session_created: struct { scope: []const u8, session: u32, role: []const u8 },
    session_closed: struct { scope: []const u8, session: u32, started: bool, release_confirmed: bool },
    /// Write-ahead intent: on disk before the driver is called.
    turn_started: struct { turn: TurnRef, typed: bool, prompt_bytes: u64 },
    /// `output` is the rejected provider output, lossily UTF-8-sanitized and bounded.
    turn_attempt_rejected: struct { turn: TurnRef, reason: []const u8, offset: u64, path: []const u8, output: []const u8 },
    turn_ended: struct {
        turn: TurnRef,
        outcome: TurnEnd,
        usage: ?shared.Usage = null,

        pub const json_schema = .{ .require_nullable_fields = false };
    },

    /// One attempt of one logical turn (`generation`), attributed to the active scope.
    pub const TurnRef = struct { scope: []const u8, session: u32, generation: u32, attempt: u32 };
};
