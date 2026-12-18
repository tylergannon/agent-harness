//! Public surface of the Zig workflow library (offline rehearsal slice).
//! Import as the named `workflow` module; depends only on the named `codec`.

const std = @import("std");

pub const types = @import("types.zig");
pub const context = @import("context.zig");
pub const runtime = @import("runtime.zig");
pub const script_driver = @import("script_driver.zig");

// types.zig
pub const Outcome = types.Outcome;
pub const PreDispatchError = types.PreDispatchError;
pub const GenerateError = types.GenerateError;
pub const Role = types.Role;
pub const SessionId = types.SessionId;
pub const Access = types.Access;
pub const RoleBinding = types.RoleBinding;
pub const StepKey = types.StepKey;
pub const WireDiagnostic = types.WireDiagnostic;
pub const InvalidKind = types.InvalidKind;
pub const InvalidDetail = types.InvalidDetail;
pub const TurnResult = types.TurnResult;
pub const ReplyMode = types.ReplyMode;
pub const StartRequest = types.StartRequest;
pub const TurnRequest = types.TurnRequest;
pub const DriverReply = types.DriverReply;
pub const assertDriver = types.assertDriver;
pub const AttemptEvidence = types.AttemptEvidence;
pub const TurnEvidence = types.TurnEvidence;
pub const CleanupErrorRecord = types.CleanupErrorRecord;
pub const Inspection = types.Inspection;
pub const HoldGate = types.HoldGate;

// context.zig
pub const Entry = context.Entry;
pub const Context = context.Context;
pub const Snapshot = context.Snapshot;
pub const buildSnapshot = context.buildSnapshot;
pub const lookup = context.lookup;
pub const measurePrompt = context.measurePrompt;
pub const renderPrompt = context.renderPrompt;
pub const renderCorrectionPrompt = context.renderCorrectionPrompt;

// runtime.zig
pub const RunOptions = runtime.RunOptions;
pub const Ask = runtime.Ask;
pub const NoCheck = runtime.NoCheck;
pub const Run = runtime.Run;

// script_driver.zig
pub const ScriptProblem = script_driver.ScriptProblem;
pub const Expectation = script_driver.Expectation;
pub const ScriptDriver = script_driver.ScriptDriver;

test {
    std.testing.refAllDecls(@This());
    // The scripted driver must satisfy the same Driver contract as live drivers.
    _ = Run(ScriptDriver);
}
