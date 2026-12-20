//! `Workflow`: ordinary Zig functions orchestrating agent sessions in lexical scopes.
//!
//! ```zig
//! const W = agent.workflow.Workflow(agent.workflow.TapeDriver, void);
//! const run = try W.Run.init(gpa, io, &tape, .{ ... }, {});
//! defer run.deinit();
//! const root = run.root();
//! try root.set("brief", brief);
//! const author = try root.session("author", .{});
//! const draft = try author.prompt(root, "Draft the blurb described in the brief.", .{});
//! run.finish(.ok);
//! ```
//!
//! See `zig/docs/workflow-and-rex.md` for the design notes.

pub const types = @import("types.zig");
pub const journal = @import("journal.zig");
pub const driver = @import("driver.zig");
const core = @import("core.zig");

pub const Workflow = core.Workflow;
pub const max_attempts = core.max_attempts;

pub const LiveDriver = driver.LiveDriver;
pub const TapeDriver = driver.TapeDriver;
pub const RecordDriver = driver.RecordDriver;

pub const RoleBinding = types.RoleBinding;
pub const RunOptions = types.RunOptions;
pub const SessionOptions = types.SessionOptions;
pub const ContextFilter = types.ContextFilter;
pub const TurnOptions = types.TurnOptions;
pub const TurnDetail = types.TurnDetail;
pub const TurnRef = types.TurnRef;
pub const TurnReport = types.TurnReport;
pub const SessionSpec = types.SessionSpec;
pub const ScopeOutcome = types.ScopeOutcome;
pub const RunOutcome = types.RunOutcome;
pub const CloseError = types.CloseError;
pub const CloseErrorKind = types.CloseErrorKind;
pub const TurnError = types.TurnError;
pub const JournalError = types.JournalError;
pub const OpenError = types.OpenError;
pub const default_idle_timeout_ms = types.default_idle_timeout_ms;
