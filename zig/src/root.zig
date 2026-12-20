//! Public `agent` library entrypoint.
//! Imports `codec` only — never `clap`.

pub const codec = @import("codec");
pub const types = @import("types.zig");
pub const os = @import("os.zig");
pub const event_stream = @import("event_stream.zig");
pub const catalog = @import("catalog.zig");
pub const config = @import("config.zig");
pub const store = @import("store.zig");
pub const proc = @import("transport/proc.zig");
pub const codex_cli = @import("providers/codex_cli.zig");
pub const agent_harness = @import("agent_harness.zig");
pub const session = @import("session.zig");
pub const workflow = @import("workflow/root.zig");

// Core value types
pub const Access = types.Access;
pub const Provider = types.Provider;
pub const Transport = types.Transport;
pub const Caller = types.Caller;
pub const Effort = types.Effort;
pub const Lifecycle = types.Lifecycle;
pub const TurnState = types.TurnState;
pub const OutcomeKind = types.OutcomeKind;
pub const Term = types.Term;
pub const SessionId = types.SessionId;
pub const NativeId = types.NativeId;
pub const Continuation = types.Continuation;
pub const Capabilities = types.Capabilities;
pub const CacheTokens = types.CacheTokens;
pub const Tokens = types.Tokens;
pub const ModelUsage = types.ModelUsage;
pub const Usage = types.Usage;
pub const TurnOutcome = types.TurnOutcome;
pub const TurnReport = types.TurnReport;
pub const CloseStopReason = types.CloseStopReason;
pub const CloseReport = types.CloseReport;
pub const SteerError = types.SteerError;

// Owned-PULL EventStream surface
pub const EventStream = event_stream.EventStream;
pub const EventEnvelope = event_stream.EventEnvelope;
pub const Event = event_stream.Event;
pub const NativeRef = event_stream.NativeRef;
pub const StepStatus = event_stream.StepStatus;
pub const Severity = event_stream.Severity;
pub const PushStatus = event_stream.PushStatus;

// Store-free AgentHarness surface
pub const AgentHarness = agent_harness.AgentHarness;
pub const CodexCliOptions = agent_harness.CodexCliOptions;
pub const HarnessTurnRequest = agent_harness.TurnRequest;
pub const HarnessTurnReport = agent_harness.TurnReport;
pub const HarnessTurnError = agent_harness.TurnError;
pub const HarnessInterruption = agent_harness.Interruption;
pub const TypedTurnReport = agent_harness.TypedTurnReport;
pub const TypedTurnOutcome = agent_harness.TypedTurnOutcome;
pub const TypedTurnError = agent_harness.TypedTurnError;
pub const WireDiagnostic = agent_harness.WireDiagnostic;
pub const HarnessCloseOptions = agent_harness.CloseOptions;
pub const HarnessCloseResult = agent_harness.CloseResult;

// Configuration & selection surface
pub const UserConfig = config.UserConfig;
pub const LoadedConfig = config.LoadedConfig;
pub const SelectRequest = config.SelectRequest;
pub const TurnAccessRequest = config.TurnAccessRequest;
pub const ResolveAccessError = config.ResolveAccessError;
pub const Selection = config.Selection;
pub const Explanation = config.Explanation;

// Durable SessionStore shim surface
pub const SessionStore = session.SessionStore;
pub const Session = session.Session;
pub const CodexOptions = session.CodexOptions;
pub const StartOptions = session.StartOptions;
pub const ResumeOptions = session.ResumeOptions;
pub const EffortAssertion = session.EffortAssertion;
pub const TurnOptions = session.TurnOptions;
pub const TurnMeta = session.TurnMeta;
pub const CloseOptions = session.CloseOptions;
pub const SessionError = session.SessionError;

// Workflow orchestration surface (comptime duck-typed `Driver`)
pub const Workflow = workflow.Workflow;
pub const RoleBinding = workflow.RoleBinding;
pub const RoleEntry = workflow.RoleEntry;
pub const RunOptions = workflow.RunOptions;
pub const LiveDriver = workflow.LiveDriver;
pub const TapeDriver = workflow.TapeDriver;
pub const TapeStep = workflow.TapeStep;
pub const RecordDriver = workflow.RecordDriver;
