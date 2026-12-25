//! Board public facade: re-exports the cohesive board state machine (`board/core.zig`),
//! preamble formatting (`board/preamble.zig`), and seated tool definitions (`board/tools.zig`).
const core = @import("board/core.zig");
const preamble = @import("board/preamble.zig");
const tools = @import("board/tools.zig");
const text = @import("text.zig");

pub const MessageKind = core.MessageKind;
pub const TurnOutcome = core.TurnOutcome;
pub const Worktree = core.Worktree;
pub const Joined = core.Joined;
pub const Message = core.Message;
pub const TurnStarted = core.TurnStarted;
pub const TurnFinished = core.TurnFinished;
pub const Left = core.Left;
pub const Claimed = core.Claimed;
pub const Unclaimed = core.Unclaimed;
pub const Seen = core.Seen;
pub const Body = core.Body;
pub const Claim = core.Claim;
pub const Overlap = core.Overlap;
pub const ClaimResult = core.ClaimResult;
pub const UnclaimResult = core.UnclaimResult;
pub const pathsOverlap = core.pathsOverlap;
pub const BoardRecord = core.BoardRecord;
pub const CursorNotice = core.CursorNotice;
pub const validateBoardName = core.validateBoardName;
pub const runner_name = core.runner_name;
pub const validatePeerName = core.validatePeerName;
pub const inList = core.inList;
pub const recipientList = core.recipientList;
pub const primaryList = core.primaryList;
pub const routed = core.routed;
pub const overlap = core.overlap;
pub const normalizePeerName = core.normalizePeerName;
pub const normalizeRecipient = core.normalizeRecipient;
pub const mentionsPeer = core.mentionsPeer;
pub const ReadFilter = core.ReadFilter;
pub const ReadResult = core.ReadResult;
pub const LeaveResult = core.LeaveResult;
pub const WaitOptions = core.WaitOptions;
pub const PeerSnapshot = core.PeerSnapshot;
pub const UnseatedPoster = core.UnseatedPoster;
pub const FoldResult = core.FoldResult;
pub const Board = core.Board;
pub const Lifecycle = core.Lifecycle;
pub const listBoards = core.listBoards;
pub const addressedTo = core.addressedTo;
pub const owedTo = core.owedTo;

pub const PostAnswer = preamble.PostAnswer;
pub const LiteralCommand = preamble.LiteralCommand;
pub const PreambleOptions = preamble.PreambleOptions;
pub const conventions = preamble.conventions;
pub const PreambleResult = preamble.PreambleResult;
pub const formatAgentCmd = preamble.formatAgentCmd;
pub const formatPreamble = preamble.formatPreamble;

pub const ToolReply = tools.ToolReply;
pub const PostArgs = tools.PostArgs;
pub const ReadArgs = tools.ReadArgs;
pub const SeatTools = tools.SeatTools;
pub const writeToolMessage = tools.writeToolMessage;
pub const HistoryPage = tools.HistoryPage;
pub const historyPage = tools.historyPage;

pub const truncateUtf8Prefix = text.truncateUtf8Prefix;
pub const shellQuote = text.shellQuote;
