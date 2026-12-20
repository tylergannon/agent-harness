//! `Workflow` module facade: ordinary Zig functions orchestrating role-bound sessions over a
//! comptime duck-typed `Driver`, with lexical scope context and a live append-only `run.jsonl`.

const core = @import("core.zig");
const driver = @import("driver.zig");
const types = @import("types.zig");

pub const journal = @import("journal.zig");

pub const Workflow = core.Workflow;
pub const max_rejected_log_bytes = core.max_rejected_log_bytes;

pub const RoleBinding = types.RoleBinding;
pub const RoleEntry = types.RoleEntry;
pub const RunOptions = types.RunOptions;
pub const ContextFilter = types.ContextFilter;
pub const PromptOptions = types.PromptOptions;
pub const GenerateOptions = types.GenerateOptions;
pub const TurnEnd = types.TurnEnd;
pub const TurnDetail = types.TurnDetail;
pub const CloseErrorRecord = types.CloseErrorRecord;
pub const OpenSessionSpec = types.OpenSessionSpec;
pub const RunEvent = types.RunEvent;

pub const ScopeError = types.ScopeError;
pub const PromptError = types.PromptError;
pub const GenerateError = types.GenerateError;
pub const DriverOpenError = types.DriverOpenError;

pub const LiveDriver = driver.LiveDriver;
pub const TapeDriver = driver.TapeDriver;
pub const TapeStep = driver.TapeStep;
pub const RecordDriver = driver.RecordDriver;
pub const DispatchRecord = driver.DispatchRecord;
