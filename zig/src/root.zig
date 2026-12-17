//! Public `agent` library entrypoint (Sprint 0019).
//! Imports `codec` only — never `clap`.

pub const codec = @import("codec");
pub const types = @import("types.zig");
pub const catalog = @import("catalog.zig");
pub const config = @import("config.zig");
pub const store = @import("store.zig");
pub const proc = @import("transport/proc.zig");
pub const codex_cli = @import("providers/codex_cli.zig");
pub const session = @import("session.zig");

pub const Access = types.Access;
pub const Provider = types.Provider;
pub const Transport = types.Transport;
pub const Caller = types.Caller;
pub const Effort = types.Effort;
pub const Lifecycle = types.Lifecycle;
pub const TurnState = types.TurnState;
pub const OutcomeKind = types.OutcomeKind;
pub const SessionId = types.SessionId;
pub const NativeId = types.NativeId;
pub const Capabilities = types.Capabilities;
pub const CacheTokens = types.CacheTokens;
pub const Tokens = types.Tokens;
pub const ModelUsage = types.ModelUsage;
pub const Usage = types.Usage;
pub const Event = types.Event;
pub const TurnOutcome = types.TurnOutcome;
pub const TurnReport = types.TurnReport;
pub const CloseReport = types.CloseReport;
pub const ObserverError = types.ObserverError;
pub const EventObserver = types.EventObserver;
pub const SteerError = types.SteerError;
