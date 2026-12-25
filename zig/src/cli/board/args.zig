//! `agent board` argument parsing, flag applicability, usage errors, and help text.
const std = @import("std");
const agent = @import("agent");
const store = @import("../store.zig");
const options = @import("../options.zig");
const output_mod = @import("../output.zig");
const errors = @import("../errors.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const escaped = std.ascii.hexEscape;

const Options = options.Options;
const optionValue = options.optionValue;
const duration = options.duration;
const peerName = options.peerName;
const recipientName = options.recipientName;
const boardName = options.boardName;
const name_rule = options.name_rule;
const toonLine = output_mod.toonLine;
const Output = output_mod.Output;
const parseForTest = options.parseForTest;
const fail = errors.fail;

pub fn usage(out: *Output, writer: *Io.Writer, json: bool, message: []const u8, help_text: []const u8) error{BoardUsage} {
    writeBoardUsageError(writer, json, message, help_text) catch {};
    out.reported = true;
    return error.BoardUsage;
}

pub const board_help =
    \\Usage: agent board [COMMAND] [options]  Coordinate agents via message boards
    \\
    \\Run `agent board` with no arguments to see live boards (or $AGENT_BOARD status).
    \\Run `agent board COMMAND --help` for focused flags, defaults, and examples.
    \\
    \\Commands:
    \\  list [--active | --all] [--recent N] Active across worktrees, --all includes archives
    \\  post [--as NAME] [--print-seq] [--to NAMES|all] [--cc NAMES] [--kind KIND] [--reply-to SEQ] [--await KIND [--all-of NAMES] [--timeout TIME]] TEXT|-
    \\                                       Post a message (single-quote or use - for stdin)
    \\  read [--as NAME] [--history [--before SEQ] | --unread | --after SEQ | --last N | --seqs A,B-C] [--for NAME] [--from NAME] [--kind KIND] [--all-events] [--limit N] [--full]
    \\                                       Read messages (list: limit 50, 1200B previews; --seqs and --full print whole bodies)
    \\  wait [--as NAME] [--unread | --after SEQ | --reply-to SEQ [--all-of A,B]] [--for NAME | --wake-for NAME] [--until-idle] [--from NAME] [--kind KIND] [--timeout TIME] [--full]
    \\                                       Block until mail arrives, a message is answered or the board goes idle
    \\  ack --as NAME (--seqs A,B-C | --all) Mark messages as seen without reading them
    \\  join --as NAME [--role ROLE] [--workdir DIR]
    \\                                       Take a seat from a session the harness did not start
    \\  status                               Show peers, what running ones are doing, the runner, worktrees and claims
    \\  mcp --as NAME                        Serve board tools on stdio. Interactive seats can wait and check status
    \\  run [--max-turns N] [--notify NAME] [--check-in TIME --council NAMES] [--detach] | --stop [--drain [--timeout TIME]]
    \\                                       Wake seated peers when mail is addressed to them
    \\  claim [--as NAME] PATH...            Declare that NAME is working on files or directories
    \\  unclaim [--as NAME] [PATH...]        Release those claims, or all of NAME's with no PATH
    \\  leave [--as NAME] [--reason TEXT] [--close] [--force]
    \\                                       Give up a seat idempotently (optionally close session)
    \\  close [--reason TEXT]                Retire seats and archive history, or list blockers
    \\  reopen                              Accept new mail and peers without replaying history
    \\
    \\Every command takes --state-dir DIR. All but mcp take --json. All but list take --board NAME.
    \\Use --to a,b to request action, --cc c,d for passive mail, --to all to
    \\broadcast. Plain posts are log only. A reply defaults to the author.
    \\Mentions in text do not address anyone.
    \\KIND is brief, note (default), question, answer, review, handoff or done.
    \\--board defaults to AGENT_BOARD, --as to AGENT_PEER (post: then coordinator),
    \\and --state-dir to AGENT_STATE_DIR.
    \\A read or wait made --as a seated peer marks what it printed in full as seen;
    \\read --unread then returns only what that peer has yet to see, and
    \\wait --unread blocks until there is something.
    \\A seated peer reads and waits on unread mail by default. An observer's wait returns at
    \\once if any message already matches. wait --reply-to SEQ blocks until
    \\everyone SEQ was sent to has replied, and prints who has.
    \\wait exits with 3 when what it waited for did not come: on timeout (units
    \\s, m, h), an idle board, or replies that can no longer arrive. Usage
    \\errors exit with 2.
    \\
    \\Examples:
    \\  agent board post --board parser --to lexer,tests --cc lead --kind brief --await review 'Review this build.'
    \\  agent board read --board parser --for reviewer --after 3
    \\  agent board wait --board parser --for coordinator --after 7 --timeout 10m --json
    \\
;

pub fn boardSubcommandHelp(verb: BoardVerb) []const u8 {
    return switch (verb) {
        .home, .help => board_help,
        .list =>
        \\Usage: agent board list [--active | --all] [--recent N] [--state-dir DIR] [--json]
        \\
        \\List boards with message counts, active peer counts, head seq and the time
        \\(UTC) of the last record. By name unless --recent is given.
        \\
        \\Flags:
        \\  --active          Active boards across worktrees (default)
        \\  --all             Include inactive and archived boards
        \\  --recent N        Only the N most recently active boards, newest first
        \\  --state-dir DIR   State root (default: $AGENT_STATE_DIR, then ~/.agent)
        \\  --json            Print {"boards":[...]} JSON object of the names kept
        \\
        \\Examples:
        \\  agent board list --active
        \\  agent board list --recent 10
        \\  agent board list --json
        \\
        ,
        .reopen =>
        \\Usage: agent board reopen --board NAME [--json] [--state-dir DIR]
        \\
        \\Allow new seats and messages on an archived board. History stays available.
        \\Former seats do not return and earlier mail is not redelivered.
        ,
        .close =>
        \\Usage: agent board close --board NAME [options]
        \\
        \\Close every seat on a board in one step: each peer's session is closed,
        \\its --worktree checkout and branch are removed, its claims are released
        \\and it leaves. Read and status still work. Use board reopen to resume.
        \\
        \\Every seat is checked first, and nothing is closed unless all of them
        \\pass. The command lists every blocker and exits 1 when
        \\  - a runner is live (first: agent board run --board NAME --stop --drain)
        \\  - a peer's turn is still running
        \\  - a peer's worktree holds uncommitted or unmerged work
        \\There is no --force here. To discard one peer's work, use
        \\agent board leave --as PEER --close --force, then close again.
        \\Repeating close on a closed board exits 0 and changes nothing.
        \\A peer's own turn cannot close its board; the operator runs this.
        \\
        \\Flags:
        \\  --board NAME      Target board (default: $AGENT_BOARD)
        \\  --reason TEXT     Reason recorded in the archive (default: board closed)
        \\  --json            Print the same receipt as one JSON object
        \\  --state-dir DIR   State root (default: $AGENT_STATE_DIR, then ~/.agent)
        \\
        \\Examples:
        \\  agent board close --board parser
        \\  agent board close --board parser --reason 'sprint 4 merged' --json
        \\
        ,
        .post =>
        \\Usage: agent board post [options] TEXT|-
        \\
        \\One post, one thread. Bare posts stay in the log. @mentions are text.
        \\A reply goes to the author unless --to redirects it. --cc adds copies.
        \\Use single quotes or pass - for Markdown from stdin.
        \\
        \\Flags:
        \\  --board NAME      Target board (default: $AGENT_BOARD)
        \\  --as NAME         Sender name (default: $AGENT_PEER, then coordinator)
        \\  --to NAMES|all    Request action from comma-separated peers or everyone
        \\  --cc NAMES        Passive inbox copies. Keep names distinct from --to
        \\                    A runner can wake primary recipients, never copies
        \\  --kind KIND       brief, note (default), question, answer, review, handoff, or done
        \\  --reply-to SEQ    Sequence number this message replies to (>= 1)
        \\  --await KIND      Print a resume command, then collect linked replies of KIND
        \\                    from every named recipient. Use --to all --all-of A,B
        \\                    for a broadcast. Required respondents must be seated.
        \\  --timeout TIME    Limit this collection (default 5m). Incomplete exits 3.
        \\                    Without a timeout, returns early if a required idle peer
        \\                    needs a runner and none is active. Counts hosted primary
        \\                    recipients separately from required replies or actual turns.
        \\  --print-seq       Print only the new message number for use with --reply-to
        \\  --json            Print the stored BoardRecord JSON line
        \\  --state-dir DIR   State root (default: $AGENT_STATE_DIR, then ~/.agent)
        \\
        \\Examples:
        \\  agent board post --board parser --to lexer,tests --cc lead --kind brief 'Review this build.'
        \\  agent board post --board parser --reply-to 7 --cc lead --kind review - <<'BODY'
        \\Tests pass for `read` and `wait`.
        \\BODY
        \\  printf '%s' "$body" | agent board post --board parser --to all -
        \\
        ,
        .read =>
        \\Usage: agent board read [options]
        \\
        \\A seated reader gets whole unread mail. Use --history to browse all
        \\messages without acknowledging. Page with --before SEQ and --limit N
        \\(default 12). Use --seqs for full messages or events.
        \\The list view caps at 50 messages and shows 1200-byte previews. --full and
        \\--seqs print each message whole, as a header line and then its text.
        \\--json emits JSONL + cursor (--seqs: + head), or a single history page.
        \\Read --as a seated peer, every message printed whole is marked seen for it.
        \\
        \\Flags:
        \\  --board NAME      Target board (default: $AGENT_BOARD)
        \\  --as NAME         Who is reading (default: $AGENT_PEER)
        \\  --unread          Only messages for the reader that it has yet to see
        \\  --after SEQ       Only records with seq > SEQ (default: 0)
        \\  --last N          Return only the last N matching messages (oldest-first)
        \\  --seqs A,B-C      Read exact sequence numbers/ranges, untruncated by default
        \\  --for NAME        Inbox for NAME: direct, copies and broadcasts
        \\  --from NAME       Only records sent by NAME
        \\  --kind KIND       Filter by brief, note, question, answer, review, handoff, or done
        \\  --all-events      Include joined, turn_started, turn_finished, and left events
        \\  --limit N         Return at most N records (cursor stops at the Nth record)
        \\  --full            Disable default 50-record limit and 1200-byte body truncation
        \\  --json            Print JSONL records followed by {"type":"cursor","seq":N}
        \\  --state-dir DIR   State root (default: $AGENT_STATE_DIR, then ~/.agent)
        \\
        \\Examples:
        \\  agent board read --board parser --as reviewer --unread
        \\  agent board read --board parser --for reviewer --after 4
        \\  agent board read --board parser --last 10
        \\  agent board read --board parser --seqs 4,6-8
        \\
        ,
        .wait =>
        \\Usage: agent board wait [options]
        \\
        \\Wait for mail, for the replies to one message, or for the board to go idle.
        \\A seated peer that names nothing else waits on its own unread mail.
        \\With --as NAME --after SEQ, watch all later posts except your own.
        \\An observer's wait (--after, --for, --wake-for) returns at once if any
        \\message already matches.
        \\
        \\--reply-to N resumes an --await request with its saved kind and names.
        \\Otherwise it waits until each peer #N was sent to has replied to it, and
        \\prints who has: replied, running, pending (not yet delivered, or an
        \\interactive seat), silent (had #N, turn over, no reply), failed or left.
        \\Questions interrupt instead of counting unless --kind question was requested.
        \\Saved rounds replay all replies. Else add --full to see replies already read.
        \\A wrong_kind reply stays unread and does not count. Inspect its wrong_seq
        \\with board read --seqs N. A wait ends early when no turn is left
        \\that could send the rest, or when someone asks the waiter a question.
        \\
        \\Exits 0 only when what was waited for arrived. Exits 3 otherwise, and the
        \\first line says why: timed out, unanswered, interrupted or idle.
        \\
        \\Flags:
        \\  --board NAME      Target board (default: $AGENT_BOARD)
        \\  --as NAME         Who is waiting (default: $AGENT_PEER)
        \\  --unread          Wake when the waiter has a message it has yet to see, and
        \\                    return those. Needs no --after; with one, only later messages count
        \\  --after SEQ       Only records with seq > SEQ (default: 0)
        \\  --for NAME        Wake and return mail for NAME (direct, cc, broadcast)
        \\  --wake-for NAME   Wake on messages for NAME, but return ALL messages since --after
        \\  --reply-to SEQ    Wait for the replies to message SEQ
        \\  --all-of A,B      With --reply-to: the peers that must each reply (default:
        \\                    the peers SEQ was sent to, or any one reply to a broadcast)
        \\  --until-idle      Also stop once no turn is running and the runner has none
        \\                    to start. Quiet is not agreement: read what came back
        \\  --from NAME       Only records sent by NAME
        \\  --kind KIND       Filter by brief, note, question, answer, review, handoff, or done
        \\  --timeout TIME    Stop waiting after TIME (units: s, m, h; default: none)
        \\  --full            With --reply-to, include replies already read
        \\  --json            Print JSONL records followed by {"type":"cursor","seq":N}
        \\  --state-dir DIR   State root (default: $AGENT_STATE_DIR, then ~/.agent)
        \\
        \\Examples:
        \\  agent board wait --board parser --as reviewer --timeout 10m
        \\  agent board wait --board parser --as lead --reply-to 12 --timeout 10m
        \\  agent board wait --board parser --as lead --reply-to 12 --all-of qa,docs --kind review --until-idle --timeout 10m
        \\  agent board wait --board parser --wake-for reviewer --after 7 --timeout 10m
        \\  agent board wait --board parser --for coordinator --after 7 --timeout 10m --json
        \\
        ,
        .ack =>
        \\Usage: agent board ack [options]
        \\
        \\Mark messages as seen by a seated peer without reading them, so they are
        \\not offered to it again. Reading a message whole or replying to it already
        \\does this.
        \\
        \\Flags:
        \\  --board NAME      Target board (default: $AGENT_BOARD)
        \\  --as NAME         Peer name (default: $AGENT_PEER)
        \\  --seqs A,B-C      Sequence numbers or ranges to mark
        \\  --all             Mark every unread message for the peer
        \\  --json            Print {"board","peer","acked":[...],"unread":N}
        \\  --state-dir DIR   State root (default: $AGENT_STATE_DIR, then ~/.agent)
        \\
        \\Examples:
        \\  agent board ack --board parser --as reviewer --seqs 4,6-8
        \\  agent board ack --board parser --as reviewer --all
        \\
        ,
        .join =>
        \\Usage: agent board join [options]
        \\
        \\Take a seat on a board from a session the harness did not start, such as
        \\the one you are typing in. The seat shows as interactive. Other peers reach
        \\it by posting; it cannot be given a turn with --to. Joining a name you
        \\already hold changes nothing.
        \\
        \\Flags:
        \\  --board NAME      Target board (default: $AGENT_BOARD)
        \\  --as NAME         Seat name (default: $AGENT_PEER)
        \\  --role ROLE       What this seat does, shown to teammates
        \\  --workdir DIR     Where this seat works (default: the current directory)
        \\  --json            Print the joined BoardRecord JSON line
        \\  --state-dir DIR   State root (default: $AGENT_STATE_DIR, then ~/.agent)
        \\
        \\Examples:
        \\  agent board join --board parser --as coordinator --role coordinator
        \\
        ,
        .status =>
        \\Usage: agent board status [options]
        \\
        \\Show head seq, message count, the runner, seated peer states and unseated
        \\posters on a board. A running peer shows how long its turn has run and its
        \\last step. States: running, idle, interrupted, interactive, closed, left.
        \\Each peer shows its role and how many messages it has yet to read.
        \\Runner turns are global. Used counts automatic starts since the last
        \\interactive or unseated message. Total counts them across board history.
        \\Peers seated with --worktree are listed with their branch, path, commits
        \\not yet merged (ahead) and uncommitted paths (dirty). Declared claims are
        \\listed by holder.
        \\
        \\Flags:
        \\  --board NAME      Target board (default: $AGENT_BOARD)
        \\  --json            Print BoardStatus JSON object
        \\  --state-dir DIR   State root (default: $AGENT_STATE_DIR, then ~/.agent)
        \\
        \\Examples:
        \\  agent board status --board parser
        \\  agent board status --board parser --json
        \\
        ,
        .claim =>
        \\Usage: agent board claim [options] PATH...
        \\
        \\Declare that a peer is working on files or directories. A claim is a note
        \\for the other peers: nothing enforces it. A path that overlaps another
        \\peer's claim is still recorded, and the holder is named in the output.
        \\Claims show in board status and end when the holder leaves the board.
        \\
        \\Flags:
        \\  --board NAME      Target board (default: $AGENT_BOARD)
        \\  --as NAME         Holder (default: $AGENT_PEER, then coordinator)
        \\  --json            Emit JSON
        \\  --state-dir DIR   State root directory
        \\
        \\PATH is relative to the current directory and need not exist yet. Inside
        \\Git it is stored relative to the repository, so it means the same file in
        \\every worktree.
        \\
        \\Examples:
        \\  agent board claim --board parser --as builder src/tokenizer/ src/lex.zig
        \\
        ,
        .unclaim =>
        \\Usage: agent board unclaim [options] [PATH...]
        \\
        \\Release claims. With no PATH, release every claim the holder has on the board.
        \\
        \\Flags:
        \\  --board NAME      Target board (default: $AGENT_BOARD)
        \\  --as NAME         Holder (default: $AGENT_PEER, then coordinator)
        \\  --json            Emit JSON
        \\  --state-dir DIR   State root directory
        \\
        \\Examples:
        \\  agent board unclaim --board parser --as builder src/lex.zig
        \\  agent board unclaim --board parser --as builder
        \\
        ,
        .run =>
        \\Usage: agent board run [options]
        \\
        \\Start turns for idle harness peers with actionable mail. CCs and interactive
        \\seats never start turns. Each peer runs one turn at a time. Failed mail is
        \\reported once and held for manual review. One runner per board.
        \\
        \\Flags:
        \\  --board NAME      Target board (default: $AGENT_BOARD)
        \\  --max-turns N     Global automatic turns per interactive or unseated
        \\                    message (default 30). Restarting does not reset usage
        \\  --notify NAME     Copy failures and budget notices to NAME without a
        \\                    wake (default coordinator)
        \\  --check-in TIME   At intervals (e.g. 5m), request a review only for new
        \\                    non-council posts or finished turns. No catch-up bursts
        \\  --council A,B     Seated reviewers for --check-in. Both flags required
        \\                    together. Reviews use the same automatic turn budget
        \\  --detach          Run in the background and print the runner's pid
        \\  --stop            Stop scheduling. Active turns continue and mail stays
        \\  --drain           With --stop, wait for active turns to finish
        \\  --timeout TIME    Bound the drain only. Active turns continue on timeout
        \\  --json            Print the receipt of --detach or --stop as JSON
        \\  --state-dir DIR   State root (default: $AGENT_STATE_DIR, then ~/.agent)
        \\
        \\Examples:
        \\  agent board run --board parser --detach
        \\  agent board run --board parser --notify lead --check-in 5m --council qa,lead
        \\  agent board run --board parser --stop --drain
        \\
        ,
        .mcp =>
        \\Usage: agent board mcp --board NAME --as NAME [--state-dir DIR]
        \\
        \\Serve a single seat over stdio MCP:
        \\board_post and board_read. Interactive seats also get board_wait and
        \\board_status. board_wait accepts reply_to, all_of, kind, until_idle and
        \\timeout_seconds (0 to 30, default 0). It never acknowledges mail. Use
        \\board_read to acknowledge. This connection is serial. Prefer the CLI
        \\for long waits. No install is required.
        \\
        \\Join once in a shell, then configure your client to run the second line:
        \\  agent board join --board parser --as lead
        \\  agent board mcp --board parser --as lead
        \\
        ,
        .leave =>
        \\Usage: agent board leave [options]
        \\
        \\Give up a board seat so its name can be reused, and release the name's
        \\claims, seated or not. Idempotent: repeating leave, or leaving a board you
        \\never joined, posted or claimed on, exits 0 without modifying the log.
        \\
        \\Flags:
        \\  --board NAME      Target board (default: $AGENT_BOARD)
        \\  --as NAME         Peer name (default: $AGENT_PEER)
        \\  --reason TEXT     Optional departure reason
        \\  --close           Close the peer's active session before leaving. Required
        \\                    for a peer seated with --worktree: its worktree and
        \\                    branch are removed once the branch is merged and clean
        \\  --force           With --close, remove a worktree that still holds
        \\                    uncommitted or unmerged work
        \\  --json            Print the left BoardRecord JSON (or noop JSON if not seated)
        \\  --state-dir DIR   State root (default: $AGENT_STATE_DIR, then ~/.agent)
        \\
        \\Examples:
        \\  agent board leave --board parser --as reviewer --close --reason 'done'
        \\  agent board leave --board parser --as reviewer --json
        \\
        ,
    };
}

pub const BoardVerb = enum(u8) { home, help, list, post, read, wait, ack, join, status, claim, unclaim, leave, close, reopen, run, mcp };

pub const BoardOption = enum {
    @"--state-dir",
    @"--json",
    @"--board",
    @"--as",
    @"--to",
    @"--kind",
    @"--cc",
    @"--await",
    @"--history",
    @"--before",
    @"--print-seq",
    @"--reply-to",
    @"--after",
    @"--for",
    @"--wake-for",
    @"--all-of",
    @"--until-idle",
    @"--from",
    @"--all-events",
    @"--limit",
    @"--last",
    @"--seqs",
    @"--full",
    @"--timeout",
    @"--reason",
    @"--close",
    @"--force",
    @"--max-turns",
    @"--notify",
    @"--check-in",
    @"--council",
    @"--drain",
    @"--detach",
    @"--stop",
    @"--unread",
    @"--all",
    @"--role",
    @"--workdir",
    @"--active",
    @"--recent",

    fn appliesTo(self: BoardOption, verb: BoardVerb) bool {
        return switch (self) {
            .@"--state-dir", .@"--json" => true,
            .@"--board" => verb != .list,
            .@"--as" => switch (verb) {
                .post, .read, .wait, .ack, .join, .claim, .unclaim, .leave, .mcp => true,
                else => false,
            },
            .@"--await", .@"--print-seq", .@"--cc", .@"--to" => verb == .post,
            .@"--reply-to" => verb == .post or verb == .wait,
            .@"--kind" => verb == .post or verb == .read or verb == .wait,
            .@"--after", .@"--for", .@"--from" => verb == .read or verb == .wait,
            .@"--history", .@"--before", .@"--all-events", .@"--limit", .@"--last" => verb == .read,
            .@"--unread" => verb == .read or verb == .wait,
            .@"--seqs" => verb == .read or verb == .ack,
            .@"--full" => verb == .read or verb == .wait,
            .@"--timeout" => verb == .post or verb == .wait or verb == .run,
            .@"--all-of" => verb == .wait or verb == .post,
            .@"--wake-for", .@"--until-idle" => verb == .wait,
            .@"--reason" => verb == .leave or verb == .close,
            .@"--close", .@"--force" => verb == .leave,
            .@"--active", .@"--recent" => verb == .list,
            .@"--max-turns", .@"--notify", .@"--check-in", .@"--council", .@"--detach", .@"--stop", .@"--drain" => verb == .run,
            .@"--all" => verb == .ack or verb == .list,
            .@"--role", .@"--workdir" => verb == .join,
        };
    }

    fn validFlagsFor(verb: BoardVerb) []const u8 {
        return switch (verb) {
            .list => "--all, --active, --recent, --state-dir, --json",
            .reopen => "--board, --state-dir, --json",
            .close => "--board, --reason, --json, --state-dir",
            .post => "--await, --all-of, --timeout, --board, --as, --to, --cc, --kind, --reply-to, --print-seq, --json, --state-dir",
            .read => "--history, --before, --board, --as, --unread, --after, --last, --seqs, --for, --from, --kind, --all-events, --limit, --full, --json, --state-dir",
            .wait => "--board, --as, --unread, --after, --for, --wake-for, --reply-to, --all-of, --until-idle, --from, --kind, --timeout, --full, --json, --state-dir",
            .ack => "--board, --as, --seqs, --all, --json, --state-dir",
            .join => "--board, --as, --role, --workdir, --json, --state-dir",
            .status => "--board, --json, --state-dir",
            .claim, .unclaim => "--board, --as, --json, --state-dir",
            .leave => "--board, --as, --reason, --close, --force, --json, --state-dir",
            .run => "--board, --max-turns, --notify, --check-in, --council, --detach, --stop, --drain, --timeout, --json, --state-dir",
            .mcp => "--board, --as, --state-dir",
            .home, .help => "--state-dir, --json, --help",
        };
    }

    fn ownerVerbs(self: BoardOption) []const u8 {
        return switch (self) {
            .@"--state-dir", .@"--json" => "all board commands",
            .@"--board" => "post, read, wait, ack, join, status, claim, unclaim, leave, close, reopen, run, mcp",
            .@"--as" => "post, read, wait, ack, join, claim, unclaim, leave, mcp",
            .@"--await", .@"--print-seq", .@"--cc", .@"--to" => "post",
            .@"--reply-to" => "post, wait",
            .@"--kind" => "post, read, wait",
            .@"--after", .@"--for", .@"--from" => "read, wait",
            .@"--history", .@"--before", .@"--all-events", .@"--limit", .@"--last" => "read",
            .@"--unread" => "read, wait",
            .@"--seqs" => "read, ack",
            .@"--full" => "read, wait",
            .@"--timeout" => "post, wait, run",
            .@"--all-of" => "post, wait",
            .@"--wake-for", .@"--until-idle" => "wait",
            .@"--reason" => "leave, close",
            .@"--close", .@"--force" => "leave",
            .@"--active", .@"--recent" => "list",
            .@"--max-turns", .@"--notify", .@"--check-in", .@"--council", .@"--detach", .@"--stop", .@"--drain" => "run",
            .@"--all" => "ack, list",
            .@"--role", .@"--workdir" => "join",
        };
    }
};

pub const BoardUsageError = struct {
    err: anyerror,
    message: []const u8,
    help: []const u8,
    json: bool = false,
};

pub fn boardUnknownFlagHint(name: []const u8) ?[]const u8 {
    if (eql(u8, name, "--since")) return "use '--after' instead of '--since'";
    if (eql(u8, name, "--peer")) return "use '--as' (sender/seat), '--to' (recipient), or '--for' (inbox) instead of '--peer'";
    if (eql(u8, name, "--message") or eql(u8, name, "--text") or eql(u8, name, "--body"))
        return "pass the message as a single-quoted positional argument or '-' for stdin";
    if (eql(u8, name, "--channel") or eql(u8, name, "--room")) return "use '--board' instead";
    if (eql(u8, name, "--all")) return "use '--all-events' on 'board read' or '--to all' on 'board post'";
    if (eql(u8, name, "--follow") or eql(u8, name, "--watch")) return "use 'agent board wait' to wait for new messages";
    if (eql(u8, name, "--path") or eql(u8, name, "--paths") or eql(u8, name, "--file")) return "pass paths as positional arguments to 'board claim'";
    return null;
}

pub fn boardUnknownVerbHint(raw: []const u8) []const u8 {
    if (eql(u8, raw, "peers") or eql(u8, raw, "who") or eql(u8, raw, "members")) return "use 'agent board status --board <board>' to inspect peers";
    if (eql(u8, raw, "send") or eql(u8, raw, "write") or eql(u8, raw, "say")) return "use 'agent board post --board <board> '<message>''";
    if (eql(u8, raw, "ls") or eql(u8, raw, "boards")) return "use 'agent board list'";
    if (eql(u8, raw, "watch") or eql(u8, raw, "poll") or eql(u8, raw, "tail") or eql(u8, raw, "listen"))
        return "use 'agent board wait --board <board> --after <seq> --timeout <duration>'";
    if (eql(u8, raw, "exit") or eql(u8, raw, "quit") or eql(u8, raw, "part"))
        return "use 'agent board leave --board <board> --as <name>'";
    if (eql(u8, raw, "release") or eql(u8, raw, "claims") or eql(u8, raw, "own"))
        return "use 'agent board claim --board <board> --as <name> PATH...', 'agent board unclaim', or 'agent board status' to list claims";
    return "valid board commands: list, post, read, wait, ack, join, status, claim, unclaim, leave, close, reopen, run, mcp (or run 'agent board' for live overview; to send a prompt use 'agent -- PROMPT')";
}

pub fn argvHasJson(argv: []const [:0]const u8) bool {
    for (argv) |arg| {
        if (eql(u8, arg, "--json")) return true;
    }
    return false;
}

pub fn parseSeqList(arena: Allocator, raw: []const u8) error{ InvalidCharacter, Overflow, OutOfMemory }![]const u64 {
    if (raw.len == 0) return error.InvalidCharacter;
    const max_seqs: usize = 1000;
    var seqs: std.ArrayList(u64) = .empty;
    var parts = std.mem.splitScalar(u8, raw, ',');
    while (parts.next()) |token| {
        if (token.len == 0) return error.InvalidCharacter;
        if (std.mem.cutScalar(u8, token, '-')) |range| {
            if (range[0].len == 0 or range[1].len == 0) return error.InvalidCharacter;
            const start = try std.fmt.parseInt(u64, range[0], 10);
            const end = try std.fmt.parseInt(u64, range[1], 10);
            if (start == 0 or end == 0 or end < start) return error.InvalidCharacter;
            const diff = end - start;
            if (diff >= max_seqs or seqs.items.len + @as(usize, @intCast(diff)) + 1 > max_seqs) return error.Overflow;
            for (0..@as(usize, @intCast(diff)) + 1) |off| {
                try seqs.append(arena, start + @as(u64, @intCast(off)));
            }
        } else {
            const s = try std.fmt.parseInt(u64, token, 10);
            if (s == 0) return error.InvalidCharacter;
            if (seqs.items.len >= max_seqs) return error.Overflow;
            try seqs.append(arena, s);
        }
    }
    if (seqs.items.len == 0) return error.InvalidCharacter;
    std.mem.sort(u64, seqs.items, {}, std.sort.asc(u64));
    var write_idx: usize = 1;
    for (seqs.items[1..]) |val| {
        if (val != seqs.items[write_idx - 1]) {
            seqs.items[write_idx] = val;
            write_idx += 1;
        }
    }
    return seqs.items[0..write_idx];
}

/// A parsed `agent board` command. Strings borrow from argv.
pub const BoardCommand = struct {
    verb: BoardVerb = .home,
    help_for: ?BoardVerb = null,
    usage_error: ?BoardUsageError = null,
    state_dir: ?[]const u8 = null,
    json: bool = false,
    board: ?[]const u8 = null,
    as: ?[]const u8 = null,
    to: ?[]const u8 = null,
    /// `--to` was given, so `to` is the sender's choice even when it is everyone.
    to_given: bool = false,
    cc: ?[]const u8 = null,
    reply_to: ?u64 = null,
    text: ?union(enum) { literal: []const u8, stdin } = null,
    /// `kind` also classifies a posted message.
    filter: agent.Board.ReadFilter = .{},
    after_explicit: bool = false,
    print_seq: bool = false,
    max_turns: ?u32 = null,
    notify: ?[]const u8 = null,
    check_in: ?Io.Duration = null,
    council: ?[]const u8 = null,
    drain: bool = false,
    detach: bool = false,
    stop: bool = false,
    wake_for: ?[]const u8 = null,
    /// With `reply_to` on a wait: the senders that must each reply.
    all_of: ?[]const u8 = null,
    expect: ?agent.Board.MessageKind = null,
    history: bool = false,
    before: ?u64 = null,
    /// A wait also ends once no turn is running and none is due.
    until_idle: bool = false,
    full: bool = false,
    timeout: ?Io.Duration = null,
    reason: ?[]const u8 = null,
    /// Retire the peer's session before it leaves.
    close: bool = false,
    /// Remove the peer's worktree even when work in it would be lost.
    force: bool = false,
    /// What `claim` and `unclaim` name, as typed.
    paths: []const []const u8 = &.{},
    /// Acknowledge everything unread.
    all: bool = false,
    role: ?[]const u8 = null,
    workdir: ?[]const u8 = null,
    /// `list` keeps only boards with a seated peer or a live runner.
    active: bool = false,
    /// `list` keeps this many boards, the most recently active first.
    recent: ?usize = null,

    fn makeError(arena: Allocator, argv: []const [:0]const u8, already_json: bool, err: anyerror, message: []const u8, help_text: []const u8) !BoardCommand {
        return .{
            .verb = .help,
            .json = already_json or argvHasJson(argv),
            .usage_error = .{
                .err = err,
                .message = try arena.dupe(u8, message),
                .help = try arena.dupe(u8, help_text),
                .json = already_json or argvHasJson(argv),
            },
        };
    }

    /// Parses argv and captures usage errors for structured AXI output on stdout.
    pub fn parseCaptured(arena: Allocator, argv: []const [:0]const u8) !BoardCommand {
        if (argv.len == 0) return .{ .verb = .home };
        if (isHelp(argv[0])) return .{ .verb = .help, .help_for = null };
        if (eql(u8, argv[0], "--json") and argv.len == 1) return .{ .verb = .home, .json = true };
        if (Options.looksLikeFlag(argv[0])) {
            const guessed_verb: []const u8 = for (argv[1..]) |a| {
                if (std.meta.stringToEnum(BoardVerb, a)) |v| {
                    if (v != .home and v != .help) break @tagName(v);
                }
            } else "<command>";
            const msg = try std.fmt.allocPrint(arena, "option '{f}' cannot appear before the board subcommand", .{escaped(argv[0], .lower)});
            const hint = try std.fmt.allocPrint(arena, "put the subcommand first: agent board {s} {s} ... (commands: list, post, read, wait, ack, join, status, claim, unclaim, leave, close, reopen, run, mcp)", .{ guessed_verb, argv[0] });
            return makeError(arena, argv, false, error.UnexpectedArgument, msg, hint);
        }
        const verb = std.meta.stringToEnum(BoardVerb, argv[0]) orelse {
            const msg = try std.fmt.allocPrint(arena, "unknown board command '{f}'", .{escaped(argv[0], .lower)});
            return makeError(arena, argv, false, error.UnexpectedArgument, msg, boardUnknownVerbHint(argv[0]));
        };
        if (verb == .home or verb == .help) {
            if (verb == .help and argv.len > 1) {
                if (std.meta.stringToEnum(BoardVerb, argv[1])) |target| {
                    if (target != .home and target != .help) return .{ .verb = .help, .help_for = target };
                }
            }
            return .{ .verb = .help, .help_for = null };
        }
        var self: BoardCommand = .{ .verb = verb };
        var i: usize = 1;
        while (i < argv.len) {
            const arg = argv[i];
            i += 1;
            if (isHelp(arg)) return .{ .verb = .help, .help_for = verb };
            const separator = eql(u8, arg, "--");
            if ((verb == .claim or verb == .unclaim) and (separator or !Options.looksLikeFlag(arg))) {
                const rest: []const [:0]const u8 = if (separator) argv[i..] else argv[i - 1 .. i];
                if (separator) i = argv.len;
                for (rest) |path| {
                    if (path.len == 0 or !std.unicode.utf8ValidateSlice(path))
                        return makeError(arena, argv, self.json, error.UnexpectedArgument, "a claimed path must be non-empty UTF-8 text", "pass file or directory paths, e.g. src/parser.zig src/lex/");
                    self.paths = try std.mem.concat(arena, []const u8, &.{ self.paths, &.{path} });
                }
                continue;
            }
            if (separator or !Options.looksLikeFlag(arg)) {
                if (verb != .post) {
                    const msg = try std.fmt.allocPrint(arena, "unexpected positional argument '{f}' for 'board {t}'", .{ escaped(arg, .lower), verb });
                    const hint = try std.fmt.allocPrint(arena, "'board {t}' takes flags only; valid flags: {s} (--help always allowed)", .{ verb, BoardOption.validFlagsFor(verb) });
                    return makeError(arena, argv, self.json, error.UnexpectedArgument, msg, hint);
                }
                if (self.text != null) {
                    const msg = try std.fmt.allocPrint(arena, "unexpected extra argument '{f}' after message in 'board post'", .{escaped(arg, .lower)});
                    return makeError(arena, argv, self.json, error.UnexpectedArgument, msg, "quote a multiword message (e.g. 'hello world') or pass '-' to read from stdin");
                }
                if (separator) {
                    if (i == argv.len) break;
                    self.text = .{ .literal = argv[i] };
                    i += 1;
                } else self.text = if (eql(u8, arg, "-")) .stdin else .{ .literal = arg };
                continue;
            }
            const name: []const u8, const attached: ?[]const u8 = if (std.mem.cutScalar(u8, arg, '=')) |pair| .{ pair[0], pair[1] } else .{ arg, null };
            const option = std.meta.stringToEnum(BoardOption, name) orelse {
                const msg = try std.fmt.allocPrint(arena, "unknown flag '{f}' for 'board {t}'", .{ escaped(name, .lower), verb });
                const hint = if (boardUnknownFlagHint(name)) |specific|
                    try std.fmt.allocPrint(arena, "{s}; valid flags for 'board {t}': {s} (--help always allowed)", .{ specific, verb, BoardOption.validFlagsFor(verb) })
                else
                    try std.fmt.allocPrint(arena, "valid flags for 'board {t}': {s} (--help always allowed)", .{ verb, BoardOption.validFlagsFor(verb) });
                return makeError(arena, argv, self.json, error.UnknownOption, msg, hint);
            };
            if (!option.appliesTo(verb)) {
                const msg = try std.fmt.allocPrint(arena, "flag '{s}' does not apply to 'board {t}' (valid on: {s})", .{ name, verb, option.ownerVerbs() });
                const hint = try std.fmt.allocPrint(arena, "valid flags for 'board {t}': {s} (--help always allowed)", .{ verb, BoardOption.validFlagsFor(verb) });
                return makeError(arena, argv, self.json, error.UnexpectedArgument, msg, hint);
            }
            const switched: ?*bool = switch (option) {
                .@"--json" => &self.json,
                .@"--history" => &self.history,
                .@"--all-events" => &self.filter.all_events,
                .@"--print-seq" => &self.print_seq,
                .@"--full" => &self.full,
                .@"--close" => &self.close,
                .@"--force" => &self.force,
                .@"--detach" => &self.detach,
                .@"--stop" => &self.stop,
                .@"--drain" => &self.drain,
                .@"--unread" => &self.filter.unread,
                .@"--until-idle" => &self.until_idle,
                .@"--all" => &self.all,
                .@"--active" => &self.active,
                else => null,
            };
            if (switched) |on| {
                if (attached != null) {
                    const msg = try std.fmt.allocPrint(arena, "flag '{s}' does not take a value", .{name});
                    const hint = try std.fmt.allocPrint(arena, "pass '{s}' as a boolean flag without '=VALUE'", .{name});
                    return makeError(arena, argv, self.json, error.UnexpectedArgument, msg, hint);
                }
                on.* = true;
                continue;
            }
            var diag: ?[]const u8 = null;
            const value = optionValue(arena, argv, &i, attached, name, &diag) catch |err| {
                const hint = try std.fmt.allocPrint(arena, "pass a value: {s} <value> (or {s}=VALUE if it starts with '-')", .{ name, name });
                return makeError(arena, argv, self.json, err, diag orelse "missing option value", hint);
            };
            switch (option) {
                .@"--history", .@"--print-seq", .@"--json", .@"--all-events", .@"--full", .@"--close", .@"--force", .@"--detach", .@"--stop", .@"--unread", .@"--all", .@"--until-idle", .@"--active" => unreachable,
                .@"--recent" => {
                    const n = count(usize, arena, name, value, &diag) catch 0;
                    if (n == 0) {
                        const msg = try std.fmt.allocPrint(arena, "invalid --recent '{f}': expected a count of boards, 1 or more", .{escaped(value, .lower)});
                        return makeError(arena, argv, self.json, error.InvalidCharacter, msg, "pass --recent N to list the N most recently active boards (e.g. --recent 10)");
                    }
                    self.recent = n;
                },
                .@"--role" => {
                    if (!std.unicode.utf8ValidateSlice(value) or std.mem.findAny(u8, value, "\r\n") != null)
                        return makeError(arena, argv, self.json, error.InvalidReason, "--role is not one line of UTF-8 text", "pass a short role such as coordinator or reviewer");
                    self.role = value;
                },
                .@"--workdir" => self.workdir = value,
                .@"--state-dir" => self.state_dir = value,
                .@"--board" => self.board = boardName(arena, name, value, &diag) catch |err|
                    return makeError(arena, argv, self.json, err, diag orelse "invalid board name", name_rule),
                .@"--as" => self.as = peerName(arena, name, value, &diag) catch |err|
                    return makeError(arena, argv, self.json, err, diag orelse "invalid peer name", name_rule ++ " The name all is reserved."),
                .@"--to" => {
                    if (self.to_given) return makeError(arena, argv, self.json, error.UnexpectedArgument, "duplicate --to", "pass one list: --to alice,bob");
                    self.to_given = true;
                    self.to = agent.Board.primaryList(arena, value) catch |err|
                        return makeError(arena, argv, self.json, err, "invalid --to recipient list", "pass --to alice,bob or --to all");
                },
                .@"--cc" => {
                    if (self.cc != null) return makeError(arena, argv, self.json, error.UnexpectedArgument, "duplicate --cc", "pass one list: --cc alice,bob");
                    self.cc = agent.Board.recipientList(arena, value) catch |err|
                        return makeError(arena, argv, self.json, err, "invalid --cc recipient list", "pass --cc alice,bob");
                },
                .@"--for" => self.filter.for_peer = peerName(arena, name, value, &diag) catch |err|
                    return makeError(arena, argv, self.json, err, diag orelse "invalid peer name", name_rule ++ " The name all is reserved."),
                .@"--wake-for" => self.wake_for = peerName(arena, name, value, &diag) catch |err|
                    return makeError(arena, argv, self.json, err, diag orelse "invalid peer name", name_rule ++ " The name all is reserved."),
                .@"--from" => self.filter.from = peerName(arena, name, value, &diag) catch |err|
                    return makeError(arena, argv, self.json, err, diag orelse "invalid peer name", name_rule ++ " The name all is reserved."),
                .@"--before" => {
                    const seq = count(u64, arena, name, value, &diag) catch 0;
                    if (seq == 0) return makeError(arena, argv, self.json, error.InvalidCharacter, "--before needs a positive sequence number", "use --history --before 20");
                    self.before = seq;
                },
                .@"--await" => self.expect = std.meta.stringToEnum(agent.Board.MessageKind, value) orelse
                    return makeError(arena, argv, self.json, error.InvalidMessageKind, "--await needs a reply kind", "try --await review, --await answer or --await done"),
                .@"--kind" => self.filter.kind = std.meta.stringToEnum(agent.Board.MessageKind, value) orelse {
                    const msg = try std.fmt.allocPrint(arena, "unknown message kind '{f}'", .{escaped(value, .lower)});
                    return makeError(arena, argv, self.json, error.InvalidMessageKind, msg, "valid kinds: brief, note (default), question, answer, review, handoff, done");
                },
                .@"--reply-to" => {
                    const seq = count(u64, arena, name, value, &diag) catch |err|
                        return makeError(arena, argv, self.json, err, diag orelse "invalid --reply-to", "pass a positive sequence number >= 1");
                    if (seq == 0)
                        return makeError(arena, argv, self.json, error.InvalidCharacter, "invalid --reply-to '0': sequence numbers start at 1", "pass a positive sequence number from 'agent board read'");
                    self.reply_to = seq;
                },
                .@"--after" => {
                    self.filter.after = count(u64, arena, name, value, &diag) catch |err|
                        return makeError(arena, argv, self.json, err, diag orelse "invalid --after", "pass a non-negative sequence number (e.g. --after 0 or the cursor from 'board read')");
                    self.after_explicit = true;
                },
                .@"--limit" => self.filter.limit = count(usize, arena, name, value, &diag) catch |err|
                    return makeError(arena, argv, self.json, err, diag orelse "invalid --limit", "pass a non-negative integer (e.g. --limit 20)"),
                .@"--last" => {
                    const n = count(usize, arena, name, value, &diag) catch |err|
                        return makeError(arena, argv, self.json, err, diag orelse "invalid --last", "pass a positive integer >= 1 (e.g. --last 20)");
                    if (n == 0)
                        return makeError(arena, argv, self.json, error.InvalidCharacter, "invalid --last '0': expected a positive count >= 1", "pass --last N with N >= 1 (e.g. --last 20)");
                    self.filter.last = n;
                },
                .@"--seqs" => self.filter.seqs = parseSeqList(arena, value) catch |err| {
                    const msg = try std.fmt.allocPrint(arena, "invalid --seqs '{f}'", .{escaped(value, .lower)});
                    return makeError(arena, argv, self.json, err, msg, "use comma-separated positive sequence numbers or ascending ranges up to 1000 items, e.g. --seqs 4,6-8");
                },
                .@"--all-of" => self.all_of = agent.Board.recipientList(arena, value) catch |err|
                    return makeError(arena, argv, self.json, err, "invalid --all-of list", "pass the peers that must each reply, separated by commas, e.g. --all-of qa,docs"),
                .@"--timeout" => self.timeout = duration(value) catch |err| {
                    const msg = try std.fmt.allocPrint(arena, "invalid --timeout '{f}'", .{escaped(value, .lower)});
                    return makeError(arena, argv, self.json, err, msg, "use a positive whole number with unit s, m, or h (e.g. 30s, 5m, 1h)");
                },
                .@"--drain" => unreachable,
                .@"--notify" => {
                    self.notify = peerName(arena, name, value, &diag) catch |err|
                        return makeError(arena, argv, self.json, err, diag orelse "invalid --notify", "pass one observer name, e.g. --notify lead");
                    if (eql(u8, self.notify.?, agent.Board.runner_name))
                        return makeError(arena, argv, self.json, error.InvalidPeerName, "runner is not a peer", "pass one observer name, e.g. --notify lead");
                },
                .@"--check-in" => self.check_in = duration(value) catch |err|
                    return makeError(arena, argv, self.json, err, "invalid --check-in duration", "use a positive whole number with unit s, m, or h, e.g. --check-in 5m --council lead"),
                .@"--council" => self.council = agent.Board.recipientList(arena, value) catch |err|
                    return makeError(arena, argv, self.json, err, "invalid --council list", "pass seated peer names separated by commas, e.g. --council lead,qa"),
                .@"--max-turns" => self.max_turns = parse: {
                    const n = std.fmt.parseInt(u32, value, 10) catch 0;
                    if (n == 0) {
                        const msg = try std.fmt.allocPrint(arena, "invalid --max-turns '{f}'", .{escaped(value, .lower)});
                        return makeError(arena, argv, self.json, error.InvalidCharacter, msg, "pass a whole number of turns, 1 or more (default 30)");
                    }
                    break :parse n;
                },
                .@"--reason" => {
                    if (!std.unicode.utf8ValidateSlice(value))
                        return makeError(arena, argv, self.json, error.InvalidReason, "--reason is not valid UTF-8 text", "pass valid UTF-8 text for --reason");
                    self.reason = value;
                },
            }
        }
        if (verb == .list and self.all and self.active)
            return makeError(arena, argv, self.json, error.UnexpectedArgument, "choose --active or --all", "omit --all for active boards");
        if (self.before != null and !self.history)
            return makeError(arena, argv, self.json, error.UnexpectedArgument, "--before needs --history", "use read --history --before 20");
        if (self.history and (self.after_explicit or self.filter.unread or self.filter.seqs != null or self.filter.last != null or self.filter.all_events or self.filter.for_peer != null or self.filter.from != null or self.filter.kind != null or self.full or self.filter.limit == 0))
            return makeError(arena, argv, self.json, error.UnexpectedArgument, "--history browses message previews only", "use --history [--before SEQ] [--limit N] with positive N");
        if (verb == .post and self.expect == null and (self.timeout != null or self.all_of != null))
            return makeError(arena, argv, self.json, error.UnexpectedArgument, "post needs --await KIND with --timeout or --all-of", "use --to qa --await review --timeout 5m");
        if (self.expect != null and (self.print_seq or !self.to_given or (self.to == null) != (self.all_of != null)))
            return makeError(arena, argv, self.json, error.UnexpectedArgument, "--await needs named recipients and prints its own receipt", "use --to qa,docs or --to all --all-of qa,docs without --print-seq");
        if (verb == .run and self.timeout != null and !self.drain)
            return makeError(arena, argv, self.json, error.UnexpectedArgument, "--timeout limits a drain only", "run: agent board run --stop --drain --timeout 5m");
        if (self.drain and !self.stop)
            return makeError(arena, argv, self.json, error.UnexpectedArgument, "--drain requires --stop", "run: agent board run --board <name> --stop --drain");
        if (self.stop and (self.detach or self.max_turns != null or self.notify != null or self.check_in != null or self.council != null))
            return makeError(arena, argv, self.json, error.UnexpectedArgument, "--stop cannot take runner start options", "run: agent board run --board <name> --stop [--drain]");
        if ((self.check_in != null) != (self.council != null))
            return makeError(arena, argv, self.json, error.UnexpectedArgument, "--check-in and --council require each other", "run: agent board run --board <name> --check-in 5m --council lead,qa");
        if (verb == .post and self.text == null) {
            return makeError(
                arena,
                argv,
                self.json,
                error.MissingMessage,
                "board post requires a message",
                "run: agent board post --board <name> '<message>' (or pass '-' to read stdin)",
            );
        }
        if (self.to_given and agent.Board.overlap(self.to, self.cc))
            return makeError(arena, argv, self.json, error.UnexpectedArgument, "a peer cannot be in both --to and --cc", "use distinct names, or --to all alone");
        if (verb == .claim and self.paths.len == 0) {
            return makeError(arena, argv, self.json, error.MissingMessage, "board claim requires at least one path", "run: agent board claim --board <name> --as <peer> PATH... (files or directories)");
        }
        if (verb == .leave and self.force and !self.close) {
            return makeError(arena, argv, self.json, error.UnexpectedArgument, "--force applies to --close on 'board leave'", "run: agent board leave --board <name> --as <peer> --close --force");
        }
        if (verb == .ack and (self.filter.seqs != null) == self.all) {
            return makeError(
                arena,
                argv,
                self.json,
                error.UnexpectedArgument,
                "board ack needs exactly one of --seqs and --all",
                "run: agent board ack --board <name> --as <peer> --seqs 4,6-8 (or --all)",
            );
        }
        if (verb == .read) {
            if (self.filter.seqs != null and (self.after_explicit or self.filter.last != null or self.filter.limit != null or self.filter.unread)) {
                return makeError(
                    arena,
                    argv,
                    self.json,
                    error.UnexpectedArgument,
                    "--seqs cannot be combined with --after, --last, --limit, or --unread",
                    "use --seqs A,B-C on its own for targeted lookup, or --after/--last/--limit for sequential reads",
                );
            }
            if (self.filter.last != null and (self.after_explicit or self.filter.limit != null)) {
                return makeError(
                    arena,
                    argv,
                    self.json,
                    error.UnexpectedArgument,
                    "--last cannot be combined with --after or --limit",
                    "use --last N to tail the most recent N matches, or --after SEQ [--limit N] for forward pagination",
                );
            }
        }
        if (verb == .read and self.filter.seqs != null and (self.filter.for_peer != null or self.filter.from != null or self.filter.kind != null)) {
            return makeError(
                arena,
                argv,
                self.json,
                error.UnexpectedArgument,
                "--seqs names exact messages, so it cannot be combined with --for, --from, or --kind",
                "use --seqs A,B-C on its own, or filter a sequential read with --after",
            );
        }
        if (verb == .wait and self.filter.unread and self.wake_for != null) {
            return makeError(
                arena,
                argv,
                self.json,
                error.UnexpectedArgument,
                "--unread already waits for your own unseen messages, so it cannot be combined with --wake-for",
                "run: agent board wait --board <name> --as <peer> --unread --timeout 5m",
            );
        }
        if (verb == .wait and self.until_idle and self.wake_for != null) {
            return makeError(arena, argv, self.json, error.UnexpectedArgument, "--until-idle cannot be combined with --wake-for", "wait on your own inbox instead: agent board wait --board <name> --as <peer> --until-idle --timeout 10m");
        }
        if (verb == .wait and self.all_of != null and self.reply_to == null) {
            return makeError(arena, argv, self.json, error.UnexpectedArgument, "--all-of says who must reply, so it needs --reply-to", "run: agent board wait --board <name> --as <peer> --reply-to <seq> --all-of qa,docs --timeout 10m");
        }
        if (verb == .wait and self.reply_to != null and (self.filter.unread or self.after_explicit or self.filter.for_peer != null or self.wake_for != null or self.filter.from != null)) {
            return makeError(
                arena,
                argv,
                self.json,
                error.UnexpectedArgument,
                "--reply-to waits for the replies to one message, so it cannot be combined with --unread, --after, --for, --wake-for or --from",
                "name who must reply with --all-of a,b and narrow the replies with --kind; run: agent board wait --board <name> --as <peer> --reply-to <seq> --timeout 10m",
            );
        }
        if (verb == .wait and self.wake_for != null and self.filter.for_peer != null) {
            return makeError(
                arena,
                argv,
                self.json,
                error.UnexpectedArgument,
                "cannot combine --wake-for and --for on 'board wait'",
                "use --wake-for NAME to wake on inbox mail and return ALL messages since --after, or --for NAME to return only messages for NAME",
            );
        }
        return self;
    }

    pub fn isHelp(arg: []const u8) bool {
        return eql(u8, arg, "-h") or eql(u8, arg, "--help");
    }

    fn count(comptime T: type, arena: Allocator, name: []const u8, value: []const u8, diagnostic: *?[]const u8) !T {
        return std.fmt.parseInt(T, value, 10) catch |err|
            fail(arena, diagnostic, err, "Invalid {s} '{f}'. Use a whole number.", .{ name, escaped(value, .lower) });
    }
};

pub const BoardError = struct {
    @"error": []const u8,
    help: []const u8,
};

pub fn writeBoardUsageError(writer: *Io.Writer, json: bool, message: []const u8, help_text: []const u8) !void {
    const payload: BoardError = .{ .@"error" = message, .help = help_text };
    if (json) return store.line(writer, payload);
    return toonLine(writer, payload);
}

test "board commands parse and reject options that do not apply" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var diagnostic: ?[]const u8 = null;

    try testing.expectEqual(BoardVerb.home, (try parseForTest(arena, &.{"board"}, &diagnostic)).board_command.?.verb);
    for ([_][]const [:0]const u8{ &.{ "board", "--help" }, &.{ "board", "-h" } }) |argv| {
        const cmd = (try parseForTest(arena, argv, &diagnostic)).board_command.?;
        try testing.expectEqual(BoardVerb.help, cmd.verb);
        try testing.expectEqual(@as(?BoardVerb, null), cmd.help_for);
    }
    const wait_help = (try parseForTest(arena, &.{ "board", "wait", "--help" }, &diagnostic)).board_command.?;
    try testing.expectEqual(BoardVerb.help, wait_help.verb);
    try testing.expectEqual(BoardVerb.wait, wait_help.help_for.?);

    for ([_][]const [:0]const u8{ &.{ "--state-dir", "/s", "board", "list" }, &.{ "--state-dir=/s", "board", "list", "--json" } }) |argv| {
        const opts = try parseForTest(arena, argv, &diagnostic);
        try testing.expectEqual(BoardVerb.list, opts.board_command.?.verb);
        try testing.expectEqualStrings("/s", opts.state_dir.?);
    }
    const prompt = try parseForTest(arena, &.{ "--", "board" }, &diagnostic);
    try testing.expect(prompt.board_command == null);
    try testing.expectEqualStrings("board", prompt.prompt.?.text);

    const post = (try parseForTest(arena, &.{ "board", "post", "--board=b", "--as", "@amy", "--to", "bob", "--kind=done", "--reply-to", "4", "--json", "hi" }, &diagnostic)).board_command.?;
    try testing.expectEqualStrings("b", post.board.?);
    try testing.expectEqualStrings("amy", post.as.?);
    try testing.expectEqualStrings("bob", post.to.?);
    try testing.expectEqual(agent.Board.MessageKind.done, post.filter.kind.?);
    try testing.expectEqual(4, post.reply_to.?);
    try testing.expectEqualStrings("hi", post.text.?.literal);
    const broadcast = (try parseForTest(arena, &.{ "board", "post", "--to", "@all", "-" }, &diagnostic)).board_command.?;
    try testing.expect(broadcast.to == null and broadcast.text.? == .stdin);
    const hyphen = (try parseForTest(arena, &.{ "board", "post", "--", "--help" }, &diagnostic)).board_command.?;
    try testing.expectEqualStrings("--help", hyphen.text.?.literal);

    const read = (try parseForTest(arena, &.{ "board", "read", "--after", "3", "--for", "amy", "--from=bob", "--all-events", "--limit", "2", "--full" }, &diagnostic)).board_command.?;
    try testing.expectEqualDeep(agent.Board.ReadFilter{ .after = 3, .for_peer = "amy", .from = "bob", .all_events = true, .limit = 2 }, read.filter);
    try testing.expect(read.full);
    const seqs_cmd = (try parseForTest(arena, &.{ "board", "read", "--seqs", "6,2-4,4" }, &diagnostic)).board_command.?;
    try testing.expectEqualSlices(u64, &.{ 2, 3, 4, 6 }, seqs_cmd.filter.seqs.?);
    const max_seq_cmd = (try parseForTest(arena, &.{ "board", "read", "--seqs", "18446744073709551615-18446744073709551615" }, &diagnostic)).board_command.?;
    try testing.expectEqualSlices(u64, &.{std.math.maxInt(u64)}, max_seq_cmd.filter.seqs.?);
    const last_cmd = (try parseForTest(arena, &.{ "board", "read", "--last", "10" }, &diagnostic)).board_command.?;
    try testing.expectEqual(@as(usize, 10), last_cmd.filter.last.?);
    const request = (try parseForTest(arena, &.{ "board", "post", "--to", "all", "--all-of", "qa,docs", "--await", "review", "--timeout", "2m", "review" }, &diagnostic)).board_command.?;
    try testing.expectEqual(agent.Board.MessageKind.review, request.expect.?);
    try testing.expectEqualStrings("qa,docs", request.all_of.?);
    const page = (try parseForTest(arena, &.{ "board", "read", "--history", "--before", "22", "--limit", "3" }, &diagnostic)).board_command.?;
    try testing.expect(page.history and page.before == 22 and page.filter.limit == 3);
    const wait = (try parseForTest(arena, &.{ "board", "wait", "--timeout", "2m", "--full", "--wake-for", "@amy" }, &diagnostic)).board_command.?;
    try testing.expectEqual(120, wait.timeout.?.toSeconds());
    try testing.expect(wait.full);
    try testing.expectEqualStrings("amy", wait.wake_for.?);
    try testing.expectEqual(BoardVerb.status, (try parseForTest(arena, &.{ "board", "status" }, &diagnostic)).board_command.?.verb);
    const leave = (try parseForTest(arena, &.{ "board", "leave", "--as", "amy", "--reason", "done", "--json" }, &diagnostic)).board_command.?;
    try testing.expectEqualStrings("done", leave.reason.?);
    try testing.expect(!leave.close);
    try testing.expect(leave.json);
    const closing = (try parseForTest(arena, &.{ "board", "leave", "--close", "--as", "amy" }, &diagnostic)).board_command.?;
    const bulk = (try parseForTest(arena, &.{ "board", "close", "--board", "b", "--reason", "merged" }, &diagnostic)).board_command.?;
    try testing.expectEqual(BoardVerb.close, bulk.verb);
    try testing.expectEqualStrings("merged", bulk.reason.?);
    const catalog = (try parseForTest(arena, &.{ "board", "list", "--active", "--recent", "5" }, &diagnostic)).board_command.?;
    try testing.expect(catalog.active);
    try testing.expectEqual(@as(?usize, 5), catalog.recent);
    try testing.expect(closing.close);
    try testing.expectEqualStrings("amy", closing.as.?);

    try testing.expectError(error.UnexpectedArgument, parseForTest(arena, &.{ "--model", "fable", "board", "list" }, &diagnostic));
    try testing.expect(diagnostic != null);

    for ([_]struct { anyerror, []const [:0]const u8 }{
        .{ error.UnexpectedArgument, &.{ "board", "shout" } },
        .{ error.UnexpectedArgument, &.{ "board", "--board", "b", "read" } },
        .{ error.UnexpectedArgument, &.{ "board", "list", "extra" } },
        .{ error.UnexpectedArgument, &.{ "board", "post", "two", "words" } },
        .{ error.UnexpectedArgument, &.{ "board", "status", "--limit", "2" } },
        .{ error.UnexpectedArgument, &.{ "board", "read", "--json=yes" } },
        .{ error.UnexpectedArgument, &.{ "board", "leave", "--close=yes" } },
        .{ error.UnexpectedArgument, &.{ "board", "post", "--close", "hi" } },
        // A bulk close has no force and names no single peer.
        .{ error.UnexpectedArgument, &.{ "board", "close", "--force" } },
        .{ error.UnexpectedArgument, &.{ "board", "close", "--as", "amy" } },
        .{ error.UnexpectedArgument, &.{ "board", "read", "--active" } },
        .{ error.InvalidCharacter, &.{ "board", "list", "--recent", "0" } },
        .{ error.UnknownOption, &.{ "board", "read", "--nope" } },
        .{ error.UnknownOption, &.{ "board", "read", "--since", "2", "--json" } },
        .{ error.MissingOptionValue, &.{ "board", "read", "--board", "--json" } },
        .{ error.MissingMessage, &.{ "board", "post" } },
        .{ error.InvalidMessageKind, &.{ "board", "read", "--kind", "loud" } },
        .{ error.InvalidCharacter, &.{ "board", "read", "--after", "x" } },
        .{ error.InvalidCharacter, &.{ "board", "read", "--last", "0" } },
        .{ error.InvalidCharacter, &.{ "board", "read", "--seqs", "0" } },
        .{ error.InvalidCharacter, &.{ "board", "read", "--seqs", "5-2" } },
        .{ error.InvalidCharacter, &.{ "board", "read", "--seqs", "1,,2" } },
        .{ error.UnexpectedArgument, &.{ "board", "read", "--seqs", "2", "--after", "1" } },
        .{ error.UnexpectedArgument, &.{ "board", "read", "--last", "5", "--after", "1" } },
        .{ error.UnexpectedArgument, &.{ "board", "wait", "--for", "amy", "--wake-for", "amy" } },
        .{ error.InvalidCharacter, &.{ "board", "post", "--reply-to", "0", "hi" } },
        .{ error.InvalidDuration, &.{ "board", "wait", "--timeout", "0s" } },
        .{ error.InvalidBoardName, &.{ "board", "read", "--board", "../x" } },
        .{ error.InvalidPeerName, &.{ "board", "read", "--for", "all" } },
    }) |case| {
        const parsed = try parseForTest(arena, case[1], &diagnostic);
        const usage_err = parsed.board_command.?.usage_error.?;
        try testing.expectEqual(case[0], usage_err.err);
        try testing.expect(usage_err.message.len > 0 and usage_err.help.len > 0);
    }

    // Targeted 1-turn self-correction hints.
    const since_err = (try parseForTest(arena, &.{ "board", "read", "--since", "2", "--json" }, &diagnostic)).board_command.?.usage_error.?;
    try testing.expect(since_err.json);
    try testing.expect(std.mem.indexOf(u8, since_err.help, "--after") != null);
    const peers_err = (try parseForTest(arena, &.{ "board", "peers" }, &diagnostic)).board_command.?.usage_error.?;
    try testing.expect(std.mem.indexOf(u8, peers_err.help, "board status") != null);
    const join = (try parseForTest(arena, &.{ "board", "join", "--board", "b", "--as", "@me", "--role", "coordinator" }, &diagnostic)).board_command.?;
    try testing.expectEqual(BoardVerb.join, join.verb);
    try testing.expectEqualStrings("me", join.as.?);
    try testing.expectEqualStrings("coordinator", join.role.?);
    const reader = (try parseForTest(arena, &.{ "board", "read", "--board", "b", "--as", "me", "--unread" }, &diagnostic)).board_command.?;
    try testing.expect(reader.filter.unread and reader.usage_error == null);
    const to_everyone = (try parseForTest(arena, &.{ "board", "post", "--board", "b", "--to", "all", "@bob hi" }, &diagnostic)).board_command.?;
    try testing.expect(to_everyone.to_given and to_everyone.to == null);
    const ack_err = (try parseForTest(arena, &.{ "board", "ack", "--board", "b", "--as", "me" }, &diagnostic)).board_command.?.usage_error.?;
    try testing.expect(std.mem.indexOf(u8, ack_err.help, "--all") != null);
}
