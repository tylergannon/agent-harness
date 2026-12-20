//! Workflow value types shared by `core.zig`, `journal.zig`, and `driver.zig`.
//!
//! Role bindings, run/session/turn options, explicit verdicts, `TurnRef`, and the raw
//! `Driver` turn report. Provider-specific settings (Codex binary, `CODEX_HOME`) live in
//! `LiveDriver.Config`, never in `RoleBinding`.

const std = @import("std");
const codec = @import("codec");
const shared = @import("../types.zig");

pub const Access = shared.Access;
pub const Provider = shared.Provider;
pub const Effort = shared.Effort;
pub const Usage = shared.Usage;
pub const ModelUsage = shared.ModelUsage;
pub const OutcomeKind = shared.OutcomeKind;
pub const TurnOutcome = shared.TurnOutcome;
pub const Interruption = shared.HarnessInterruption;
pub const TurnRequest = shared.HarnessTurnRequest;
pub const CloseOptions = shared.HarnessCloseOptions;
pub const CloseResult = shared.HarnessCloseResult;

/// Default inactivity timeout for every turn (no blanket wall-clock turn timeout).
pub const default_idle_timeout_ms: u64 = 10 * std.time.ms_per_min;

/// Binds a logical workflow role to a concrete provider configuration.
pub const RoleBinding = struct {
    role: []const u8,
    provider: Provider,
    model: []const u8,
    effort: ?Effort = null,
    /// Required explicit per-turn access policy (no default).
    access: Access,
    /// Inactivity timeout with zero agent output (`null` = unlimited).
    idle_timeout_ms: ?u64 = default_idle_timeout_ms,
    /// Remote execution target. `LiveDriver` refuses it until Rex Phase 1 lands.
    host: ?[]const u8 = null,
};

pub const RunOptions = struct {
    /// Stable identifier passed to drivers in every `TurnRef`.
    run_id: []const u8,
    /// Receives `run.jsonl` (created exclusively).
    evidence_dir: []const u8,
    /// Default working directory for every session.
    workdir: []const u8,
    roles: []const RoleBinding,
    /// Upper bound on a rendered prompt (call-site text plus context sections).
    max_prompt_bytes: usize = 512 * 1024,
    /// Shared budget for one scope teardown (all children and sessions together).
    close_timeout_ms: u64 = 60_000,
};

pub const SessionOptions = struct {
    /// Overrides `RunOptions.workdir` for this session.
    workdir: ?[]const u8 = null,
};

/// Which visible context keys a turn renders. Default: every visible key.
pub const ContextFilter = union(enum) {
    all,
    none,
    only: []const []const u8,
    except: []const []const u8,

    pub fn allows(self: ContextFilter, key: []const u8) bool {
        return switch (self) {
            .all => true,
            .none => false,
            .only => |keys| contains(keys, key),
            .except => |keys| !contains(keys, key),
        };
    }

    /// Keys the caller named explicitly (each must be visible from the active scope).
    pub fn named(self: ContextFilter) []const []const u8 {
        return switch (self) {
            .all, .none => &.{},
            .only, .except => |keys| keys,
        };
    }

    fn contains(keys: []const []const u8, key: []const u8) bool {
        for (keys) |k| {
            if (std.mem.eql(u8, k, key)) return true;
        }
        return false;
    }
};

pub const TurnOptions = struct {
    context: ContextFilter = .all,
    /// Where the result (prompt text, decoded `T`, and `detail` slices) is allocated.
    /// Defaults to the `Run` arena so results outlive the scope that produced them.
    /// Override with bounded scratch storage in long loops.
    result_alloc: ?std.mem.Allocator = null,
    /// Filled on success.
    detail: ?*TurnDetail = null,
};

/// Per-turn facts for callers that want more than the result value.
pub const TurnDetail = struct {
    scope: []const u8 = "",
    session: []const u8 = "",
    generation: u32 = 0,
    attempts: u32 = 0,
    native_id: ?[]const u8 = null,
    duration_ms: u64 = 0,
    /// Billed usage summed across every attempt (including rejected ones).
    usage: Usage = .{},
};

/// Deterministic identity of one dispatched attempt, passed across the `Driver` seam.
pub const TurnRef = struct {
    run_id: []const u8,
    /// Path of the active scope the turn is attributed to (not necessarily the session owner).
    scope: []const u8,
    /// Hierarchical session path: `<owner scope path>/<role>.<n>`.
    session: []const u8,
    /// 1-based turn ordinal on this session.
    generation: u32,
    /// 1-based attempt within the turn (wire repair adds attempts).
    attempt: u32,
};

/// Everything a driver needs to open one session. Slices live as long as the `Run`.
pub const SessionSpec = struct {
    role: []const u8,
    path: []const u8,
    binding: RoleBinding,
    workdir: []const u8,
};

pub const OpenError = error{
    OutOfMemory,
    UnsupportedProvider,
    UnsupportedHost,
};

/// Errors a driver may return from `runTurn` (identical to `AgentHarness`).
pub const DriverTurnError = shared.HarnessTurnError;

/// Raw turn settlement returned by every `Driver.runTurn`. Slices live in `arena`.
pub const TurnReport = struct {
    arena: std.heap.ArenaAllocator,
    /// The provider may have seen the request (side effects possible).
    dispatched: bool,
    /// The provider acknowledged the turn.
    accepted: bool,
    interruption: Interruption = .none,
    native_id: ?[]const u8 = null,
    usage: ?Usage = null,
    outcome: TurnOutcome,

    pub fn deinit(self: *TurnReport) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const ScopeOutcome = enum { ok, failed, canceled };

pub const RunOutcome = enum { ok, failed, canceled, aborted };

pub const CloseErrorKind = enum {
    release_unconfirmed,
    timed_out,
    canceled,
    out_of_memory,
};

/// One session teardown problem, aggregated on the `Run` without masking turn outcomes.
pub const CloseError = struct {
    session: []const u8,
    kind: CloseErrorKind,
    message: ?[]const u8 = null,
};

/// Errors from `run.jsonl` writes. Pre-effect (`appendRequired`) failures block dispatch.
pub const JournalError = std.Io.File.WritePositionalError || error{
    /// A partial-write rollback failed earlier; the journal refuses further rows.
    JournalFaulted,
    /// A row could not be encoded (for example a caller-supplied path is not UTF-8).
    JournalEncode,
    OutOfMemory,
};

/// Operational errors from `prompt` and `generate`.
pub const TurnError = JournalError || codec.ResourceError || error{
    TurnFailed,
    TurnUncertain,
    InvalidSchema,
    InvalidOutput,
    SessionUncertain,
    PromptTooLarge,
    Canceled,
};
