//! Store-free `AgentHarness` closed tagged union over supported upstream AI harnesses.
//!
//! Zero `~/.agent/` disk files, zero VTables, and zero imports of
//! `config.zig`, `store.zig`, or `catalog.zig`.
//!
//! Exposes a single raw `runTurn(io, gpa, req, sink)` seam delivering canonical `Event`s
//! inline to any comptime `EventSink` (or `null`/`void`/`NoopEventSink`). Typed `Codec(T)`
//! decoding lives above this seam (e.g. in `Workflow`) after raw usage is recorded.

const std = @import("std");
const types = @import("types.zig");
const events = @import("events.zig");
const codex_cli = @import("providers/codex_cli.zig");

pub const Access = types.Access;
pub const Capabilities = types.Capabilities;
pub const Continuation = types.Continuation;
pub const Term = types.Term;
pub const Usage = types.Usage;
pub const ModelUsage = types.ModelUsage;
pub const TurnOutcome = types.TurnOutcome;
pub const OutcomeKind = types.OutcomeKind;
pub const Event = events.Event;
pub const NoopEventSink = events.NoopEventSink;
pub const CodexCli = codex_cli.CodexCli;
pub const CodexCliOptions = codex_cli.CodexCliOptions;

pub const TurnError = types.HarnessTurnError;
pub const Interruption = types.HarnessInterruption;
pub const TurnRequest = types.HarnessTurnRequest;
pub const TurnReport = types.HarnessTurnReport;
pub const CloseOptions = types.HarnessCloseOptions;
pub const CloseResult = types.HarnessCloseResult;

/// Closed tagged union over supported upstream AI harnesses (never contains `tape`).
pub const AgentHarness = union(enum) {
    codex_exec: CodexCli,

    pub fn initCodexExec(gpa: std.mem.Allocator, opts: CodexCliOptions) std.mem.Allocator.Error!AgentHarness {
        return .{ .codex_exec = try CodexCli.init(gpa, opts) };
    }

    pub fn deinit(self: *AgentHarness) void {
        switch (self.*) {
            .codex_exec => |*c| c.deinit(),
        }
        self.* = undefined;
    }

    /// Remains true even if constructing the report failed after dispatch.
    pub fn isUncertain(self: *const AgentHarness) bool {
        return switch (self.*) {
            .codex_exec => |*c| c.isUncertain(),
        };
    }

    pub fn isClosed(self: *const AgentHarness) bool {
        return switch (self.*) {
            .codex_exec => |*c| c.isClosed(),
        };
    }

    pub fn capabilities(self: *const AgentHarness) Capabilities {
        return switch (self.*) {
            .codex_exec => |*c| c.capabilities(),
        };
    }

    /// Returns a borrowed `Continuation` whose slices point into `self`.
    /// Valid only until the next `runTurn` or `deinit()`.
    /// Use `cloneContinuation` to obtain an owned copy that survives mutations or `deinit()`.
    pub fn continuation(self: *const AgentHarness) Continuation {
        return switch (self.*) {
            .codex_exec => |*c| c.continuation(),
        };
    }

    /// Clones the current `Continuation` into `alloc`.
    pub fn cloneContinuation(
        self: *const AgentHarness,
        alloc: std.mem.Allocator,
    ) std.mem.Allocator.Error!types.Continuation {
        return self.continuation().clone(alloc);
    }

    /// Runs one raw turn on the underlying upstream harness, delivering events inline to `sink`.
    /// Returns `error.SessionClosed` after `close()` and `error.SessionUncertain` after an
    /// `.uncertain` turn or post-dispatch error.
    pub fn runTurn(
        self: *AgentHarness,
        io: std.Io,
        gpa: std.mem.Allocator,
        req: TurnRequest,
        sink: anytype,
    ) TurnError!TurnReport {
        return switch (self.*) {
            .codex_exec => |*c| c.runTurn(io, gpa, req, sink),
        };
    }

    pub fn close(
        self: *AgentHarness,
        io: std.Io,
        opts: CloseOptions,
    ) std.mem.Allocator.Error!CloseResult {
        return switch (self.*) {
            .codex_exec => |*c| c.close(io, opts),
        };
    }
};
