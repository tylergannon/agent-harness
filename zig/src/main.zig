const std = @import("std");
const agent = @import("agent");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Json = agent.codec.Json;
const eql = std.mem.eql;
const escaped = std.ascii.hexEscape;

const build_options = @import("build_options");
const version = "agent " ++ build_options.version ++
    (if (build_options.revision.len == 0) "" else "-dev+g" ++ build_options.revision) ++
    " (zig " ++ @tagName(@import("builtin").mode) ++ ")\n";
const help =
    \\Run one Codex, Claude Code, Antigravity (agy) or Pi turn and keep the session
    \\for later.
    \\
    \\  agent --model sol 'Write fib.py, run it and report its output.'
    \\
    \\It blocks until the turn ends. Everything is on stdout: the session and the
    \\command that continues it, then the whole answer, or the error and its status.
    \\Stderr stays empty, so leave out 2>&1 and tail. Killing the command stops the
    \\turn and its provider for good.
    \\
    \\Usage: agent [options] PROMPT        PROMPT, or - to read stdin
    \\       agent [options] -- PROMPT     A prompt that starts with - or names a command
    \\       agent [options] --prompt-file PATH
    \\       agent --resume ID | --fork ID [options] PROMPT
    \\       agent --close ID [--json]
    \\       agent --resume ID --steer [--json] TEXT|-
    \\       agent --resume ID --interrupt [--json]
    \\       agent --board BOARD --to NAME --steer [--json] TEXT|-
    \\       agent --board BOARD --to NAME --interrupt [--json]
    \\       agent --as NAME | --to NAME --board BOARD [options] [PROMPT]
    \\       agent board COMMAND
    \\       agent secret COMMAND
    \\       agent plugin COMMAND       Install or check native session reporting
    \\       agent skill [install | show NAME]
    \\       agent --explain [selection options]
    \\       agent --create-config
    \\
    \\Discovery (accepts --state-dir and --json):
    \\  sessions              List the sessions of this Git worktree, or of this
    \\                        directory outside Git. --repo lists every worktree
    \\                        of the repository, --all every session saved
    \\  status ID [--full]    Show one session: running, idle, interrupted or closed,
    \\                        what it was asked, and its answer. While it runs:
    \\                        what it is doing, when it last did anything, and
    \\                        the commands that steer or stop it
    \\  models                List catalog families, versions and pins
    \\  roles                 List roles from ~/.agent/config.json
    \\
    \\Selection:
    \\  --model NAME          Family (fable, sol, neon, …; run `agent models`),
    \\                        version or native ID
    \\  --provider NAME       codex             Codex CLI, run directly
    \\                        codex-app-server  Shared Codex daemon. Adds live text to
    \\                                          --events=live, and --fork
    \\                        claude, agy
    \\                        pi                Embedded agent on a model router
    \\  --role NAME           Role from ~/.agent/config.json
    \\  --effort LEVEL        codex:  none minimal low medium high xhigh max
    \\                        claude: low medium high xhigh max
    \\                        agy:    low medium high xhigh
    \\                        pi:     unsupported
    \\                        An agy model with an effort suffix fixes the effort
    \\                        "" uses the provider default
    \\  --router NAME|URL     Pi router: a name under routers in the config file, or
    \\                        a base URL. Default: the configured router, then
    \\                        diffusion. Selects --provider pi
    \\  --api-key-env VAR     Variable holding the router's API key. The session
    \\                        saves its name, never the key. Selects --provider pi
    \\  --secret NAME         Secret name in the native OS keyring vault (fallback
    \\                        after --api-key-env). Selects --provider pi
    \\  --access LEVEL        full (default), read-only, or workspace (Codex and Pi)
    \\                        Chosen again on every turn, including --resume
    \\  --harness-args ARGS   Extra provider flags, shell-quoted and saved with the
    \\                        session. New codex exec and agy sessions with full
    \\                        access only. Write --harness-args=ARGS
    \\  --explain             Print the fresh selection and its sources as JSON
    \\
    \\Turn:
    \\  -C, --workdir DIR     Work in DIR
    \\  --prompt-file PATH    Read the prompt from PATH
    \\  --output-schema PATH|JSON
    \\                        Request an answer matching a JSON schema. A value
    \\                        starting with { is inline JSON
    \\  --idle-timeout TIME   Longest provider silence (default 10m; units s, m, h)
    \\
    \\Sessions:
    \\  --resume ID           Continue a session, keeping its model and effort
    \\  --fork ID             Branch a session (Claude, codex-app-server, and pi)
    \\  --close ID            Retire a session and exit
    \\  --state-dir DIR       State root (default AGENT_STATE_DIR, then ~/.agent)
    \\
    \\Running turns (target --resume ID or --to NAME, from another process):
    \\  --steer               Send more text to the turn (Claude, codex-app-server
    \\                        and pi)
    \\  --interrupt           Stop the turn, and return once it has stopped. Prints
    \\                        the session's status and its resume: command, or
    \\                        its close: command where the session cannot be
    \\                        continued (codex exec and agy)
    \\
    \\Boards:
    \\  board                 Post, read and wait for messages. See agent board --help
    \\  --as NAME             Join a board as NAME, or continue NAME's active session
    \\  --to NAME             Continue the session of a peer that is already active
    \\  --board NAME          Board for --as or --to (default AGENT_BOARD)
    \\                        With no PROMPT, --as seats the peer without calling a
    \\                        model, and --to has the peer act on its unread mail
    \\  --detach              Start the board turn in the background and print
    \\                        its peer, session, run and state
    \\  --post-answer[=PEER]  Post the answer as kind done to the whole board, or to PEER
    \\  --worktree            With --as, seat a new peer in its own Git worktree on
    \\                        branch board/BOARD/NAME, cut from the current commit.
    \\                        Without it a peer shares the caller's directory.
    \\                        board status shows the path and branch to merge;
    \\                        board leave --close removes them once merged
    \\
    \\Output:
    \\  A turn blocks until it ends and prints everything on stdout. The first two
    \\  lines come before the provider starts. The answer is last, exactly as written:
    \\    session: session_...
    \\    access: full
    \\    resume: agent --resume session_... --access full 'PROMPT'
    \\    answer:
    \\    ...
    \\  resume: is there only when the session can take another turn.
    \\  A failure prints error: and status: in place of the answer. status is usage,
    \\  not_found, busy, closed, idle, timeout, interrupted or failed. A refused
    \\  --steer or --interrupt can also be unsupported or uncertain.
    \\  With --output-schema stdout has only the answer, and the rest is on stderr.
    \\  To stop a turn, stop this command. Its provider stops with it.
    \\
    \\  --json                Print one JSON object instead, also on failure. Its output
    \\                        field is always a string, even with --output-schema
    \\  --result-file PATH    Also write the answer, or the --json object, to PATH
    \\  --events[=action]     Write JSONL to stderr: completed text, tools and steps
    \\  --events=live         Add previews. Append part_delta by step and index, then
    \\                        replace them with the completed text, reasoning or
    \\                        tool_started.input_json
    \\  -h, --help            Print this help
    \\  -v, --version         Print the version
    \\
    \\Every value option also accepts --flag=VALUE, which allows a leading -.
    \\Exit status:
    \\  0  Success, including steered, interrupted and a board wait that woke
    \\  1  Failure
    \\  2  A mistake in the command
    \\  3  board wait timed out
    \\
    \\Model order: --model, role, --provider default, caller default, global default.
    \\AGENT_CALLER (claude, codex, agy, pi, shell) names the caller. Otherwise it is
    \\detected from Claude, Codex or ANTIGRAVITY_AGENT markers.
    \\
    \\Examples:
    \\  agent --model fable --access read-only 'Find the entry point.'
    \\  agent --model sol 'Write fib.py, run it and report its output.'
    \\  agent --resume session_... --access read-only 'What calls it?'
    \\  git diff | agent --model fable --access read-only -
    \\  agent --as reviewer --board parser --model fable --post-answer 'Review it.'
    \\
;

const board_help =
    \\Usage: agent board [COMMAND] [options]  Coordinate agents via message boards
    \\
    \\Run `agent board` with no arguments to see boards in this worktree (or $AGENT_BOARD status).
    \\Run `agent board COMMAND --help` for focused flags, defaults, and examples.
    \\
    \\Commands:
    \\  list [--all]                         Across worktrees. Add --all for inactive and archived boards
    \\  post [--as NAME] [--share | --to NAME|all] [--await KIND --from A,B] [--kind KIND] [--reply-to SEQ] TEXT|-
    \\                                       Post a message (single-quote or use - for stdin)
    \\  read [--as NAME] [--shared [--before SEQ] | --unread | --after SEQ | --last N | --seqs A,B-C] [--for NAME] [--from NAME] [--kind KIND] [--all-events] [--limit N] [--full]
    \\                                       Read messages (list: limit 50, 1200B previews; --seqs and --full print whole bodies)
    \\  wait [--as NAME] [--reply-to SEQ | --unread | --after SEQ] [--for NAME | --wake-for NAME] [--from NAME] [--kind KIND] [--timeout TIME] [--full]
    \\                                       Block until a matching message arrives
    \\  ack --as NAME (--seqs A,B-C | --all) Mark messages as seen without reading them
    \\  join --as NAME [--role ROLE] [--workdir DIR]
    \\                                       Take a seat from a session the harness did not start
    \\  status                               Show peers, what running ones are doing, the runner, worktrees and claims
    \\  run [--max-turns N] [--detach] [--stop]
    \\                                       Wake seated peers when mail is addressed to them
    \\  claim [--as NAME] PATH...            Declare that NAME is working on files or directories
    \\  unclaim [--as NAME] [PATH...]        Release those claims, or all of NAME's with no PATH
    \\  leave [--as NAME] [--reason TEXT] [--close] [--force]
    \\                                       Give up a seat idempotently (optionally close session)
    \\
    \\  close --board NAME                   Stop and archive after work finishes
    \\  reopen --board NAME                  Allow new work with history intact
    \\  prune --board NAME                   Delete one archived board permanently
    \\
    \\Use --share for FYIs. Mail to all can wake every eligible peer.
    \\Every command takes --state-dir DIR and --json; all but list take --board NAME.
    \\Mail is addressed to a peer by --to, by --to all, or by @NAME anywhere in
    \\its text. Write the bare name to mention a peer without addressing it. With no
    \\--to or --share, a message goes to the first peer it names with @, or else to everyone.
    \\KIND is brief, note (default), question, answer, review, handoff or done.
    \\--board defaults to AGENT_BOARD, --as to AGENT_PEER (post: then coordinator),
    \\and --state-dir to AGENT_STATE_DIR.
    \\A read or wait made --as a seated peer marks what it printed in full as seen;
    \\read --unread then returns only what that peer has yet to see, and
    \\wait --unread blocks until there is something.
    \\Without --after, wait returns at once if any message already matches.
    \\wait exits with 3 on timeout (units s, m, h). Usage errors exit with 2.
    \\
    \\Examples:
    \\  agent board post --board parser --share 'Review complete at #9'
    \\  agent board post --board parser --to all --kind brief --await review --from a,b --timeout 10m 'Review the lexer.'
    \\  agent board read --board parser --shared
    \\  agent board wait --board parser --reply-to 7 --timeout 10m
    \\
;

fn boardSubcommandHelp(verb: BoardVerb) []const u8 {
    return switch (verb) {
        .home, .help => board_help,
        .close =>
        \\Usage: agent board close --board NAME [--state-dir DIR] [--json]
        \\Stop the runner, retire idle harness sessions and release seats, claims and
        \\clean merged worktrees. Busy peers or outstanding work prevent archival.
        \\History stays readable. Repeat safely. Default root: $AGENT_STATE_DIR or ~/.agent.
        \\  agent board close --board parser
        \\  agent board close --board parser --json
        ,
        .reopen =>
        \\Usage: agent board reopen --board NAME [--state-dir DIR] [--json]
        \\Allow new mail and seats. History stays in place. No seats or runner restart.
        \\Default root: $AGENT_STATE_DIR or ~/.agent.
        \\  agent board reopen --board parser
        \\  agent board reopen --board parser --json
        ,
        .prune =>
        \\Usage: agent board prune --board NAME [--state-dir DIR] [--json]
        \\Permanently delete this archived board directory including history and evidence.
        \\Only closed boards with no runner or worktree. Default root: $AGENT_STATE_DIR or ~/.agent.
        \\  agent board list --all
        \\  agent board prune --board parser
        ,

        .list =>
        \\Usage: agent board list [--all] [--state-dir DIR] [--json]
        \\
        \\Show boards with peers, claims or a runner.
        \\  --all             Also show inactive and archived boards
        \\
        \\Flags:
        \\  --state-dir DIR   State root (default: $AGENT_STATE_DIR, then ~/.agent)
        \\  --json            Print {"boards":[...]} JSON object
        \\
        \\Examples:
        \\  agent board list
        \\  agent board list --all --json
        \\
        ,
        .post =>
        \\Usage: agent board post [options] TEXT|-
        \\
        \\Post a message to a board. Use single quotes '...' or - to read from stdin.
        \\
        \\Flags:
        \\  --board NAME      Target board (default: $AGENT_BOARD)
        \\  --as NAME         Sender name (default: $AGENT_PEER, then coordinator)
        \\  --share           History only. No mail or wakes, even with mentions
        \\  --to NAME|all     Mail. Defaults to first @name anywhere, then all.
        \\                    Every @name is addressed. All can wake the whole team.
        \\  --await KIND      Collect linked replies of this kind. Start a runner first.
        \\  --from A,B        Required respondents for --to all (direct defaults to target)
        \\  --timeout TIME    Collection timeout in s/m/h (default none, exit 3)
        \\  --kind KIND       brief, note (default), question, answer, review, handoff, or done
        \\  --reply-to SEQ    Sequence number this message replies to (>= 1)
        \\  --json            Print the stored record, or one report with --await
        \\  --state-dir DIR   State root (default: $AGENT_STATE_DIR, then ~/.agent)
        \\
        \\Examples:
        \\  agent board post --board parser --share 'Review complete at #9'
        \\  agent board post --board parser --to all --kind brief --await review --from a,b --timeout 10m 'Review the lexer.'
        \\  printf '%s' "$body" | agent board post --board parser --to all -
        \\
        ,
        .read =>
        \\Usage: agent board read [options]
        \\
        \\Read messages from a board and print the next --after cursor.
        \\The list view caps at 50 messages and shows 1200-byte previews. --full and
        \\--seqs print each message whole, as a header line and then its text.
        \\--json prints JSONL + cursor (head for --seqs/--unread), or one --shared page.
        \\Read --as a seated peer, every message printed whole is marked seen for it.
        \\
        \\Flags:
        \\  --board NAME      Target board (default: $AGENT_BOARD)
        \\  --as NAME         Who is reading (default: $AGENT_PEER)
        \\  --shared          Browse all messages without marking seen (last 12)
        \\  --before SEQ      Older shared page. Use --limit N for its size
        \\  --unread          Only messages for the reader that it has yet to see
        \\  --after SEQ       Only records with seq > SEQ (default: 0)
        \\  --last N          Return only the last N matching messages (oldest-first)
        \\  --seqs A,B-C      Read exact sequence numbers/ranges, untruncated by default
        \\  --for NAME        Inbox for NAME: direct to NAME, @all, or inline @NAME mentions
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
        \\Wait until at least one matching message exists on the board.
        \\Without --after, wait returns at once if any message already matches.
        \\Exit 3 on timeout with the cursor or a partial reply report.
        \\
        \\Flags:
        \\  --board NAME      Target board (default: $AGENT_BOARD)
        \\  --as NAME         Who is waiting (default: $AGENT_PEER)
        \\  --reply-to SEQ    Collect saved request, or add --from A,B --kind KIND.
        \\                    Returns full replies, exit 1 for terminal missing replies.
        \\                    --json prints one report for collection.
        \\  --unread          Wake when the waiter has a message it has yet to see, and
        \\                    return those. Needs no --after; with one, only later messages count
        \\  --after SEQ       Only records with seq > SEQ (default: 0)
        \\  --for NAME        Wake and return only messages for NAME (direct, @all, or @NAME)
        \\  --wake-for NAME   Wake on messages for NAME, but return ALL messages since --after
        \\  --from NAME       Only records sent by NAME
        \\  --kind KIND       Filter by brief, note, question, answer, review, handoff, or done
        \\  --timeout TIME    Stop waiting after TIME (units: s, m, h; default: none)
        \\  --full            Disable 1200-byte body truncation in text output
        \\  --json            Print JSONL records followed by {"type":"cursor","seq":N}
        \\  --state-dir DIR   State root (default: $AGENT_STATE_DIR, then ~/.agent)
        \\
        \\Examples:
        \\  agent board wait --board parser --as reviewer --unread --timeout 10m
        \\  agent board wait --board parser --wake-for reviewer --after 7 --timeout 10m
        \\  agent board wait --board parser --reply-to 7 --timeout 10m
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
        \\Wake the board's seated peers. Whenever unread mail is addressed to a peer
        \\that is not in a turn, start a background turn for it on that mail. Peers
        \\run at the same time as each other; one peer's turns run one after another.
        \\A peer nobody addresses stays asleep and costs nothing. The coordinator is
        \\never woken: it waits with agent board wait --wake-for coordinator.
        \\
        \\Runs until interrupted. One runner per board. A turn that fails is reported
        \\to coordinator once and its mail is not offered again automatically.
        \\
        \\Flags:
        \\  --board NAME      Target board (default: $AGENT_BOARD)
        \\  --max-turns N     Turns the runner may start between two messages from
        \\                    outside the team (default 30). When more are due it
        \\                    tells coordinator and waits for an outside message
        \\  --detach          Run in the background and print the runner's pid
        \\  --stop            Stop the board's runner
        \\  --json            Print the receipt of --detach or --stop as JSON
        \\  --state-dir DIR   State root (default: $AGENT_STATE_DIR, then ~/.agent)
        \\
        \\Examples:
        \\  agent --as author --board parser --model fable
        \\  agent --as verifier --board parser --model sol --access read-only
        \\  agent board run --board parser --detach
        \\  agent board post --board parser --to author --kind brief 'Fix the tokenizer, then hand it to the verifier.'
        \\  agent board wait --board parser --wake-for coordinator --timeout 30m
        \\  agent board run --board parser --stop
        \\
        ,
        .mcp =>
        \\Usage: agent board mcp --board NAME --as NAME [--state-dir DIR]
        \\
        \\Serve the board to one seated peer as two MCP tools over stdio:
        \\board_post and board_read. The harness starts this for a peer's provider,
        \\so that a peer without a shell or without write access can still post.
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

const skill_help =
    \\Usage: agent skill [COMMAND] [options]   Teach other agents to use agent boards
    \\
    \\  (no command)                         Show each skill's state in each app:
    \\                                       missing, current or stale
    \\  install                              Write or repair the skills. Prints
    \\                                       nothing when every copy is current
    \\  show NAME                            Print one skill's SKILL.md
    \\
    \\Skills:
    \\  agent-boards-peer     Read, post and wait on a board as one of its peers
    \\  agent-orchestrator    Coordinate Claude, Codex and Gemini workers on a board
    \\
    \\Options:
    \\  --target APP          claude, codex, agy or all (default all)
    \\  --json                Print one JSON object
    \\
    \\Skills go to ~/.claude/skills, ~/.codex/skills and ~/.gemini/config/skills
    \\(CLAUDE_CONFIG_DIR and CODEX_HOME move the first two). Installed commands
    \\name this executable by path unless `agent` on PATH already is this one.
    \\A peer seated with --as gets the board conventions in its first turn and
    \\needs no skill.
    \\
    \\  agent skill
    \\  agent skill install --target codex
    \\  agent skill show agent-boards-peer
    \\
;

const secret_help =
    \\Usage: agent secret COMMAND [options]   Manage secrets in the native OS keyring
    \\
    \\  set NAME                             Store a secret from stdin or a hidden prompt
    \\  list [--json]                        List stored secret names and metadata
    \\  delete NAME                          Remove a secret from the vault
    \\
    \\Secret values are never accepted as command-line arguments.
    \\When running headless without a keyring, set the router's environment variable
    \\(for example DIFFUSION_API_KEY) instead.
    \\
    \\  agent secret set diffusion
    \\  agent secret list --json
    \\  agent secret delete diffusion
    \\
;

const store = @import("store.zig");
const skill = @import("skill.zig");
const Provider = store.Provider;

const Config = @import("config.zig");
const Catalog = @import("catalog.zig");
const selection_cli = @import("selection.zig");
const inspect = @import("inspect.zig");
const plugin = @import("plugin.zig");
const presence = @import("presence.zig");
const dashboard = @import("home.zig");
const dispatch = @import("dispatch.zig");
const runner = @import("runner.zig");
const gather = @import("gather.zig");
const board_mcp = @import("board_mcp.zig");
const harness_args = @import("harness_args.zig");

test {
    _ = gather;
    _ = runner;
    _ = harness_args;
    _ = selection_cli;
    _ = Catalog;
    _ = Config;
    _ = dashboard;
    _ = plugin;
    _ = presence;
    _ = inspect;
    _ = skill;
}

pub const EventMode = enum { none, action, live };
pub const Tier = enum { action, live, debug };

pub fn tier(tag: std.meta.Tag(agent.Event)) Tier {
    return switch (tag) {
        .run_started,
        .session_bound,
        .run_finished,
        .session_closed,
        .step_started,
        .text,
        .reasoning,
        .tool_started,
        .tool_finished,
        .file_change,
        .diagnostic,
        .step_ended,
        => .action,
        .part_started, .part_delta, .step_streamed => .live,
        .raw_native => .debug,
    };
}

test "every event encodes via Json(agent.Event) and has a tier" {
    _ = Json(agent.Event);
    for (std.enums.values(std.meta.Tag(agent.Event))) |tag| {
        const expected: Tier = switch (tag) {
            .part_started, .part_delta, .step_streamed => .live,
            .raw_native => .debug,
            else => .action,
        };
        try std.testing.expectEqual(expected, tier(tag));
    }
}

/// The `--json` envelope. `output` stays a string even for structured answers.
const RunResult = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    session_id: []const u8,
    run_id: []const u8,
    provider: store.Provider,
    transport: store.Transport,
    model: ?[]const u8 = null,
    effort: ?agent.Effort = null,
    access: agent.Access,
    output: []const u8,
    usage: agent.Usage = .{},
    resumable: bool,
    resume_command: ?[]const u8 = null,
    posted_seq: ?u64 = null,
    warning: ?[]const u8 = null,
};

/// The `--json` object of a failed command. The session fields are present once
/// there is a session.
const RunFailure = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    @"error": []const u8,
    status: []const u8,
    session_id: ?[]const u8 = null,
    run_id: ?[]const u8 = null,
    access: ?agent.Access = null,
    /// Present only when the session is resumable.
    resume_command: ?[]const u8 = null,
    warning: ?[]const u8 = null,
    /// An answer that arrived before the failure.
    output: ?[]const u8 = null,
};

/// Why a command failed, for a caller that decides what to do next.
const Status = enum { usage, not_found, busy, closed, idle, timeout, interrupted, failed };

fn statusOf(err: anyerror) Status {
    return switch (err) {
        error.UnknownOption,
        error.UnexpectedArgument,
        error.MissingOptionValue,
        error.MissingPrompt,
        error.InvalidPrompt,
        error.PromptTooLarge,
        error.InvalidEventsMode,
        error.InvalidDuration,
        error.InvalidSessionId,
        error.MissingSessionId,
        error.InvalidPeerName,
        error.InvalidBoardName,
        error.MissingBoard,
        error.InvalidAccess,
        error.InvalidEffort,
        error.EffortConflict,
        error.UnknownProvider,
        error.InvalidModel,
        error.MissingDefaultModel,
        error.MissingProviderDefault,
        error.ModelProviderMismatch,
        error.ModelConflict,
        error.ProviderConflict,
        error.RouterConflict,
        error.WorkdirConflict,
        error.InvalidSchema,
        error.InvalidResultFile,
        error.InvalidStateDir,
        error.InvalidHarnessArgs,
        error.UnsupportedHarnessArgs,
        error.HarnessArgsConflict,
        error.HarnessArgsAccessConflict,
        error.CodexForkUnsupported,
        error.AgyForkUnsupported,
        error.AgyWorkspaceUnsupported,
        error.ClaudeWorkspaceUnsupported,
        error.InvalidSecretName,
        error.InvalidApiKeyEnv,
        error.InvalidBaseUrl,
        error.MissingApiKeyEnv,
        error.MissingAuthSource,
        error.NotAGitCheckout,
        error.WorktreeAccessConflict,
        => .usage,
        error.UnknownModel,
        error.UnknownRouter,
        error.MissingRole,
        error.SessionNotFound,
        error.PeerNotFound,
        error.FileNotFound,
        => .not_found,
        error.SessionBusy, error.ThreadBusy, error.PeerAlreadyJoined, error.WorktreeUnavailable => .busy,
        error.SessionClosed, error.SessionClosing, error.ThreadArchived => .closed,
        error.SessionIdle => .idle,
        error.IdleTimeout, error.TurnTimedOut => .timeout,
        error.TurnInterrupted, error.Cancelled, error.Canceled, error.SessionPending => .interrupted,
        else => .failed,
    };
}

test "a run result omits absent fields and keeps structured output a string" {
    var out: Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try Json(RunResult).encode(&out.writer, .{
        .session_id = "session_1",
        .run_id = "run_1",
        .provider = .codex,
        .transport = .codex_exec,
        .access = .full,
        .output = "{\"n\":1}",
        .resumable = false,
    });
    try std.testing.expect(std.mem.find(u8, out.written(), "\"output\":\"{\\\"n\\\":1}\"") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "resume_command") == null);
}

const stderr_tail_bytes = 2048;

/// The end of valid UTF-8 `bytes`, starting on a codepoint boundary.
fn tailUtf8(bytes: []const u8, max_bytes: usize) struct { slice: []const u8, truncated: bool } {
    if (bytes.len <= max_bytes) return .{ .slice = bytes, .truncated = false };
    var start = bytes.len - max_bytes;
    while (start < bytes.len and (bytes[start] & 0xC0) == 0x80) start += 1;
    return .{ .slice = bytes[start..], .truncated = true };
}

test "the output tail never splits a codepoint" {
    const testing = std.testing;
    const max = stderr_tail_bytes;
    const filler: [max + 1]u8 = @splat('a');

    for ([_][]const u8{ "", "short", filler[0..max] }) |text| {
        const tail = tailUtf8(text, max);
        try testing.expect(!tail.truncated);
        try testing.expectEqualStrings(text, tail.slice);
    }
    const ascii = tailUtf8(&filler, max);
    try testing.expect(ascii.truncated);
    try testing.expectEqual(max, ascii.slice.len);

    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    for ([_][]const u8{ "¢", "€", "💡" }) |codepoint| {
        // Put the cut after each byte inside the codepoint.
        for (1..codepoint.len) |cut| {
            var buf: [max + 4]u8 = undefined;
            const text = try std.fmt.bufPrint(&buf, "{s}{s}", .{ codepoint, filler[0 .. max - (codepoint.len - cut)] });
            const tail = tailUtf8(text, max);
            try testing.expect(tail.truncated);
            try testing.expectEqualStrings(text[codepoint.len..], tail.slice);
            try testing.expect(std.unicode.utf8ValidateSlice(tail.slice));
            out.clearRetainingCapacity();
            try Json(agent.Event).encode(&out.writer, .{ .tool_finished = .{
                .id = "tool",
                .ok = true,
                .output = tail.slice,
                .output_bytes = text.len,
                .truncated = tail.truncated,
            } });
        }
    }
}

/// A shell command that continues or closes a session. A resumed turn resolves
/// access afresh, so the command always states the access level when given.
fn command(arena: Allocator, executable: []const u8, state: []const u8, verb: []const u8, id: []const u8, access: ?agent.Access) ![]const u8 {
    const target = try std.fmt.allocPrint(arena, "--{s} {s}", .{ verb, id });
    return handoff(arena, executable, state, target, access);
}

/// A shell command that gives a named peer its next turn.
fn peerCommand(arena: Allocator, executable: []const u8, state: []const u8, board_name: []const u8, peer_name: []const u8, access: ?agent.Access) ![]const u8 {
    const target = try std.fmt.allocPrint(arena, "--board {s} --to {s}", .{ try shellQuote(arena, board_name), peer_name });
    return handoff(arena, executable, state, target, access);
}

fn shellQuote(arena: Allocator, text: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "'{s}'", .{try std.mem.replaceOwned(u8, arena, text, "'", "'\\''")});
}

fn handoff(arena: Allocator, executable: []const u8, state: []const u8, target: []const u8, access: ?agent.Access) ![]const u8 {
    const base = try std.fmt.allocPrint(arena, "{s} --state-dir {s} {s}", .{ try shellQuote(arena, executable), try shellQuote(arena, state), target });
    const level = access orelse return base;
    return std.fmt.allocPrint(arena, "{s} --access {t}", .{ base, level });
}

/// How to run this program again: `agent` when it was found on PATH, and
/// otherwise its full path.
fn programName(init: std.process.Init, argv0: []const u8) ![]const u8 {
    const arena = init.arena.allocator();
    if (std.mem.findScalar(u8, argv0, '/') == null) return formatShellArg(arena, argv0);
    return formatShellArg(arena, invokedPath(init) catch argv0);
}

/// Whether `state` is the root a command uses when it names none.
fn defaultState(init: std.process.Init, state: []const u8) !bool {
    const arena = init.arena.allocator();
    const home = Config.nonempty(init.environ_map.get("HOME")) orelse return false;
    const default = resolvePath(init.io, arena, try std.fs.path.join(arena, &.{ home, ".agent" })) catch return false;
    return eql(u8, default, state);
}

/// The command that gives a session its next turn, ready to copy once PROMPT is
/// replaced. It names the state root only when that is not the default one.
fn resumeLine(init: std.process.Init, state: []const u8, target: []const u8, access: agent.Access) ![]const u8 {
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    const elsewhere = !try defaultState(init, state);
    return std.fmt.allocPrint(arena, "{s}{s} {s} --access {t} 'PROMPT'", .{
        try programName(init, argv[0]),
        try formatStateDirFlag(arena, if (elsewhere) state else null),
        target,
        access,
    });
}

test "session handoff quotes paths and always states access when given" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const base = "'/opt/team'\\''s tools/agent' --state-dir '/var/team'\\''s state' --resume session_0123456789abcdef";
    for ([_]struct { ?agent.Access, []const u8 }{
        .{ null, base },
        .{ .full, base ++ " --access full" },
        .{ .@"read-only", base ++ " --access read-only" },
        .{ .workspace, base ++ " --access workspace" },
    }) |case| {
        const actual = try command(arena, "/opt/team's tools/agent", "/var/team's state", "resume", "session_0123456789abcdef", case[0]);
        try std.testing.expectEqualStrings(case[1], actual);
    }
}

test "a board turn hands off by peer name" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const base = "'/opt/team'\\''s tools/agent' --state-dir '/var/team'\\''s state' --board 'parser' --to amy";
    for ([_]struct { ?agent.Access, []const u8 }{
        .{ null, base },
        .{ .full, base ++ " --access full" },
        .{ .@"read-only", base ++ " --access read-only" },
        .{ .workspace, base ++ " --access workspace" },
    }) |case| {
        const actual = try peerCommand(arena, "/opt/team's tools/agent", "/var/team's state", "parser", "amy", case[0]);
        try std.testing.expectEqualStrings(case[1], actual);
    }
}

/// Keeps stamped event timestamps monotonic across threads and clock steps.
var last_event_ts_ms: std.atomic.Value(i64) = .init(0);

fn nextEventTs(io: Io) i64 {
    const ts = store.now(io);
    const prev = last_event_ts_ms.rmw(.Max, ts, .monotonic);
    return @max(prev, ts);
}

fn stampEvent(event: *agent.Event, io: Io) void {
    switch (event.*) {
        inline else => |*payload| if (payload.ts_ms == 0) {
            payload.ts_ms = nextEventTs(io);
        },
    }
}

/// Where a command's result and its failure go.
const Layout = enum {
    /// All on stdout, with nothing on stderr except `--events`.
    document,
    /// One JSON object on stdout.
    json,
    /// `--output-schema`: stdout has only the answer. The rest is on stderr.
    answer,
    /// Board, secret and config commands. Failures go to stderr as plain text.
    plain,
};

/// The lines that open a turn's document.
const Head = struct {
    session: []const u8,
    access: agent.Access,
    /// The command for the session's next turn. It is printed once the turn
    /// has ended, and only if the session can take another.
    @"resume": []const u8,
    /// The peer's own Git worktree, when it has one.
    worktree: ?agent.Board.Worktree = null,

    fn write(self: Head, writer: *Io.Writer) !void {
        try writer.print("session: {s}\naccess: {t}\n", .{ self.session, self.access });
        if (self.worktree) |worktree| try writer.print("worktree: {s}\nbranch: {s}\n", .{ worktree.path, worktree.branch });
        try writer.flush();
    }
};

/// One invocation's output. It prints a turn's head once, whichever of the
/// start and a failure comes first.
const Output = struct {
    io: Io,
    events: EventMode = .none,
    layout: Layout = .document,
    /// Stderr needs no further message, such as after `run_finished`.
    reported: bool = false,
    /// Stderr.
    writer: *Io.Writer,
    stdout: *Io.Writer,
    head: ?Head = null,
    head_written: bool = false,
    run_id: ?[]const u8 = null,
    /// Set while the session can take another turn. `--json` prints it, and a
    /// document prints the head's shorter `resume` line.
    resume_command: ?[]const u8 = null,
    /// A control receipt's own word, in place of the error's `Status`.
    receipt: ?agent.control.ReceiptStatus = null,
    warnings: []const u8 = "",
    /// An answer to deliver along with the failure.
    answer: ?[]const u8 = null,
    /// Where a `--detach` launcher waits to hear what became of this turn.
    admission: ?[]const u8 = null,
    peer: []const u8 = "",

    /// Tells the launcher once. Later calls do nothing.
    fn admit(self: *Output, admission: dispatch.Admission) void {
        const path = self.admission orelse return;
        self.admission = null;
        dispatch.report(self.io, path, admission) catch {};
    }

    const Failure = struct { @"error": []const u8, status: []const u8 };

    /// Where the document goes. Null when `--events` has stderr to itself.
    fn document(self: *const Output) ?*Io.Writer {
        return switch (self.layout) {
            .document => self.stdout,
            .answer => if (self.events == .none) self.writer else null,
            .json, .plain => null,
        };
    }

    fn writeHead(self: *Output) !void {
        const head = self.head orelse return;
        if (self.head_written) return;
        self.head_written = true;
        if (self.document()) |writer| try head.write(writer);
    }

    /// Printed outside the TOON encoder, which would quote the command.
    fn writeResume(self: *const Output, writer: *Io.Writer) !void {
        const head = self.head orelse return;
        if (self.resume_command == null) return;
        try writer.print("resume: {s}\n", .{head.@"resume"});
        try writer.flush();
    }

    /// Something went wrong that does not fail the command.
    fn warn(self: *Output, arena: Allocator, message: []const u8) void {
        self.emit(.{ .diagnostic = .{ .message = message } }) catch {};
        if (self.layout == .plain) return;
        self.warnings = if (self.warnings.len == 0) message else std.fmt.allocPrint(arena, "{s} {s}", .{ self.warnings, message }) catch return;
    }

    fn warning(self: *const Output) ?[]const u8 {
        return if (self.warnings.len == 0) null else self.warnings;
    }

    /// The end of a turn's document. The answer goes last and exactly as the
    /// model wrote it.
    fn writeAnswer(self: *Output, answer: []const u8, posted_seq: ?u64) !void {
        try self.writeHead();
        if (self.document()) |writer| {
            if (posted_seq) |seq| try toonLine(writer, struct { posted: u64 }{ .posted = seq });
            if (self.warning()) |text| try toonLine(writer, struct { warning: []const u8 }{ .warning = text });
            try self.writeResume(writer);
        }
        if (self.layout == .document) try self.stdout.writeAll("answer:\n");
        try self.stdout.writeAll(answer);
        try self.stdout.flush();
    }

    fn fail(self: *Output, err: anyerror, message: []const u8) !void {
        if (!self.reported and (self.events != .none or self.layout == .plain))
            self.emit(.{ .diagnostic = .{ .message = message, .failure = true } }) catch {};
        const status = if (self.receipt) |receipt| @tagName(receipt) else @tagName(statusOf(err));
        switch (self.layout) {
            .plain => return,
            .json => return store.line(self.stdout, RunFailure{
                .@"error" = message,
                .status = status,
                .session_id = if (self.head) |head| head.session else null,
                .run_id = self.run_id,
                .access = if (self.head) |head| head.access else null,
                .resume_command = self.resume_command,
                .warning = self.warning(),
                .output = self.answer,
            }),
            .document, .answer => {},
        }
        try self.writeHead();
        if (self.document()) |writer| {
            if (self.warning()) |text| try toonLine(writer, struct { warning: []const u8 }{ .warning = text });
            try toonLine(writer, Failure{ .@"error" = message, .status = status });
            try self.writeResume(writer);
        }
        if (self.answer) |answer| {
            if (self.layout == .document) try self.stdout.writeAll("answer:\n");
            try self.stdout.writeAll(answer);
            try self.stdout.flush();
        }
    }

    fn emit(self: Output, event: agent.Event) !void {
        var stamped = event;
        stampEvent(&stamped, self.io);
        switch (self.events) {
            .none => {
                if (stamped != .diagnostic or self.layout != .plain) return;
                try self.writer.print("{s}\n", .{stamped.diagnostic.message});
                return self.writer.flush();
            },
            .action => if (tier(stamped) != .action) return,
            .live => if (tier(stamped) == .debug) return,
        }
        switch (stamped) {
            .reasoning => |reasoning| if (reasoning.text.len == 0) return,
            .tool_finished => |result| {
                const tail = tailUtf8(result.output, stderr_tail_bytes);
                var shown = result;
                shown.output_bytes = result.output_bytes orelse result.output.len;
                shown.output = tail.slice;
                shown.truncated = tail.truncated;
                return store.line(self.writer, agent.Event{ .tool_finished = shown });
            },
            else => {},
        }
        return store.line(self.writer, stamped);
    }

    fn announce(self: Output, session_path: []const u8, session_id: []const u8, turn: store.Pending, resume_command: []const u8) !void {
        if (self.events != .none) return self.emit(.{ .run_started = .{
            .session_id = session_id,
            .run_id = turn.run_id,
            .session_path = session_path,
            .access = turn.access,
            .resume_command = resume_command,
        } });
    }

    /// `resume_command` is null when the session cannot take another turn, and
    /// `diagnostic` is null on success.
    fn finished(self: Output, attempt: store.Attempt, resume_command: ?[]const u8, posted_seq: ?u64, diagnostic: ?[]const u8) !void {
        if (self.events != .none) return self.emit(.{ .run_finished = .{
            .ok = diagnostic == null,
            .diagnostic = diagnostic,
            .usage = attempt.usage,
            .resumable = resume_command != null,
            .resume_command = resume_command,
            .access = attempt.pending.access,
            .posted_seq = posted_seq,
        } });
    }

    fn closed(self: Output, s: store.Session) !void {
        const event = closedEvent(s);
        if (self.events != .none) try self.emit(event);
        if (self.layout == .document) {
            const Closed = struct {
                pub const json_schema = .{ .require_nullable_fields = false };

                session: []const u8,
                status: Status,
                release: store.Release,
                warning: ?[]const u8,
            };
            return toonLine(self.stdout, Closed{ .session = s.id, .status = .closed, .release = s.release, .warning = event.session_closed.warning });
        }
        if (self.events != .none) return;
        try self.writer.print("Closed {s} ({t})\n", .{ s.id, s.release });
        if (event.session_closed.warning) |message| try self.writer.print("{s}\n", .{message});
        try self.writer.flush();
    }
};

fn closedEvent(s: store.Session) agent.Event {
    const warning: ?[]const u8 = if (s.release == .unconfirmed) "Native release unconfirmed. Prior work may still be running." else null;
    return .{ .session_closed = .{ .session_id = s.id, .release = s.release, .warning = warning } };
}

test "stderr tiers filter events and shorten only tool output" {
    const testing = std.testing;
    const long: [stderr_tail_bytes + 10]u8 = @splat('x');
    const events = [_]agent.Event{
        .{ .part_delta = .{ .step = 1, .index = 0, .kind = .text, .delta = "h" } },
        .{ .reasoning = .{ .text = "" } },
        .{ .raw_native = .{ .json = "{}" } },
        .{ .diagnostic = .{ .message = "refused", .failure = true } },
        .{ .tool_finished = .{ .id = "t", .ok = true, .output = &long } },
    };
    for ([_]struct { EventMode, usize }{ .{ .none, 1 }, .{ .action, 2 }, .{ .live, 3 } }) |case| {
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        const output: Output = .{ .io = testing.io, .events = case[0], .layout = .plain, .writer = &out.writer, .stdout = &out.writer };
        for (events) |event| {
            if (event == .tool_finished) try testing.expectEqual(long.len, event.tool_finished.output.len);
            try output.emit(event);
        }
        const text = out.written();
        try testing.expectEqual(case[1], std.mem.countScalar(u8, text, '\n'));
        if (case[0] == .none) {
            try testing.expectEqualStrings("refused\n", text);
            continue;
        }
        for ([_][]const u8{ "\"ts_ms\":", "\"failure\":true", "\"output_bytes\":2058", "\"truncated\":true" }) |field| {
            try testing.expect(std.mem.find(u8, text, field) != null);
        }
    }
}

const doing_detail_bytes = 300;

/// What a tool call acts on, the same way for every provider: its path or the
/// command itself, and the model's own label only when there is neither.
fn toolDetail(scratch: Allocator, call: agent.ToolCall) ![]const u8 {
    if (call.path) |path| return path;
    if (call.input_json) |json| {
        if (std.json.parseFromSlice(std.json.Value, scratch, json, .{})) |parsed| {
            if (parsed.value == .object) for (parsed.value.object.values()) |value| {
                if (value == .string) return value.string;
            };
        } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    }
    const label = call.description orelse return "";
    // Codex reports the command inside the login shell that runs it.
    const flag = " -lc ";
    const at = std.mem.find(u8, label, flag) orelse return label;
    if (std.mem.findAny(u8, label[0..at], " '\"") != null) return label;
    const cmd = label[at + flag.len ..];
    if (cmd.len >= 2 and (cmd[0] == '\'' or cmd[0] == '"') and cmd[cmd.len - 1] == cmd[0])
        return cmd[1 .. cmd.len - 1];
    return cmd;
}

/// Tracks the running turn's current activity in memory and writes advisory
/// `progress.json` snapshots without fsync.
const ProgressTracker = struct {
    const OpenTool = struct {
        id: []const u8,
        name: []const u8,
        detail: []const u8,
    };

    gpa: Allocator,
    step_arena: std.heap.ArenaAllocator,
    open_tools: std.ArrayList(OpenTool) = .empty,
    doing: ?[]const u8 = null,

    fn init(gpa: Allocator) ProgressTracker {
        return .{ .gpa = gpa, .step_arena = .init(gpa) };
    }

    fn deinit(self: *ProgressTracker) void {
        self.open_tools.deinit(self.gpa);
        self.step_arena.deinit();
    }

    fn formatTool(arena: Allocator, verb: []const u8, name: []const u8, detail: []const u8) ![]const u8 {
        return std.fmt.allocPrint(arena, "{s} {s}{s}{s}", .{ verb, name, if (detail.len == 0) "" else ": ", detail });
    }

    /// Updates `doing` from an event and returns true when a progress write is warranted.
    fn apply(self: *ProgressTracker, event: agent.Event) !bool {
        switch (event) {
            .step_started => {
                self.open_tools.clearRetainingCapacity();
                _ = self.step_arena.reset(.{ .retain_with_limit = 64 * 1024 });
                self.doing = "thinking";
                return true;
            },
            .tool_started => |call| {
                const a = self.step_arena.allocator();
                var detail_scratch: std.heap.ArenaAllocator = .init(self.gpa);
                defer detail_scratch.deinit();
                const raw_detail = try toolDetail(detail_scratch.allocator(), call);
                const detail = try a.dupe(u8, agent.Board.truncateUtf8Prefix(raw_detail, doing_detail_bytes));
                const entry: OpenTool = .{
                    .id = try a.dupe(u8, call.id),
                    .name = try a.dupe(u8, call.name),
                    .detail = detail,
                };
                try self.open_tools.append(self.gpa, entry);
                self.doing = try formatTool(a, "running", entry.name, entry.detail);
                return true;
            },
            .tool_finished => |result| {
                const a = self.step_arena.allocator();
                var removed: ?OpenTool = null;
                var idx = self.open_tools.items.len;
                while (idx > 0) {
                    idx -= 1;
                    if (eql(u8, self.open_tools.items[idx].id, result.id)) {
                        removed = self.open_tools.orderedRemove(idx);
                        break;
                    }
                }
                if (self.open_tools.items.len > 0) {
                    const active = self.open_tools.items[self.open_tools.items.len - 1];
                    self.doing = try formatTool(a, "running", active.name, active.detail);
                    return true;
                }
                if (removed) |done| {
                    self.doing = try formatTool(a, "ran", done.name, done.detail);
                    return true;
                }
                return false;
            },
            .text, .reasoning => |said| {
                if (said.text.len == 0) return false;
                if (self.open_tools.items.len == 0) {
                    const a = self.step_arena.allocator();
                    const verb = if (event == .text) "wrote" else "thought";
                    self.doing = try std.fmt.allocPrint(a, "{s}: {s}", .{
                        verb,
                        agent.Board.truncateUtf8Prefix(said.text, doing_detail_bytes),
                    });
                }
                return true;
            },
            else => return false,
        }
    }

    fn observe(self: *ProgressTracker, io: Io, dir: Io.Dir, event: agent.Event) void {
        const should_write = self.apply(event) catch return;
        if (!should_write) return;
        store.writeProgress(io, dir, .{
            .last_event_ms = store.now(io),
            .doing = self.doing,
        }) catch {};
    }
};

test "ProgressTracker names the running tool, or else the latest thing that ended, and ignores part_delta" {
    const gpa = std.testing.allocator;
    const step: agent.Event = .{ .step_started = .{ .step = 2 } };
    const read: agent.Event = .{ .tool_started = .{ .id = "a", .name = "Read", .path = "/src/main.zig" } };
    const build: agent.Event = .{ .tool_started = .{ .id = "b", .name = "Bash", .description = "Build it", .input_json = "{\"timeout\":5,\"command\":\"zig build\"}" } };
    const shell: agent.Event = .{ .tool_started = .{ .id = "c", .name = "command", .description = "/usr/bin/bash -lc 'sleep 45'" } };
    const labelled: agent.Event = .{ .tool_started = .{ .id = "d", .name = "Task", .description = "Review the diff" } };
    const read_done: agent.Event = .{ .tool_finished = .{ .id = "a", .ok = true, .output = "" } };
    const build_done: agent.Event = .{ .tool_finished = .{ .id = "b", .ok = true, .output = "" } };
    const text: agent.Event = .{ .text = .{ .text = "Two left." } };
    const delta: agent.Event = .{ .part_delta = .{ .step = 2, .index = 0, .kind = .text, .delta = "hi" } };

    const Case = struct { events: []const agent.Event, expected: ?[]const u8 };
    for ([_]Case{
        .{ .events = &.{}, .expected = null },
        .{ .events = &.{step}, .expected = "thinking" },
        .{ .events = &.{ read, read_done, step }, .expected = "thinking" },
        .{ .events = &.{ step, read, build, build_done }, .expected = "running Read: /src/main.zig" },
        .{ .events = &.{ step, read, build, read_done, build_done }, .expected = "ran Bash: zig build" },
        .{ .events = &.{ step, read, read_done, text }, .expected = "wrote: Two left." },
        .{ .events = &.{ step, shell }, .expected = "running command: sleep 45" },
        .{ .events = &.{ step, labelled }, .expected = "running Task: Review the diff" },
        .{ .events = &.{ step, text, build }, .expected = "running Bash: zig build" },
    }) |case| {
        var tracker: ProgressTracker = .init(gpa);
        defer tracker.deinit();
        for (case.events) |ev| _ = try tracker.apply(ev);
        if (case.expected) |expected|
            try std.testing.expectEqualStrings(expected, tracker.doing.?)
        else
            try std.testing.expect(tracker.doing == null);
    }

    var tracker: ProgressTracker = .init(gpa);
    defer tracker.deinit();
    try std.testing.expect(!try tracker.apply(delta));
}

const Sink = struct {
    output: Output,
    attempt: *store.Attempt,
    arena: Allocator,
    progress: ProgressTracker,
    stderr_lost: bool = false,
    parent: ?store.Owner = null,
    failures: std.ArrayList([]const u8) = .empty,
    /// The provider's last line on stderr, in case it reports nothing better.
    /// A line that says it is an error stays, since advice can follow it.
    last_line: std.ArrayList(u8) = .empty,

    fn deinit(self: *Sink) void {
        store.clearProgress(self.attempt.owner.io, self.attempt.owner.dir);
        self.progress.deinit();
        self.releaseParent();
    }

    /// The provider's own account of what went wrong.
    fn said(self: *const Sink) ?[]const u8 {
        if (self.failures.getLastOrNull()) |message| return message;
        return if (self.last_line.items.len == 0) null else self.last_line.items;
    }

    fn releaseParent(self: *Sink) void {
        if (self.parent) |parent| parent.deinit();
        self.parent = null;
    }

    pub fn onEvent(self: *Sink, event: agent.Event) !void {
        var enriched = event;
        switch (event) {
            .session_bound => |bound| {
                try self.attempt.bind(bound.native_id);
                self.releaseParent();
                enriched.session_bound.session_id = self.attempt.owner.session.id;
            },
            .tool_finished => |result| {
                enriched.tool_finished.output_bytes = result.output_bytes orelse result.output.len;
                enriched.tool_finished.truncated = result.truncated orelse false;
            },
            .step_ended => |step| if (step.session_total != null) {
                self.attempt.usage = .{ .turn = step.turn, .session_total = step.session_total };
            },
            .diagnostic => |d| if (d.failure and d.message.len != 0) {
                // A diagnostic borrows the provider's line buffer. Keep a
                // copy until we know whether this run ended in failure.
                for (self.failures.items) |message| {
                    if (eql(u8, message, d.message)) break;
                } else {
                    try self.failures.append(self.arena, try self.arena.dupe(u8, d.message));
                }
            } else if (std.mem.trim(u8, d.message, &std.ascii.whitespace).len != 0 and
                !std.ascii.startsWithIgnoreCase(self.last_line.items, "error:"))
            {
                self.last_line.clearRetainingCapacity();
                try self.last_line.appendSlice(self.arena, d.message);
            },
            else => {},
        }
        stampEvent(&enriched, self.output.io);
        self.progress.observe(self.attempt.owner.io, self.attempt.owner.dir, enriched);
        if (!self.stderr_lost) self.output.emit(enriched) catch {
            self.stderr_lost = true;
        };
    }
};

fn duration(value: []const u8) !Io.Duration {
    if (value.len < 2) return error.InvalidDuration;
    const scale: i64 = switch (value[value.len - 1]) {
        's' => 1,
        'm' => 60,
        'h' => 3600,
        else => return error.InvalidDuration,
    };
    const count = try std.fmt.parseInt(u32, value[0 .. value.len - 1], 10);
    if (count == 0) return error.InvalidDuration;
    return .fromSeconds(count * scale);
}

test "idle timeout must be positive" {
    for ([_][]const u8{ "0s", "0m", "0h" }) |value| try std.testing.expectError(error.InvalidDuration, duration(value));
    try std.testing.expectEqual(120, (try duration("2m")).toSeconds());
}

fn parseEventsArg(arg: []const u8) error{InvalidEventsMode}!EventMode {
    if (eql(u8, arg, "--events") or eql(u8, arg, "--events=action")) return .action;
    if (eql(u8, arg, "--events=live")) return .live;
    return error.InvalidEventsMode;
}

test "the events mode must be attached and known" {
    const testing = std.testing;
    try testing.expectEqual(EventMode.action, try parseEventsArg("--events"));
    try testing.expectEqual(EventMode.action, try parseEventsArg("--events=action"));
    try testing.expectEqual(EventMode.live, try parseEventsArg("--events=live"));
    for ([_][]const u8{ "--events=", "--events=none", "--events=debug", "--events=Live" }) |arg| {
        try testing.expectError(error.InvalidEventsMode, parseEventsArg(arg));
    }
}

/// Exactly one well-formed JSON document.
fn validateJson(gpa: Allocator, bytes: []const u8) !bool {
    return std.json.validate(gpa, bytes);
}

test "a schema must be one JSON document" {
    const gpa = std.testing.allocator;
    try std.testing.expect(try validateJson(gpa, "{\"type\":\"object\"}\n"));
    for ([_][]const u8{ "", "{", "{type:1}", "{} {}", "{}x" }) |bytes| {
        try std.testing.expect(!try validateJson(gpa, bytes));
    }
}

const Verb = enum { sessions, status, models, roles };

fn commandHelp(verb: ?Verb) []const u8 {
    return switch (verb orelse return help) {
        .sessions =>
        \\Usage: agent sessions [--repo | --all] [--state-dir DIR] [--json]
        \\
        \\List sessions in this Git worktree, or this exact directory outside Git.
        \\  --repo           Include sibling worktrees of this Git repository
        \\  --all            Include all sessions under the state root
        \\  --state-dir DIR  State root (default: $AGENT_STATE_DIR, then ~/.agent)
        \\  --json           Print the session list as JSON
        \\
        \\Examples:
        \\  agent sessions
        \\  agent sessions --repo --json
        \\
        ,
        .status =>
        \\Usage: agent status ID [--full] [--state-dir DIR] [--json]
        \\
        \\Show the saved prompt, current state and latest answer or failure for ID.
        \\Use agent sessions to find the session ID.
        \\  --full           Include the entire first prompt
        \\  --state-dir DIR  State root (default: $AGENT_STATE_DIR, then ~/.agent)
        \\  --json           Print the session status as JSON
        \\
        \\Examples:
        \\  agent status session_0123456789abcdef0123456789abcdef
        \\  agent status session_0123456789abcdef0123456789abcdef --json
        \\
        ,
        else => help,
    };
}

fn commandCorrection(word: []const u8) ?[]const u8 {
    for (word) |byte| if (!std.ascii.isAlphabetic(byte)) return null;
    if (eql(u8, word, "stat")) return "status";
    for (std.enums.values(Verb)) |verb| {
        if (oneEditApart(word, @tagName(verb))) return @tagName(verb);
    }
    for ([_][]const u8{ "board", "secret" }) |verb| {
        if (oneEditApart(word, verb)) return verb;
    }
    return null;
}

fn oneEditApart(a: []const u8, b: []const u8) bool {
    const i = std.mem.findDiff(u8, a, b) orelse return false;
    const left = a[i..];
    const right = b[i..];
    if (left.len == right.len) {
        return eql(u8, left[1..], right[1..]) or
            (left.len >= 2 and left[0] == right[1] and left[1] == right[0] and eql(u8, left[2..], right[2..]));
    }
    if (left.len == right.len + 1) return eql(u8, left[1..], right);
    if (right.len == left.len + 1) return eql(u8, left, right[1..]);
    return false;
}

const Switch = enum { @"--json", @"--explain", @"--create-config", @"--steer", @"--interrupt", @"--repo", @"--all", @"--detach", @"--auto", @"--worktree" };

const ValueOption = enum {
    @"--provider",
    @"--resume",
    @"--fork",
    @"--close",
    @"--state-dir",
    @"--model",
    @"--role",
    @"--effort",
    @"--access",
    @"--idle-timeout",
    @"--output-schema",
    @"--prompt-file",
    @"--result-file",
    @"--workdir",
    @"-C",
    @"--board",
    @"--as",
    @"--to",
    @"--harness-args",
    @"--router",
    @"--api-key-env",
    @"--secret",
};

fn optionValue(arena: Allocator, argv: []const [:0]const u8, i: *usize, attached: ?[]const u8, name: []const u8, diagnostic: *?[]const u8) ![]const u8 {
    if (attached) |value| return value;
    if (i.* == argv.len or Options.looksLikeFlag(argv[i.*]))
        return fail(arena, diagnostic, error.MissingOptionValue, "{s} requires a value. Use {s}=VALUE for a value that starts with a hyphen.", .{ name, name });
    defer i.* += 1;
    return argv[i.*];
}

/// `source` names the flag or variable that supplied the name.
fn peerName(arena: Allocator, source: []const u8, raw: []const u8, diagnostic: *?[]const u8) ![]const u8 {
    return agent.Board.normalizePeerName(raw) catch |err|
        fail(arena, diagnostic, err, "Invalid peer name '{f}' from {s}. " ++ name_rule ++ " The name all is reserved.", .{ escaped(raw, .lower), source });
}

/// Null addresses the whole board.
fn recipientName(arena: Allocator, source: []const u8, raw: []const u8, diagnostic: *?[]const u8) !?[]const u8 {
    return agent.Board.normalizeRecipient(raw) catch |err|
        fail(arena, diagnostic, err, "Invalid recipient '{f}' from {s}. Name a peer, or all. " ++ name_rule, .{ escaped(raw, .lower), source });
}

fn boardName(arena: Allocator, source: []const u8, name: []const u8, diagnostic: *?[]const u8) ![]const u8 {
    agent.Board.validateBoardName(name) catch |err|
        return fail(arena, diagnostic, err, "Invalid board name '{f}' from {s}. " ++ name_rule, .{ escaped(name, .lower), source });
    return name;
}

const name_rule = "Use up to 48 lowercase letters, digits, _ or -, starting with a letter or digit.";

const BoardVerb = enum { home, help, list, post, read, wait, ack, join, status, claim, unclaim, leave, run, close, reopen, prune, mcp };

const BoardOption = enum {
    @"--state-dir",
    @"--json",
    @"--board",
    @"--as",
    @"--to",
    @"--kind",
    @"--share",
    @"--shared",
    @"--before",
    @"--await",
    @"--reply-to",
    @"--after",
    @"--for",
    @"--wake-for",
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
    @"--detach",
    @"--stop",
    @"--unread",
    @"--all",
    @"--role",
    @"--workdir",

    fn appliesTo(self: BoardOption, verb: BoardVerb) bool {
        return switch (self) {
            .@"--state-dir", .@"--json" => true,
            .@"--board" => verb != .list,
            .@"--as" => verb != .list and verb != .status and verb != .run and verb != .close and verb != .reopen and verb != .prune,
            .@"--share", .@"--to", .@"--await" => verb == .post,
            .@"--reply-to", .@"--timeout" => verb == .post or verb == .wait,
            .@"--from" => verb == .post or verb == .read or verb == .wait,
            .@"--kind" => verb == .post or verb == .read or verb == .wait,
            .@"--after", .@"--for" => verb == .read or verb == .wait,
            .@"--shared", .@"--before", .@"--all-events", .@"--limit", .@"--last" => verb == .read,
            .@"--unread" => verb == .read or verb == .wait,
            .@"--seqs" => verb == .read or verb == .ack,
            .@"--full" => verb == .read or verb == .wait,
            .@"--wake-for" => verb == .wait,
            .@"--reason", .@"--close", .@"--force" => verb == .leave,
            .@"--max-turns", .@"--detach", .@"--stop" => verb == .run,
            .@"--all" => verb == .ack or verb == .list,
            .@"--role", .@"--workdir" => verb == .join,
        };
    }

    fn validFlagsFor(verb: BoardVerb) []const u8 {
        return switch (verb) {
            .list => "--all, --state-dir, --json",
            .post => "--board, --as, --share, --to, --kind, --reply-to, --await, --from, --timeout, --json, --state-dir",
            .read => "--board, --as, --shared, --before, --unread, --after, --last, --seqs, --for, --from, --kind, --all-events, --limit, --full, --json, --state-dir",
            .wait => "--board, --as, --unread, --after, --for, --wake-for, --from, --kind, --reply-to, --timeout, --full, --json, --state-dir",
            .ack => "--board, --as, --seqs, --all, --json, --state-dir",
            .join => "--board, --as, --role, --workdir, --json, --state-dir",
            .status, .close, .reopen, .prune => "--board, --json, --state-dir",
            .claim, .unclaim => "--board, --as, --json, --state-dir",
            .leave => "--board, --as, --reason, --close, --force, --json, --state-dir",
            .run => "--board, --max-turns, --detach, --stop, --json, --state-dir",
            .mcp => "--board, --as, --state-dir",
            .home, .help => "--state-dir, --json, --help",
        };
    }

    fn ownerVerbs(self: BoardOption) []const u8 {
        return switch (self) {
            .@"--state-dir", .@"--json" => "all board commands",
            .@"--board" => "post, read, wait, ack, join, status, claim, unclaim, leave, run, close, reopen, prune",
            .@"--as" => "post, read, wait, ack, join, claim, unclaim, leave",
            .@"--share", .@"--to", .@"--await" => "post",
            .@"--reply-to", .@"--timeout" => "post, wait",
            .@"--from" => "post, read, wait",
            .@"--kind" => "post, read, wait",
            .@"--after", .@"--for" => "read, wait",
            .@"--shared", .@"--before", .@"--all-events", .@"--limit", .@"--last" => "read",
            .@"--unread" => "read, wait",
            .@"--seqs" => "read, ack",
            .@"--full" => "read, wait",
            .@"--wake-for" => "wait",
            .@"--reason", .@"--close", .@"--force" => "leave",
            .@"--max-turns", .@"--detach", .@"--stop" => "run",
            .@"--all" => "ack, list",
            .@"--role", .@"--workdir" => "join",
        };
    }
};

const BoardUsageError = struct {
    err: anyerror,
    message: []const u8,
    help: []const u8,
    json: bool = false,
};

fn boardUnknownFlagHint(name: []const u8) ?[]const u8 {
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

fn boardUnknownVerbHint(raw: []const u8) []const u8 {
    if (eql(u8, raw, "peers") or eql(u8, raw, "who") or eql(u8, raw, "members")) return "use 'agent board status --board <board>' to inspect peers";
    if (eql(u8, raw, "send") or eql(u8, raw, "write") or eql(u8, raw, "say")) return "use 'agent board post --board <board> '<message>''";
    if (eql(u8, raw, "ls") or eql(u8, raw, "boards")) return "use 'agent board list'";
    if (eql(u8, raw, "watch") or eql(u8, raw, "poll") or eql(u8, raw, "tail") or eql(u8, raw, "listen"))
        return "use 'agent board wait --board <board> --after <seq> --timeout <duration>'";
    if (eql(u8, raw, "exit") or eql(u8, raw, "quit") or eql(u8, raw, "part"))
        return "use 'agent board leave --board <board> --as <name>'";
    if (eql(u8, raw, "release") or eql(u8, raw, "claims") or eql(u8, raw, "own"))
        return "use 'agent board claim --board <board> --as <name> PATH...', 'agent board unclaim', or 'agent board status' to list claims";
    return "valid board commands: list, post, read, wait, ack, join, status, claim, unclaim, leave, run, close, reopen, prune (or run 'agent board' for live overview; to send a prompt use 'agent -- PROMPT')";
}

fn argvHasJson(argv: []const [:0]const u8) bool {
    for (argv) |arg| {
        if (eql(u8, arg, "--json")) return true;
    }
    return false;
}

fn parseSeqList(arena: Allocator, raw: []const u8) error{ InvalidCharacter, Overflow, OutOfMemory }![]const u64 {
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
const BoardCommand = struct {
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
    share: bool = false,
    shared: bool = false,
    before: ?u64 = null,
    reply_to: ?u64 = null,
    expected: ?agent.Board.MessageKind = null,
    respondents: []const []const u8 = &.{},
    text: ?union(enum) { literal: []const u8, stdin } = null,
    /// `kind` also classifies a posted message.
    filter: agent.Board.ReadFilter = .{},
    after_explicit: bool = false,
    max_turns: ?u32 = null,
    detach: bool = false,
    stop: bool = false,
    wake_for: ?[]const u8 = null,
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
    fn parseCaptured(arena: Allocator, argv: []const [:0]const u8) !BoardCommand {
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
            const hint = try std.fmt.allocPrint(arena, "put the subcommand first: agent board {s} {s} ... (commands: list, post, read, wait, ack, join, status, claim, unclaim, leave, run, close, reopen, prune)", .{ guessed_verb, argv[0] });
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
                .@"--share" => &self.share,
                .@"--shared" => &self.shared,
                .@"--all-events" => &self.filter.all_events,
                .@"--full" => &self.full,
                .@"--close" => &self.close,
                .@"--force" => &self.force,
                .@"--detach" => &self.detach,
                .@"--stop" => &self.stop,
                .@"--unread" => &self.filter.unread,
                .@"--all" => &self.all,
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
                .@"--before" => self.before = std.fmt.parseInt(u64, value, 10) catch 0,
                .@"--share", .@"--shared", .@"--json", .@"--all-events", .@"--full", .@"--close", .@"--force", .@"--detach", .@"--stop", .@"--unread", .@"--all" => unreachable,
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
                .@"--to" => self.to = to: {
                    self.to_given = true;
                    break :to recipientName(arena, name, value, &diag);
                } catch |err|
                    return makeError(arena, argv, self.json, err, diag orelse "invalid recipient", "pass a peer name or 'all'"),
                .@"--for" => self.filter.for_peer = peerName(arena, name, value, &diag) catch |err|
                    return makeError(arena, argv, self.json, err, diag orelse "invalid peer name", name_rule ++ " The name all is reserved."),
                .@"--wake-for" => self.wake_for = peerName(arena, name, value, &diag) catch |err|
                    return makeError(arena, argv, self.json, err, diag orelse "invalid peer name", name_rule ++ " The name all is reserved."),
                .@"--from" => {
                    var names = std.mem.splitScalar(u8, value, ',');
                    var peers: std.ArrayList([]const u8) = .empty;
                    while (names.next()) |raw| {
                        const peer = peerName(arena, name, raw, &diag) catch |err|
                            return makeError(arena, argv, self.json, err, diag orelse "invalid peer name", "use --from NAME or --from NAME,NAME with reply collection");
                        for (peers.items) |prev| if (eql(u8, peer, prev))
                            return makeError(arena, argv, self.json, error.UnexpectedArgument, "duplicate respondent", "name each peer once in --from");
                        try peers.append(arena, peer);
                    }
                    self.respondents = peers.items;
                },
                .@"--await" => self.expected = std.meta.stringToEnum(agent.Board.MessageKind, value) orelse
                    return makeError(arena, argv, self.json, error.InvalidMessageKind, "invalid --await kind", "use --await answer, review, done, brief, note, question or handoff"),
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
                .@"--timeout" => self.timeout = duration(value) catch |err| {
                    const msg = try std.fmt.allocPrint(arena, "invalid --timeout '{f}'", .{escaped(value, .lower)});
                    return makeError(arena, argv, self.json, err, msg, "use a positive whole number with unit s, m, or h (e.g. 30s, 5m, 1h)");
                },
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
        if (self.share and (self.to_given or self.expected != null))
            return makeError(arena, argv, self.json, error.UnexpectedArgument, "--share cannot also address or await peers", "use --share for history only, or --to NAME for mail");
        if ((self.before != null and (!self.shared or self.before == 0)) or (self.shared and (self.after_explicit or self.filter.last != null or self.filter.seqs != null or self.filter.unread or self.filter.for_peer != null or self.respondents.len != 0 or self.filter.kind != null or self.filter.all_events or self.full or self.filter.limit == 0)))
            return makeError(arena, argv, self.json, error.UnexpectedArgument, "shared browsing accepts only a positive page size and optional upper bound", "use board read --shared [--before SEQ] [--limit N]");
        const collecting = verb == .wait and self.reply_to != null;
        if (collecting) {
            if ((self.filter.kind == null) != (self.respondents.len == 0) or self.after_explicit or self.filter.unread or self.filter.for_peer != null or self.wake_for != null)
                return makeError(arena, argv, self.json, error.UnexpectedArgument, "reply collection needs a kind and respondents, without inbox or cursor filters", "use board wait --reply-to SEQ --from NAME,NAME --kind answer [--timeout 5m]");
            self.expected = self.filter.kind;
        } else if (self.expected != null) {
            if (self.to) |target| {
                if (self.respondents.len == 0) self.respondents = try arena.dupe([]const u8, &.{target});
                if (self.respondents.len != 1 or !eql(u8, target, self.respondents[0]))
                    return makeError(arena, argv, self.json, error.UnexpectedArgument, "--from differs from --to", "use --to NAME --await answer or --to all --await answer --from A,B");
            } else if (!self.to_given or self.respondents.len == 0)
                return makeError(arena, argv, self.json, error.UnexpectedArgument, "name the recipients to await", "use --to NAME --await answer or --to all --await answer --from A,B");
        } else if (verb == .post and (self.respondents.len != 0 or self.timeout != null)) {
            return makeError(arena, argv, self.json, error.UnexpectedArgument, "--from and --timeout on post require --await", "use --to all --await answer --from A,B --timeout 5m");
        } else if (self.respondents.len > 1) {
            return makeError(arena, argv, self.json, error.UnexpectedArgument, "multiple peers require reply collection", "use board wait --reply-to SEQ --kind answer --from A,B");
        } else if (self.respondents.len == 1) self.filter.from = self.respondents[0];
        if ((verb == .prune or verb == .close or verb == .reopen) and self.board == null)
            return makeError(arena, argv, self.json, error.UnexpectedArgument, "name the board explicitly for lifecycle changes", "pass --board NAME (see board list --all)");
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
        if (verb == .wait and self.wake_for != null and self.filter.for_peer != null) {
            return makeError(
                arena,
                argv,
                self.json,
                error.UnexpectedArgument,
                "cannot combine --wake-for and --for on 'board wait'",
                "use --wake-for NAME to wake on mentions and return ALL messages since --after, or --for NAME to return only messages for NAME",
            );
        }
        return self;
    }

    fn isHelp(arg: []const u8) bool {
        return eql(u8, arg, "-h") or eql(u8, arg, "--help");
    }

    fn count(comptime T: type, arena: Allocator, name: []const u8, value: []const u8, diagnostic: *?[]const u8) !T {
        return std.fmt.parseInt(T, value, 10) catch |err|
            fail(arena, diagnostic, err, "Invalid {s} '{f}'. Use a whole number.", .{ name, escaped(value, .lower) });
    }
};

const SecretVerb = enum { help, set, list, delete };

const SecretCommand = struct {
    verb: SecretVerb = .help,
    name: ?[]const u8 = null,
    json: bool = false,

    fn parse(arena: Allocator, argv: []const [:0]const u8, diagnostic: *?[]const u8) !SecretCommand {
        if (argv.len == 0 or BoardCommand.isHelp(argv[0])) return .{};
        const verb = std.meta.stringToEnum(SecretVerb, argv[0]) orelse
            return fail(arena, diagnostic, error.UnexpectedArgument, "Unknown secret command '{f}'. Choose set, list or delete. To send a prompt, use agent -- PROMPT.", .{escaped(argv[0], .lower)});
        var self: SecretCommand = .{ .verb = verb };
        var i: usize = 1;
        while (i < argv.len) {
            const arg = argv[i];
            i += 1;
            if (BoardCommand.isHelp(arg)) return .{};
            if (Options.looksLikeFlag(arg)) {
                const name: []const u8, const attached: ?[]const u8 = if (std.mem.cutScalar(u8, arg, '=')) |pair| .{ pair[0], pair[1] } else .{ arg, null };
                if (eql(u8, name, "--json")) {
                    if (verb != .list) return fail(arena, diagnostic, error.UnexpectedArgument, "secret {t} does not take --json.", .{verb});
                    if (attached != null) return fail(arena, diagnostic, error.UnexpectedArgument, "--json does not take a value.", .{});
                    self.json = true;
                    continue;
                }
                return fail(arena, diagnostic, error.UnknownOption, "Unknown option '{f}'. See agent secret --help.", .{escaped(name, .lower)});
            }
            if (verb == .list) {
                return fail(arena, diagnostic, error.UnexpectedArgument, "Unexpected argument '{f}' after secret list.", .{escaped(arg, .lower)});
            }
            if (self.name != null) {
                if (verb == .set) {
                    return fail(arena, diagnostic, error.UnexpectedArgument, "Do not pass secret values as command-line arguments. Run 'agent secret set {s}' to enter it interactively or pipe it on stdin.", .{self.name.?});
                }
                return fail(arena, diagnostic, error.UnexpectedArgument, "Unexpected argument '{f}' after secret {t}.", .{ escaped(arg, .lower), verb });
            }
            agent.secret.validateName(arg) catch |err|
                return fail(arena, diagnostic, err, "Invalid secret name '{f}'. Use 1 to 64 ASCII letters, digits, ., _ or -.", .{escaped(arg, .lower)});
            self.name = arg;
        }
        if ((verb == .set or verb == .delete) and self.name == null) {
            return fail(arena, diagnostic, error.MissingSecretName, "secret {t} requires a secret NAME. Example: agent secret {t} diffusion", .{ verb, verb });
        }
        return self;
    }
};

const SkillVerb = enum { status, install, show, help };

/// A mistake is kept in `usage_error` and reported on stdout with exit status 2.
const SkillCommand = struct {
    verb: SkillVerb = .status,
    targets: []const skill.Target = std.enums.values(skill.Target),
    name: ?[]const u8 = null,
    json: bool = false,
    usage_error: ?BoardError = null,

    const names = "agent-boards-peer or agent-orchestrator";

    fn mistake(self: SkillCommand, arena: Allocator, help_text: []const u8, comptime fmt: []const u8, args: anytype) !SkillCommand {
        var result = self;
        result.usage_error = .{ .@"error" = try std.fmt.allocPrint(arena, fmt, args), .help = help_text };
        return result;
    }

    fn parse(arena: Allocator, argv: []const [:0]const u8) !SkillCommand {
        var self: SkillCommand = .{};
        for (argv) |arg| {
            if (eql(u8, arg, "--json")) self.json = true;
        }
        var i: usize = 0;
        if (argv.len > 0 and !Options.looksLikeFlag(argv[0])) {
            self.verb = std.meta.stringToEnum(SkillVerb, argv[0]) orelse
                return self.mistake(arena, "run `agent skill`, `agent skill install` or `agent skill show NAME`", "unknown skill command '{f}'", .{escaped(argv[0], .lower)});
            i = 1;
        }
        while (i < argv.len) {
            const arg = argv[i];
            i += 1;
            if (BoardCommand.isHelp(arg)) return .{ .verb = .help };
            if (!Options.looksLikeFlag(arg)) {
                if (self.verb != .show or self.name != null)
                    return self.mistake(arena, "see `agent skill --help`", "unexpected argument '{f}' after skill {t}", .{ escaped(arg, .lower), self.verb });
                self.name = arg;
                continue;
            }
            const name: []const u8, const attached: ?[]const u8 = if (std.mem.cutScalar(u8, arg, '=')) |pair| .{ pair[0], pair[1] } else .{ arg, null };
            if (eql(u8, name, "--json")) {
                if (attached != null) return self.mistake(arena, "write --json alone", "--json does not take a value", .{});
            } else if (eql(u8, name, "--target")) {
                if (self.verb == .show) return self.mistake(arena, "`agent skill show NAME` prints the skill; --target applies to install and status", "--target does not apply to skill show", .{});
                const value: []const u8 = attached orelse value: {
                    if (i == argv.len) return self.mistake(arena, "choose claude, codex, agy or all", "--target needs a value", .{});
                    i += 1;
                    break :value argv[i - 1];
                };
                if (eql(u8, value, "all")) continue;
                const target = std.meta.stringToEnum(skill.Target, value) orelse
                    return self.mistake(arena, "choose claude, codex, agy or all", "unknown target '{f}'", .{escaped(value, .lower)});
                self.targets = try arena.dupe(skill.Target, &.{target});
            } else return self.mistake(arena, "skill commands take --target APP and --json", "unknown option '{f}'", .{escaped(name, .lower)});
        }
        if (self.verb == .show) {
            const wanted = self.name orelse return self.mistake(arena, "name one: " ++ names, "skill show needs a skill name", .{});
            if (skill.find(wanted) == null) return self.mistake(arena, "choose " ++ names, "unknown skill '{f}'", .{escaped(wanted, .lower)});
        }
        return self;
    }
};

/// The parsed command line. Strings borrow from argv.
const Options = struct {
    request: selection_cli.Request = .{},
    events: EventMode = .none,
    info: ?enum { help, version } = null,
    verb: ?Verb = null,
    board_command: ?BoardCommand = null,
    secret_command: ?SecretCommand = null,
    skill_command: ?SkillCommand = null,
    status_id: ?[]const u8 = null,
    saved: ?struct { action: enum { @"resume", fork, close }, id: []const u8 } = null,
    prompt: ?union(enum) { text: []const u8, stdin, file: []const u8 } = null,
    idle_timeout: ?Io.Duration = null,
    schema: ?[]const u8 = null,
    result_file: ?[]const u8 = null,
    workdir: ?[]const u8 = null,
    state_dir: ?[]const u8 = null,
    board: ?[]const u8 = null,
    as: ?[]const u8 = null,
    to: ?[]const u8 = null,
    post_answer: ?agent.Board.PostAnswer = null,
    home_view: bool = false,
    full_status: bool = false,
    /// Start the board turn in the background and print its receipt.
    detach: bool = false,
    /// The board's runner started this turn. It skips mail that failed before.
    auto: bool = false,
    json: bool = false,
    explain: bool = false,
    create_config: bool = false,
    steer: bool = false,
    interrupt: bool = false,
    /// Seat the new peer in a Git worktree of its own.
    worktree: bool = false,
    /// Which sessions `agent sessions` lists.
    sessions_scope: ?enum { repo, all } = null,
    harness_args: ?[]const u8 = null,

    /// After a mistake, finds which session the command was for. The mistake can
    /// come before the options that say so.
    fn readSession(self: *Options, argv: []const [:0]const u8) void {
        for (argv, 1..) |arg, next| {
            if (eql(u8, arg, "--")) return;
            const name, const attached = std.mem.cutScalar(u8, arg, '=') orelse .{ arg, null };
            const value: []const u8 = attached orelse if (next < argv.len) argv[next] else return;
            const option = std.meta.stringToEnum(ValueOption, name) orelse continue;
            switch (option) {
                .@"--resume" => if (self.saved == null) {
                    self.saved = .{ .id = value, .action = .@"resume" };
                },
                .@"--state-dir" => self.state_dir = value,
                .@"--access" => self.request.access = std.meta.stringToEnum(agent.Access, value) orelse continue,
                else => {},
            }
        }
    }

    /// Leaves `events` set even on failure, so errors follow the requested format.
    fn parse(self: *Options, arena: Allocator, argv: []const [:0]const u8, diagnostic: *?[]const u8) !void {
        // The first option that a discovery command cannot take.
        var turn_flag: ?[]const u8 = null;
        var bare_post_answer_word: ?[]const u8 = null;
        var i: usize = 0;
        while (i < argv.len) {
            const arg = argv[i];
            i += 1;
            if (eql(u8, arg, "-h") or eql(u8, arg, "--help")) {
                self.info = .help;
                return;
            }
            if (eql(u8, arg, "-v") or eql(u8, arg, "--version")) {
                self.info = .version;
                return;
            }
            const separator = eql(u8, arg, "--");
            if (separator or !looksLikeFlag(arg)) {
                if (self.verb) |verb| {
                    if (verb != .status or self.status_id != null or separator)
                        return fail(arena, diagnostic, error.UnexpectedArgument, "Unexpected argument '{f}' after {t}. To send a prompt, use agent -- PROMPT.", .{ escaped(arg, .lower), verb });
                    self.status_id = arg;
                    continue;
                }
                if (eql(u8, arg, "board")) {
                    if (turn_flag) |flag| return fail(arena, diagnostic, error.UnexpectedArgument, "{s} cannot come before the board command. Put board options after it, as in agent board read --board NAME. To send board as a prompt, use -- board.", .{flag});
                    self.board_command = try .parseCaptured(arena, argv[i..]);
                    return;
                }
                if (eql(u8, arg, "secret")) {
                    if (turn_flag) |flag| return fail(arena, diagnostic, error.UnexpectedArgument, "{s} cannot come before the secret command. Put secret options after it, as in agent secret list --json. To send secret as a prompt, use -- secret.", .{flag});
                    if (self.state_dir != null) return fail(arena, diagnostic, error.UnexpectedArgument, "--state-dir does not apply to agent secret.", .{});
                    self.secret_command = .{}; // A mistake in it is still a secret command's.
                    self.secret_command = try .parse(arena, argv[i..], diagnostic);
                    return;
                }
                if (eql(u8, arg, "skill")) {
                    if (turn_flag) |flag| return fail(arena, diagnostic, error.UnexpectedArgument, "{s} cannot come before the skill command. To send skill as a prompt, use -- skill.", .{flag});
                    if (self.state_dir != null) return fail(arena, diagnostic, error.UnexpectedArgument, "--state-dir does not apply to agent skill.", .{});
                    self.skill_command = try .parse(arena, argv[i..]);
                    return;
                }
                if (!separator and self.prompt == null and eql(u8, arg, "inspect")) {
                    const id = if (i < argv.len and !looksLikeFlag(argv[i])) argv[i] else "ID";
                    return fail(arena, diagnostic, error.UnexpectedArgument, "agent inspect is now agent status. Run agent status {f}. To send inspect as a prompt, use agent -- inspect.", .{escaped(id, .lower)});
                }
                if (!separator) if (std.meta.stringToEnum(Verb, arg)) |verb| {
                    self.verb = verb;
                    continue;
                };
                if (self.prompt != null)
                    return fail(arena, diagnostic, error.UnexpectedArgument, "Pass either --prompt-file or a prompt argument.", .{});
                if (!separator and !self.steer and !self.interrupt) if (commandCorrection(arg)) |suggested|
                    return fail(arena, diagnostic, error.UnexpectedArgument, "Use 'agent {s}' for the command, or 'agent -- {s}' to send the word as a prompt.", .{ suggested, arg });
                if (separator) {
                    if (i == argv.len) return error.MissingPrompt;
                    self.prompt = .{ .text = argv[i] };
                    i += 1;
                } else self.prompt = if (eql(u8, arg, "-")) .stdin else .{ .text = arg };
                if (i < argv.len) return fail(arena, diagnostic, error.UnexpectedArgument, "Unexpected argument '{f}' after the prompt. Quote a multiword prompt and put options before it.", .{escaped(argv[i], .lower)});
                break;
            }

            const name: []const u8, const attached: ?[]const u8 = if (std.mem.cutScalar(u8, arg, '=')) |pair| .{ pair[0], pair[1] } else .{ arg, null };
            if (self.verb == .status and eql(u8, arg, "--full")) {
                self.full_status = true;
                continue;
            }
            const scope_flag = eql(u8, name, "--repo") or eql(u8, name, "--all");
            const global = eql(u8, name, "--state-dir") or eql(u8, name, "--json") or scope_flag;
            if (!global and turn_flag == null) turn_flag = name;
            if (eql(u8, name, "--events")) {
                if (attached == null and i < argv.len and (eql(u8, argv[i], "live") or eql(u8, argv[i], "action"))) {
                    const mode = argv[i];
                    return fail(arena, diagnostic, error.InvalidEventsMode, "Write --events={s}. To send {s} as the prompt, put -- before it.", .{ mode, mode });
                }
                self.events = parseEventsArg(arg) catch |err|
                    return fail(arena, diagnostic, err, "Invalid --events mode '{f}'. Choose --events, --events=action, or --events=live.", .{escaped(attached orelse "", .lower)});
                continue;
            }
            if (eql(u8, name, "--post-answer")) {
                const target = if (attached) |raw| try recipientName(arena, name, raw, diagnostic) else null;
                self.post_answer = if (target) |peer| .{ .peer = peer } else .broadcast;
                if (attached == null and i + 1 == argv.len and !looksLikeFlag(argv[i]) and !eql(u8, argv[i], "--") and !eql(u8, argv[i], "-")) {
                    if (agent.Board.normalizePeerName(argv[i])) |_| {
                        bare_post_answer_word = argv[i];
                    } else |_| {}
                }
                continue;
            }
            if (std.meta.stringToEnum(Switch, name)) |flag| {
                if (attached != null) return fail(arena, diagnostic, error.UnexpectedArgument, "{t} does not take a value.", .{flag});
                switch (flag) {
                    .@"--json" => self.json = true,
                    .@"--explain" => self.explain = true,
                    .@"--create-config" => self.create_config = true,
                    .@"--steer" => self.steer = true,
                    .@"--interrupt" => self.interrupt = true,
                    .@"--worktree" => self.worktree = true,
                    .@"--repo", .@"--all" => {
                        if (self.sessions_scope != null) return fail(arena, diagnostic, error.UnexpectedArgument, "Choose either --repo or --all, not both.", .{});
                        self.sessions_scope = if (flag == .@"--repo") .repo else .all;
                    },
                    .@"--detach" => self.detach = true,
                    .@"--auto" => self.auto = true,
                }
                continue;
            }
            const option = std.meta.stringToEnum(ValueOption, name) orelse {
                if (eql(u8, name, "--workspace"))
                    return fail(arena, diagnostic, error.UnknownOption, "Unknown option '--workspace'. Use --worktree with --as NAME to seat a peer in its own Git worktree. Without it the peer shares your directory.", .{});
                return fail(arena, diagnostic, error.UnknownOption, "Unknown option '{f}'. See --help, or put -- before a prompt that starts with a hyphen.", .{escaped(name, .lower)});
            };
            const value = try optionValue(arena, argv, &i, attached, name, diagnostic);
            switch (option) {
                .@"--provider" => self.request.provider = std.meta.stringToEnum(Catalog.Route, value) orelse
                    return fail(arena, diagnostic, error.UnknownProvider, "Unknown provider '{f}'. Choose codex, codex-app-server, claude, agy or pi.", .{escaped(value, .lower)}),
                .@"--resume", .@"--fork", .@"--close" => {
                    if (self.saved != null) return fail(arena, diagnostic, error.UnexpectedArgument, "Choose one of --resume, --fork or --close.", .{});
                    self.saved = .{ .id = value, .action = switch (option) {
                        .@"--resume" => .@"resume",
                        .@"--fork" => .fork,
                        else => .close,
                    } };
                },
                .@"--state-dir" => self.state_dir = value,
                .@"--model" => self.request.model = value,
                .@"--role" => self.request.role = value,
                .@"--effort" => self.request.effort = value,
                .@"--access" => self.request.access = std.meta.stringToEnum(agent.Access, value) orelse
                    return fail(arena, diagnostic, error.InvalidAccess, "Unknown access level '{f}'. Choose full, workspace (Codex and Pi only) or read-only.", .{escaped(value, .lower)}),
                .@"--idle-timeout" => self.idle_timeout = duration(value) catch |err|
                    return fail(arena, diagnostic, err, "Invalid --idle-timeout '{f}'. Use a positive whole number of seconds, minutes or hours, such as 10m.", .{escaped(value, .lower)}),
                .@"--output-schema" => self.schema = value,
                .@"--prompt-file" => self.prompt = .{ .file = value },
                .@"--result-file" => self.result_file = value,
                .@"--workdir", .@"-C" => self.workdir = value,
                .@"--board" => self.board = try boardName(arena, name, value, diagnostic),
                .@"--as" => self.as = try peerName(arena, name, value, diagnostic),
                .@"--to" => self.to = try peerName(arena, name, value, diagnostic),
                .@"--harness-args" => self.harness_args = value,
                .@"--router" => self.request.router = value,
                .@"--api-key-env" => self.request.api_key_env = value,
                .@"--secret" => self.request.secret = value,
            }
        }

        if (self.sessions_scope) |scope| if (self.verb != .sessions)
            return fail(arena, diagnostic, error.UnexpectedArgument, "--{t} applies only to agent sessions.", .{scope});
        if (self.verb) |verb| {
            const accepted: []const u8 = if (verb == .sessions) "--state-dir, --json, --repo and --all" else "--state-dir and --json";
            if (turn_flag) |flag| return fail(arena, diagnostic, error.UnexpectedArgument, "{t} accepts only {s}, not {s}. To send it as a prompt, use -- {t}.", .{ verb, accepted, flag, verb });
            if (verb == .status and self.status_id == null)
                return fail(arena, diagnostic, error.MissingSessionId, "status requires a session ID. Run agent sessions to list them.", .{});
            return;
        }
        if (self.steer or self.interrupt) return self.checkControl(arena, diagnostic);
        const turn_options = self.prompt != null or self.idle_timeout != null or self.schema != null or
            self.result_file != null or self.workdir != null or self.harness_args != null;
        const selection_options = self.request.model != null or self.request.role != null or
            self.request.effort != null or self.request.access != null or
            self.request.router != null or self.request.api_key_env != null or
            self.request.secret != null;
        const seated = self.as != null or self.to != null;
        const board_options = seated or self.board != null or self.post_answer != null or self.worktree;
        if (self.worktree and self.as == null)
            return fail(arena, diagnostic, error.UnexpectedArgument, "--worktree seats a new peer in its own Git worktree. Use it with --as NAME and --board.", .{});
        if (self.create_config) {
            if (self.explain or self.saved != null or board_options or turn_options or selection_options or self.request.provider != null or
                self.state_dir != null or self.json or self.events != .none)
                return fail(arena, diagnostic, error.UnexpectedArgument, "Run --create-config on its own.", .{});
        } else if (self.explain) {
            if (self.saved != null or board_options or turn_options or self.state_dir != null)
                return fail(arena, diagnostic, error.UnexpectedArgument, "--explain previews a fresh selection. Pass selection options only.", .{});
        } else if (self.as != null and self.to != null) {
            return fail(arena, diagnostic, error.UnexpectedArgument, "Choose either --as NAME or --to NAME, not both.", .{});
        } else if (seated and self.saved != null) {
            return fail(arena, diagnostic, error.UnexpectedArgument, "Use --board B --to NAME for named peers, or --resume ID directly — not both.", .{});
        } else if (self.board != null and !seated) {
            return fail(arena, diagnostic, error.UnexpectedArgument, "--board requires --as NAME or --to NAME on a turn.", .{});
        } else if (self.post_answer != null and !seated) {
            return fail(arena, diagnostic, error.UnexpectedArgument, "--post-answer requires a board turn (--as NAME or --to NAME).", .{});
        } else if (self.saved != null and self.saved.?.action == .close) {
            if (self.closeConflict()) |conflict|
                return fail(arena, diagnostic, error.UnexpectedArgument, "--close takes a session ID and does not take {s}.", .{conflict});
            if (self.prompt) |prompt| switch (prompt) {
                .file => return fail(arena, diagnostic, error.UnexpectedArgument, "--close takes a session ID and does not take --prompt-file.", .{}),
                .stdin => return fail(arena, diagnostic, error.UnexpectedArgument, "--close takes a session ID and does not take '-'.", .{}),
                .text => |text| return fail(arena, diagnostic, error.UnexpectedArgument, "--close takes a session ID and does not take '{f}'.", .{escaped(text, .lower)}),
            };
        } else if (bare_post_answer_word) |word| {
            return fail(arena, diagnostic, error.UnexpectedArgument, "Attach a recipient with --post-answer=PEER PROMPT, or write --post-answer -- PROMPT to send '{f}' as the prompt.", .{escaped(word, .lower)});
        } else if (self.prompt == null and !seated) {
            if (turn_flag != null) return error.MissingPrompt;
            self.home_view = true;
        }
        if (self.detach) {
            if (!seated) return fail(arena, diagnostic, error.UnexpectedArgument, "--detach starts a board turn in the background. Add --as NAME or --to NAME with --board.", .{});
            if (self.prompt != null and self.prompt.? == .stdin)
                return fail(arena, diagnostic, error.UnexpectedArgument, "--detach cannot read the prompt from stdin. Use --prompt-file PATH or pass the prompt as an argument.", .{});
        }
        if (self.auto and (self.to == null or self.prompt != null))
            return fail(arena, diagnostic, error.UnexpectedArgument, "--auto marks a wake by agent board run: --board B --to NAME with no prompt.", .{});
    }

    fn layout(self: Options) Layout {
        if (self.board_command != null or self.secret_command != null or self.skill_command != null or self.create_config) return .plain;
        if (self.json) return .json;
        return if (self.schema != null) .answer else .document;
    }

    fn closeConflict(self: Options) ?[]const u8 {
        for ([_]struct { bool, []const u8 }{
            .{ self.request.model != null, "--model" },
            .{ self.request.role != null, "--role" },
            .{ self.request.effort != null, "--effort" },
            .{ self.request.access != null, "--access" },
            .{ self.request.router != null, "--router" },
            .{ self.request.api_key_env != null, "--api-key-env" },
            .{ self.request.secret != null, "--secret" },
            .{ self.workdir != null, "--workdir" },
            .{ self.schema != null, "--output-schema" },
            .{ self.result_file != null, "--result-file" },
            .{ self.idle_timeout != null, "--idle-timeout" },
            .{ self.harness_args != null, "--harness-args" },
        }) |option| {
            if (option[0]) return option[1];
        }
        return null;
    }

    /// `--steer` and `--interrupt` act on a running turn, so they take a
    /// target and nothing that would configure a turn.
    fn checkControl(self: Options, arena: Allocator, diagnostic: *?[]const u8) !void {
        if (self.steer and self.interrupt)
            return fail(arena, diagnostic, error.UnexpectedArgument, "Choose either --steer or --interrupt, not both.", .{});
        const flag: []const u8 = if (self.steer) "--steer" else "--interrupt";
        const action = if (self.saved) |saved| saved.action else null;
        const conflict: ?[]const u8 = if (action == .fork) "--fork" else if (action == .close) "--close" else for ([_]struct { bool, []const u8 }{
            .{ self.explain, "--explain" },
            .{ self.create_config, "--create-config" },
            .{ self.as != null, "--as" },
            .{ self.post_answer != null, "--post-answer" },
            .{ self.request.model != null, "--model" },
            .{ self.request.role != null, "--role" },
            .{ self.request.effort != null, "--effort" },
            .{ self.request.access != null, "--access" },
            .{ self.request.provider != null, "--provider" },
            .{ self.request.router != null, "--router" },
            .{ self.request.api_key_env != null, "--api-key-env" },
            .{ self.request.secret != null, "--secret" },
            .{ self.workdir != null, "--workdir" },
            .{ self.schema != null, "--output-schema" },
            .{ self.result_file != null, "--result-file" },
            .{ self.idle_timeout != null, "--idle-timeout" },
            .{ self.harness_args != null, "--harness-args" },
        }) |option| {
            if (option[0]) break option[1];
        } else null;
        if (conflict) |other|
            return fail(arena, diagnostic, error.UnexpectedArgument, "{s} acts on a running turn and does not take {s}.", .{ flag, other });
        if ((self.saved != null) == (self.to != null))
            return fail(arena, diagnostic, error.UnexpectedArgument, "{s} needs one target: --resume ID, or --to NAME with --board.", .{flag});
        if (self.board != null and self.to == null)
            return fail(arena, diagnostic, error.UnexpectedArgument, "--board requires --to NAME with {s}.", .{flag});
        if (self.steer and self.prompt == null) return error.MissingPrompt;
        if (self.interrupt and self.prompt != null)
            return fail(arena, diagnostic, error.UnexpectedArgument, "--interrupt takes no prompt. Use --steer to send text.", .{});
    }

    /// A lone `-` means stdin.
    fn looksLikeFlag(arg: []const u8) bool {
        return arg.len >= 2 and arg[0] == '-';
    }
};

test "commands, prompts and option values are told apart" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const Case = struct {
        fn parse(arena: Allocator, argv: []const [:0]const u8) !Options {
            var diagnostic: ?[]const u8 = null;
            var opts: Options = .{};
            try opts.parse(arena, argv, &diagnostic);
            return opts;
        }
    };
    const arena = scratch.allocator();

    const listing = try Case.parse(arena, &.{ "--state-dir", "/tmp/s", "sessions", "--json" });
    try testing.expectEqual(Verb.sessions, listing.verb.?);
    try testing.expect(listing.json and listing.prompt == null);
    try testing.expect(listing.sessions_scope == null);
    try testing.expect((try Case.parse(arena, &.{ "sessions", "--repo" })).sessions_scope.? == .repo);
    try testing.expect((try Case.parse(arena, &.{ "--all", "sessions" })).sessions_scope.? == .all);
    try testing.expectError(error.UnexpectedArgument, Case.parse(arena, &.{ "sessions", "--repo", "--all" }));
    try testing.expectError(error.UnexpectedArgument, Case.parse(arena, &.{ "status", "session_1", "--all" }));
    try testing.expectError(error.UnexpectedArgument, Case.parse(arena, &.{ "--all", "hello" }));
    const inspection = try Case.parse(arena, &.{ "status", "--json", "session_1", "--state-dir=/tmp/s" });
    try testing.expectEqualStrings("session_1", inspection.status_id.?);
    try testing.expectEqualStrings("/tmp/s", inspection.state_dir.?);
    const forced = try Case.parse(arena, &.{ "--json", "--", "sessions" });
    try testing.expect(forced.verb == null);
    try testing.expectEqualStrings("sessions", forced.prompt.?.text);

    const attached = try Case.parse(arena, &.{ "--model=-foo", "--effort", "", "-C=/w", "--events", "--", "live" });
    try testing.expectEqualStrings("-foo", attached.request.model.?);
    try testing.expectEqualStrings("", attached.request.effort.?);
    try testing.expectEqualStrings("/w", attached.workdir.?);
    try testing.expectEqual(EventMode.action, attached.events);
    try testing.expectEqualStrings("live", attached.prompt.?.text);

    const close_json = try Case.parse(arena, &.{ "--close", "session_1", "--json" });
    try testing.expect(close_json.json and close_json.saved.?.action == .close);
    {
        var diag: ?[]const u8 = null;
        try testing.expectError(error.UnexpectedArgument, parseForTest(arena, &.{ "--close", "session_1", "--model", "sol" }, &diag));
        try testing.expect(std.mem.find(u8, diag.?, "--model") != null);
        try testing.expectError(error.UnexpectedArgument, parseForTest(arena, &.{ "--close", "session_1", "extra" }, &diag));
        try testing.expect(std.mem.find(u8, diag.?, "extra") != null);
        try testing.expectError(error.InvalidEventsMode, parseForTest(arena, &.{ "--events", "live" }, &diag));
        try testing.expect(std.mem.find(u8, diag.?, "--events=live") != null);
        try testing.expectError(error.InvalidEventsMode, parseForTest(arena, &.{ "--events", "action" }, &diag));
        try testing.expect(std.mem.find(u8, diag.?, "--events=action") != null);
    }
    try testing.expectError(error.MissingOptionValue, Case.parse(arena, &.{ "--model", "--events", "hi" }));
    for ([_][]const [:0]const u8{
        &.{ "--model", "fable", "sessions" },
        &.{ "roles", "--events" },
        &.{ "models", "extra" },
        &.{ "--prompt-file", "p", "hi" },
        &.{ "--prompt-file", "p", "-" },
        &.{ "--explain", "--state-dir", "/tmp/s" },
        &.{ "--json=true", "hi" },
    }) |argv| try testing.expectError(error.UnexpectedArgument, Case.parse(arena, argv));
}

fn fail(arena: Allocator, diagnostic: *?[]const u8, err: anytype, comptime fmt: []const u8, args: anytype) (@TypeOf(err) || Allocator.Error) {
    diagnostic.* = try std.fmt.allocPrint(arena, fmt, args);
    return err;
}

/// What went wrong and what to do about it. A specific `diagnostic` wins, with
/// the available choices added where it lacks them.
fn explainError(arena: Allocator, diagnostic: ?[]const u8, err: anyerror) []const u8 {
    const hint: ?[]const u8 = switch (err) {
        error.InvalidEffort => "Codex accepts none, minimal, low, medium, high, xhigh or max. Claude accepts low, medium, high, xhigh or max. agy: low, medium, high or xhigh; a model with an effort suffix fixes the effort. Pi accepts none of them.",
        error.MissingRole => "Run agent roles to list configured roles.",
        else => null,
    };
    if (diagnostic) |message| {
        const advice = hint orelse return message;
        return std.fmt.allocPrint(arena, "{s}. {s}", .{ std.mem.trimEnd(u8, message, "."), advice }) catch message;
    }
    return hint orelse switch (err) {
        error.MissingPrompt => "Supply a quoted prompt, --prompt-file PATH, or - to read it from stdin.",
        error.MissingHome => "Set HOME to locate ~/.agent/config.json and the default state directory.",
        error.InvalidStateDir => "Supply a nonempty --state-dir or AGENT_STATE_DIR.",
        error.InvalidDuration => "Use a positive whole number of seconds, minutes or hours, such as 10m.",
        error.InvalidAccess => "Choose --access full, workspace (Codex and Pi only) or read-only.",
        error.UnknownProvider => "Choose --provider codex, codex-app-server, claude, agy or pi.",
        error.CodexForkUnsupported => "--fork is available for Claude, codex-app-server and pi sessions (not direct codex exec). Start with --provider codex-app-server to fork a Codex thread.",
        error.AgyForkUnsupported => "--fork is available for Claude, codex-app-server and pi sessions (not Antigravity/agy).",
        error.AgyWorkspaceUnsupported => "agy supports --access full and read-only. workspace is available on Codex and Pi only.",
        error.EffortConflict => "The model already includes a conflicting effort suffix (e.g. gemini-helium-low). Use the matching native ID (e.g. gemini-helium-high) or omit --effort.",
        error.PromptTooLarge => "agy takes the prompt as a command argument, limited to 120 KiB. Save long content to a file and name its path in the prompt.",
        error.SessionClosed => "This session is closed. Start a new one.",
        error.SessionClosing => "This session is being closed. Run --close again to finish retiring it.",
        error.SessionBusy => "Another process is using this session. Wait for its turn to finish, then retry.",
        error.SessionPending => "An earlier run in this session is unresolved. Read it with agent status ID, then retire the session with --close ID.",
        error.SessionNotFound, error.FileNotFound => "No such session or file. Run agent sessions to list sessions, and check --state-dir.",
        error.InvalidSessionId => "Use the session_... ID printed by agent. Run agent sessions to list them.",
        error.InvalidSession, error.InvalidRunId, error.InvalidThreadId => "The saved session record is damaged or from another version. Start a new session.",
        error.MissingBinding => "The provider never confirmed this session, so there is nothing to continue. Start a new one.",
        error.ProviderConflict => "--provider differs from the session's provider. Omit it to use the saved one.",
        error.ProviderHomeConflict => "The provider home differs from the one that created this session. Restore CODEX_HOME, CLAUDE_CONFIG_DIR or ANTIGRAVITY_HOME.",
        error.ProviderLaunchFailed => "The provider did not start. Install codex, claude or agy, sign in and check PATH.",
        error.ThreadArchived => "This Codex thread is archived and cannot be resumed or forked. Start a new session.",
        error.ThreadBusy => "This Codex thread already has an active turn running in another client. Wait for it to finish and retry; no work was interrupted.",
        error.DaemonNotRunning => "The Codex app-server daemon is not running. Start it with 'codex app-server daemon start' and retry.",
        error.AppServerFailed => "The Codex app-server daemon ended the turn with an error.",
        error.ArchiveFailed => "The provider refused to archive this thread.",
        error.CodexFailed => "Codex ended the turn with an error.",
        error.ClaudeFailed => "Claude ended the turn with an error.",
        error.AgyFailed => "Antigravity (agy) ended the turn with an error.",
        error.PiFailed => "Pi ended the turn with an error.",
        error.MissingApiKey, error.InvalidApiKey => "The Pi router's API key is missing or malformed. Set its environment variable, store it with 'agent secret set NAME', or pass --router URL --api-key-env VAR / --secret NAME.",
        error.InvalidBaseUrl => "The Pi router needs an https URL, or http on localhost, without credentials, query or fragment.",
        error.InvalidApiKeyEnv => "--api-key-env takes the name of an environment variable, and never the key itself.",
        error.MissingApiKeyEnv, error.MissingAuthSource => "--router: a custom router URL requires --api-key-env VAR or --secret NAME.",
        error.InvalidSecretName => "Secret names must be 1 to 64 ASCII characters using letters, digits, ., _ or -.",
        error.MissingSecretName => "Supply a secret NAME. Example: agent secret set diffusion",
        error.EmptySecretValue => "Secret value must not be empty or whitespace only.",
        error.InvalidSecretValue => "Secret value contains invalid control characters.",
        error.SecretNotFound => "No such secret in the OS keyring. Run agent secret list to see stored secrets.",
        error.KeyringUnavailable => "The native OS keyring is unavailable in this environment. Set the router's environment variable (for example DIFFUSION_API_KEY) instead, or unlock/enable your OS keyring.",
        error.KeyringFailed => "The native OS keyring command failed. Check keyring permissions or set the router's environment variable instead.",
        error.InvalidVault => "The OS keyring vault data is corrupted and could not be decoded.",
        error.UnsupportedVaultVersion => "The OS keyring vault uses an unsupported version. Upgrade agent to read it.",
        error.VaultFull => "The OS keyring vault has reached its maximum of 256 secrets. Delete unused secrets first.",
        error.MissingHistory => "This Pi session's history.jsonl is missing, so its conversation cannot be continued. Restore the file in the session directory, or start a new session.",
        error.InvalidTokenLimits => "The Pi router's maxTokens and contextWindow must be positive, with maxTokens no larger than contextWindow.",
        error.MissingStructuredOutput => "The provider finished without the structured output that --output-schema requires. Simplify the schema or restate the request, then retry.",
        error.ProviderTerminated => "The provider stopped before finishing the turn. Its outcome is unknown, so retire this session with --close and start another.",
        error.MissingAnswer => "The provider finished without an answer. If agent status shows no resume line, retire this session with --close and start another.",
        error.IncompleteTurn => "The provider exited without a complete answer. Retire this session with --close and start another.",
        error.MissingThread, error.UnexpectedThread, error.UnexpectedTurn => "The provider sent an unexpected event sequence. Check that its CLI version is supported; the provider's own transcript has the events.",
        error.IdleTimeout => "The provider was silent for the whole --idle-timeout and did not confirm stopping. Its outcome is unknown; retire this session with --close, and allow more time on the next one.",
        error.Canceled, error.Cancelled => "The turn was stopped, and this session cannot be continued. Start a new one.",
        error.TurnInterrupted => "The turn was interrupted.",
        error.TurnTimedOut => "The provider was silent for the whole --idle-timeout, so its turn was stopped. Allow more time with --idle-timeout, or resume with a smaller step.",
        error.UnsupportedToolFilter => "The role's tool filter cannot be applied. Check the tool names in tools.allow or tools.deny; filters work on Claude and Pi only.",
        error.InvalidHarnessArgs => "--harness-args needs shell-quoted provider flags. It cannot contain --, or set what the harness controls, such as the model, access, output or session.",
        error.UnsupportedHarnessArgs => "--harness-args needs a codex exec or agy session with --access full.",
        error.HarnessArgsConflict => "--harness-args can only be set when starting a new session. Omit it to reuse the session's saved arguments.",
        error.HarnessArgsAccessConflict => "This session has saved harness arguments, which require --access full.",
        error.SessionIdle => "The session is idle. Use --resume ID or --board B --to NAME to start a turn.",
        error.ControlFailed => "The running turn did not confirm the command.",
        error.WriteFailed, error.BrokenPipe => "Could not write output. The reader may have closed the pipe, or the disk may be full.",
        error.ReadFailed => "Could not read the input stream.",
        error.AccessDenied, error.PermissionDenied => "Permission denied. Check access to the state directory and provider home.",
        error.NoSpaceLeft => "The disk is full. Free some space and retry.",
        error.OutOfMemory => "Out of memory.",
        else => std.fmt.allocPrint(arena, "Unexpected failure ({s}). If a turn started, agent status ID shows how it ended.", .{@errorName(err)}) catch "Out of memory.",
    };
}

test "errors keep their specific message and gain the available choices" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try std.testing.expectEqualStrings("specific", explainError(arena, "specific", error.SessionBusy));
    try std.testing.expectEqualStrings(
        "--role: no such role. Run agent roles to list configured roles.",
        explainError(arena, "--role: no such role", error.MissingRole),
    );
}

/// The message for a turn that failed: what the provider said, and then what to
/// do about it where that is not plain.
fn explainTurn(arena: Allocator, diagnostic: ?[]const u8, said: ?[]const u8, err: anyerror) []const u8 {
    const advice = explainError(arena, diagnostic, err);
    const message = std.mem.trim(u8, said orelse return advice, &std.ascii.whitespace);
    return switch (err) {
        error.CodexFailed,
        error.AppServerFailed,
        error.ClaudeFailed,
        error.AgyFailed,
        error.PiFailed,
        error.ProviderLaunchFailed,
        error.MissingApiKey,
        error.InvalidApiKey,
        => message,
        error.ProviderTerminated,
        error.IncompleteTurn,
        error.MissingAnswer,
        error.MissingStructuredOutput,
        error.MissingThread,
        error.UnexpectedThread,
        error.UnexpectedTurn,
        => std.fmt.allocPrint(arena, "{s} The provider's last message: {s}", .{ advice, message }) catch advice,
        else => advice,
    };
}

pub fn main(init: std.process.Init) u8 {
    var buffer: [4096]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(init.io, &buffer);
    var stdout_buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(init.io, &stdout_buffer);
    var output: Output = .{ .io = init.io, .writer = &stderr.interface, .stdout = &stdout.interface };
    var diagnostic: ?[]const u8 = null;
    output.admission = Config.nonempty(init.environ_map.get(dispatch.admission_variable));
    run(init, &output, &diagnostic) catch |err| {
        const message = explainError(init.arena.allocator(), diagnostic, err);
        output.admit(.{ .peer = output.peer, .state = if (err == error.SessionBusy) .busy else .failed, .detail = message });
        output.fail(err, message) catch {
            // Stdout cannot take the message, so stderr is all that is left.
            stderr.interface.print("{s}\n", .{message}) catch {};
            stderr.interface.flush() catch {};
        };
        if (output.layout == .plain) return switch (err) {
            error.BoardUsage => 2,
            error.WaitTimeout => 3,
            else => 1,
        };
        return if (statusOf(err) == .usage) 2 else 1;
    };
    output.admit(.{ .peer = output.peer, .state = .idle });
    return 0;
}

fn canonicalDir(io: Io, arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    const dir = try Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    return dir.realPathFileAlloc(io, ".", arena);
}

/// Resolve a directory that may not exist yet. The filesystem resolves the
/// deepest existing ancestor, including any `..` that follows a symlink. Only
/// the missing remainder is resolved lexically.
fn resolvePath(io: Io, arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    var ancestor: ?[]const u8 = path;
    while (ancestor) |prefix| : (ancestor = std.fs.path.dirname(prefix)) {
        const real = canonicalDir(io, arena, prefix) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => return err,
        };
        const missing = std.mem.trimStart(u8, path[prefix.len..], std.fs.path.sep_str);
        return std.fs.path.resolveAlloc(arena, &.{ real, missing });
    }
    return std.fs.path.resolveAlloc(arena, &.{ try canonicalDir(io, arena, "."), path });
}

test "state paths follow symlinks before resolving missing components" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    (try tmp.dir.createDirPathOpen(io, "real/child", .{})).close(io);
    try tmp.dir.symLink(io, "real/child", "link", .{ .is_directory = true });
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);

    for ([_][2][]const u8{
        .{ "link", "real/child" },
        .{ "link/..", "real" },
        .{ "link/new/leaf", "real/child/new/leaf" },
        .{ "link/../new/", "real/new" },
        .{ "link/new/../other", "real/child/other" },
    }) |case| {
        const expected = try std.fs.path.join(arena, &.{ base, case[1] });
        const absolute = try std.fs.path.join(arena, &.{ base, case[0] });
        try testing.expectEqualStrings(expected, try resolvePath(io, arena, absolute));
        const relative = try std.fs.path.join(arena, &.{ ".zig-cache/tmp", &tmp.sub_path, case[0] });
        try testing.expectEqualStrings(expected, try resolvePath(io, arena, relative));
    }
    const missing = "missing-" ++ tmp.sub_path;
    const expected = try std.fs.path.join(arena, &.{ try canonicalDir(io, arena, "."), missing });
    try testing.expectEqualStrings(expected, try resolvePath(io, arena, missing));
}

/// Null for Pi, which runs inside this process and has no home of its own.
fn providerHomeVariable(provider: Provider) ?[]const u8 {
    return switch (provider) {
        .codex => "CODEX_HOME",
        .claude => "CLAUDE_CONFIG_DIR",
        .agy => "ANTIGRAVITY_HOME",
        .pi => null,
    };
}

/// `state` stands in as Pi's home, because its transcripts are kept there.
fn providerHome(init: std.process.Init, provider: Provider, state: []const u8) ![]const u8 {
    const arena = init.arena.allocator();
    const variable = providerHomeVariable(provider) orelse return state;
    const path = Config.nonempty(init.environ_map.get(variable)) orelse blk: {
        const home = Config.nonempty(init.environ_map.get("HOME")) orelse return error.MissingHome;
        const default_dir = switch (provider) {
            .codex => ".codex",
            .claude => ".claude",
            .agy => ".gemini/antigravity",
            .pi => unreachable,
        };
        break :blk try std.fs.path.join(arena, &.{ home, default_dir });
    };
    return canonicalDir(init.io, arena, path) catch |err| switch (err) {
        error.FileNotFound => resolvePath(init.io, arena, path),
        else => err,
    };
}

fn checkProviderHome(init: std.process.Init, saved: store.Selection, diagnostic: *?[]const u8) !void {
    // A Pi session carries its transcript's path, so any home will do.
    const variable = providerHomeVariable(saved.provider) orelse return;
    if (eql(u8, try providerHome(init, saved.provider, saved.provider_home), saved.provider_home)) return;
    diagnostic.* = try std.fmt.allocPrint(init.arena.allocator(), "This session belongs to provider home {s}. Set {s} to that directory and retry.", .{ saved.provider_home, variable });
    return error.ProviderHomeConflict;
}

/// Retires a session on request, archiving its Codex thread if it has one.
fn closeSession(init: std.process.Init, owner: *store.Owner, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    const s = &owner.session;
    if (s.state != .closed and s.selection.provider == .codex and s.nativeId() != null) {
        try checkProviderHome(init, s.selection, diagnostic);
    }
    var env = try childEnv(init.gpa, init.environ_map, null);
    defer env.deinit();
    owner.retire(init.gpa, &env) catch |err| {
        if (err == error.DaemonNotRunning)
            return fail(arena, diagnostic, err, "The Codex app-server daemon is not running. Start it with 'codex app-server daemon start' and retry --close.", .{});
        return fail(arena, diagnostic, err, "Native release unconfirmed ({s}). Run --close again to retry.", .{@errorName(err)});
    };
}

/// The variables that tell a provider's shell which seat it holds. The fields
/// are the variable names.
const SeatEnv = struct {
    AGENT_BOARD: []const u8,
    AGENT_BOARD_DIR: []const u8,
    AGENT_PEER: []const u8,
    AGENT_SESSION_ID: []const u8,
    AGENT_STATE_DIR: []const u8,
    AGENT_BIN: []const u8,
};

/// The process environment as providers should see it: an empty home override
/// counts as unset, and an inherited board seat belongs to the parent alone.
/// The caller owns the returned map.
fn childEnv(gpa: Allocator, source: *const std.process.Environ.Map, seat: ?SeatEnv) !std.process.Environ.Map {
    var env = try source.clone(gpa);
    errdefer env.deinit();
    for (std.enums.values(Provider)) |provider| {
        const name = providerHomeVariable(provider) orelse continue;
        const value = env.get(name) orelse continue;
        if (value.len == 0) _ = env.swapRemove(name);
    }
    for ([_][]const u8{ "AGENT_BOARD", "AGENT_BOARD_DIR", "AGENT_PEER", "AGENT_SESSION_ID", dispatch.admission_variable }) |name| _ = env.swapRemove(name);
    if (seat) |values| {
        inline for (comptime std.meta.fieldNames(SeatEnv)) |name| try env.put(name, @field(values, name));
    }
    return env;
}

/// Published for `handleSignal` while `Signals` is installed.
var active_cancel: std.atomic.Value(?*const agent.Cancel) = .init(null);

/// Async-signal-safe: only an atomic load and `Cancel.trigger`.
fn handleSignal(_: std.posix.SIG) callconv(.c) void {
    if (active_cancel.load(.acquire)) |cancel| cancel.trigger();
}

/// Wires SIGINT, SIGTERM and non-ignored SIGHUP to a `Cancel`. Keep it in place while installed.
const Signals = struct {
    cancel: agent.Cancel = undefined,
    old_int: std.posix.Sigaction = undefined,
    old_term: std.posix.Sigaction = undefined,
    old_hup: std.posix.Sigaction = undefined,
    hup_installed: bool = false,

    fn install(self: *Signals) !void {
        self.cancel = try .init();
        active_cancel.store(&self.cancel, .release);
        const action: std.posix.Sigaction = .{
            .handler = .{ .handler = handleSignal },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(.INT, &action, &self.old_int);
        std.posix.sigaction(.TERM, &action, &self.old_term);
        std.posix.sigaction(.HUP, null, &self.old_hup);
        if ((self.old_hup.flags & std.posix.SA.SIGINFO) != 0 or self.old_hup.handler.handler != std.posix.SIG.IGN) {
            std.posix.sigaction(.HUP, &action, &self.old_hup);
            self.hup_installed = true;
        }
    }

    /// Restores the handlers before closing what they signal.
    fn restore(self: *Signals) void {
        if (self.hup_installed) {
            std.posix.sigaction(.HUP, &self.old_hup, null);
            self.hup_installed = false;
        }
        std.posix.sigaction(.TERM, &self.old_term, null);
        std.posix.sigaction(.INT, &self.old_int, null);
        active_cancel.store(null, .release);
        self.cancel.deinit();
    }
};

fn stateRoot(init: std.process.Init, state_dir: ?[]const u8) ![]const u8 {
    const arena = init.arena.allocator();
    const requested = state_dir orelse Config.nonempty(init.environ_map.get("AGENT_STATE_DIR")) orelse
        try std.fs.path.join(arena, &.{ Config.nonempty(init.environ_map.get("HOME")) orelse return error.MissingHome, ".agent" });
    if (requested.len == 0) return error.InvalidStateDir;
    return resolvePath(init.io, arena, requested);
}

fn ignoreBrokenPipe(stdout: *const Io.File.Writer, err: anyerror) !void {
    if (err == error.WriteFailed) {
        if (stdout.err) |write_err| if (write_err == error.BrokenPipe) return;
    }
    return err;
}

fn configFile(init: std.process.Init, diagnostic: *?[]const u8) !Config.File {
    const home = Config.nonempty(init.environ_map.get("HOME")) orelse return error.MissingHome;
    return .init(home, init.arena.allocator(), diagnostic);
}

fn writeHome(init: std.process.Init, opts: Options, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    const state = try stateRoot(init, opts.state_dir);
    const resolver = try selection_cli.Resolver.load(try configFile(init, diagnostic), init.io, init.gpa);
    const executable = try invokedPath(init);
    const custom_state = opts.state_dir != null or Config.nonempty(init.environ_map.get("AGENT_STATE_DIR")) != null;
    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(init.io, &buffer);
    const view = try dashboard.collect(init, state, resolver, .{
        .exe = try formatShellArg(arena, executable),
        .state_flag = try formatStateDirFlag(arena, if (custom_state) state else null),
    });
    view.write(&stdout.interface, opts.json) catch |err| return ignoreBrokenPipe(&stdout, err);
}

fn discover(init: std.process.Init, opts: Options, verb: Verb, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    var buf: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buf);
    const writer = &stdout.interface;
    const outcome: anyerror!void = switch (verb) {
        .sessions => blk: {
            const here = try agent.worktree.resolve(io, arena, ".");
            const filter: agent.worktree.Filter = if (opts.sessions_scope) |scope| switch (scope) {
                .repo => if (here.repo != null) .{ .repo = here } else return fail(arena, diagnostic, error.UnexpectedArgument, "'{f}' is not in a Git repository, so --repo has nothing to list. Run agent sessions for this directory, or agent sessions --all.", .{escaped(here.root, .lower)}),
                .all => .all,
            } else .{ .worktree = here };
            const sessions = try inspect.listSessions(io, init.gpa, arena, try stateRoot(init, opts.state_dir), filter);
            break :blk if (opts.json) store.line(writer, sessions.list) else writeSessions(arena, writer, try formatStateDirFlag(arena, opts.state_dir), filter, sessions.table);
        },
        .status => blk: {
            const id = opts.status_id.?;
            const state = try stateRoot(init, opts.state_dir);
            const info = inspect.inspectSession(io, init.gpa, arena, state, id) catch |err| switch (err) {
                error.InvalidSessionId => return fail(arena, diagnostic, err, "Invalid session ID '{f}'. Use the session_... ID printed by agent sessions.", .{escaped(id, .lower)}),
                error.SessionNotFound => return fail(arena, diagnostic, err, "Cannot find session {s} under '{f}'. Run agent sessions, or pass the session's original --state-dir.", .{ id, escaped(state, .lower) }),
                else => return err,
            };
            break :blk if (opts.json) store.line(writer, info) else writeStatus(init, writer, state, opts.state_dir, info, opts.full_status);
        },
        // A missing config file loads as an empty one.
        .models => blk: {
            const resolver = try selection_cli.Resolver.load(try configFile(init, diagnostic), io, init.gpa);
            const list = try inspect.listModels(init.gpa, arena, &resolver.config);
            break :blk if (opts.json) store.line(writer, list) else inspect.writeTable(writer, try inspect.modelTable(arena, list));
        },
        .roles => blk: {
            const resolver = try selection_cli.Resolver.load(try configFile(init, diagnostic), io, init.gpa);
            const list = try inspect.listRoles(arena, &resolver.config);
            break :blk if (opts.json) store.line(writer, list) else inspect.writeTable(writer, try inspect.roleTable(arena, list));
        },
    };
    outcome catch |err| return ignoreBrokenPipe(&stdout, err);
}

/// The scope comes first, so a short or empty list is never mistaken for
/// every session on the machine.
fn writeSessions(arena: Allocator, writer: *Io.Writer, state_flag: []const u8, filter: agent.worktree.Filter, table: inspect.SessionTable) !void {
    const scope, const where: []const u8 = switch (filter) {
        .worktree => |here| if (here.repo != null)
            .{ try std.fmt.allocPrint(arena, "worktree {s}", .{here.root}), "in this worktree" }
        else
            .{ try std.fmt.allocPrint(arena, "directory {s} (not in Git)", .{here.root}), "started in this directory" },
        .repo => |here| .{ try std.fmt.allocPrint(arena, "repository {s}", .{here.repo.?}), "in any worktree of this repository" },
        .all => .{ "all", "saved" },
    };
    // One command per row, so that each can be copied whole.
    const Hint = struct { run: []const u8, shows: []const u8 };
    var hint_list: std.ArrayList(Hint) = .empty;
    if (filter == .worktree and filter.worktree.repo != null)
        try hint_list.append(arena, .{ .run = try std.fmt.allocPrint(arena, "agent sessions{s} --repo", .{state_flag}), .shows = "every worktree of this repository" });
    if (filter != .all)
        try hint_list.append(arena, .{ .run = try std.fmt.allocPrint(arena, "agent sessions{s} --all", .{state_flag}), .shows = "every saved session" });
    if (table.sessions.len != 0)
        try hint_list.append(arena, .{ .run = try std.fmt.allocPrint(arena, "agent status{s} <id>", .{state_flag}), .shows = "a session's latest answer" });
    const hints: ?[]const Hint = if (hint_list.items.len != 0) hint_list.items else null;
    if (table.sessions.len == 0) return toonLine(writer, struct {
        pub const json_schema = .{ .require_nullable_fields = false };

        scope: []const u8,
        sessions: []const u8,
        help: ?[]const Hint,
    }{ .scope = scope, .sessions = try std.fmt.allocPrint(arena, "0 sessions {s}", .{where}), .help = hints });
    return toonLine(writer, struct {
        pub const json_schema = .{ .require_nullable_fields = false };

        scope: []const u8,
        sessions: []const inspect.SessionRow,
        help: ?[]const Hint,
    }{ .scope = scope, .sessions = table.sessions, .help = hints });
}

/// A session in the shape of a turn's document, with the whole answer last.
fn writeStatus(init: std.process.Init, writer: *Io.Writer, state: []const u8, explicit_state: ?[]const u8, info: inspect.SessionInspection, full: bool) !void {
    const arena = init.arena.allocator();
    const session = info.session;
    const Opening = struct {
        pub const json_schema = .{ .require_nullable_fields = false };

        session: []const u8,
        status: inspect.Status,
        asked: ?[]const u8,
        started: ?[]const u8 = null,
        last_activity: ?[]const u8 = null,
        doing: ?[]const u8 = null,
    };
    // Whoever checks on a running turn is the one who asked.
    var opening: Opening = .{
        .session = session.id,
        .status = info.status,
        .asked = if (full) info.asked else if (info.status == .running) null else if (info.asked) |asked| try formatInlinePreview(arena, asked, 200) else null,
    };
    if (info.status == .running) {
        const now_ms = store.now(init.io);
        if (info.latest_turn) |latest| opening.started = try ago(arena, now_ms - latest.started_ms);
        if (info.progress) |progress| {
            opening.last_activity = try ago(arena, now_ms - progress.last_event_ms);
            if (progress.doing) |doing| opening.doing = try formatInlinePreview(arena, doing, 160);
        }
    }
    try toonLine(writer, opening);
    if (!full and info.asked != null and info.asked.?.len > 200) {
        try writer.print("help: {s} status {s} --full\n", .{ try stateCommand(init, state, try invokedCommand(init)), session.id });
    }
    if (info.status == .running) {
        const program = try programName(init, (try init.minimal.args.toSlice(arena))[0]);
        const target = try std.fmt.allocPrint(arena, "{s}{s} --resume {s}", .{ program, try formatStateDirFlag(arena, explicit_state), session.id });
        switch (session.transport) {
            .claude, .codex_app_server, .pi => try writer.print("steer: {s} --steer 'TEXT'\n", .{target}),
            .codex_exec, .agy => {},
        }
        try writer.print("interrupt: {s} --interrupt\n", .{target});
    }
    const latest = info.latest_turn orelse return;
    // Whether a running turn leaves its session resumable is not known yet.
    const continues = session.state == .open and session.native_bound and session.pending == null and info.status != .running;
    if (continues) {
        const target = try std.fmt.allocPrint(arena, "--resume {s}", .{session.id});
        try writer.print("resume: {s}\n", .{try resumeLine(init, state, target, latest.access)});
    }
    if (info.status != .running) if (latest.diagnostic) |name|
        try toonLine(writer, struct { @"error": []const u8 }{ .@"error" = latest.detail orelse name });
    if (info.answer) |answer| {
        try writer.writeAll("answer:\n");
        try writer.writeAll(answer);
    }
    try writer.flush();
}

/// How long ago, to the precision a reader acts on: `42s ago`, `4m12s ago`, `2h05m ago`.
fn ago(arena: Allocator, elapsed_ms: i64) ![]const u8 {
    const seconds: u64 = @intCast(@max(0, @divTrunc(elapsed_ms, 1000)));
    if (seconds < 60) return std.fmt.allocPrint(arena, "{d}s ago", .{seconds});
    if (seconds < 3600) return std.fmt.allocPrint(arena, "{d}m{d:0>2}s ago", .{ seconds / 60, seconds % 60 });
    return std.fmt.allocPrint(arena, "{d}h{d:0>2}m ago", .{ seconds / 3600, seconds % 3600 / 60 });
}

test "ago keeps two units at most" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    for ([_]struct { i64, []const u8 }{
        .{ -5, "0s ago" },
        .{ 42_999, "42s ago" },
        .{ 252_000, "4m12s ago" },
        .{ 7_500_000, "2h05m ago" },
    }) |case| try std.testing.expectEqualStrings(case[1], try ago(scratch.allocator(), case[0]));
}

fn openBoard(init: std.process.Init, state: []const u8, requested: ?[]const u8, diagnostic: *?[]const u8) !agent.Board.Board {
    const arena = init.arena.allocator();
    const name = requested orelse name: {
        const inherited = Config.nonempty(init.environ_map.get("AGENT_BOARD")) orelse
            return fail(arena, diagnostic, error.MissingBoard, "Name a board with --board NAME, or set AGENT_BOARD.", .{});
        break :name try boardName(arena, "AGENT_BOARD", inherited, diagnostic);
    };
    return .init(try std.fs.path.join(arena, &.{ state, "zig/boards" }), name);
}

const BoardError = struct {
    @"error": []const u8,
    help: []const u8,
};

const BoardListRow = struct {
    name: []const u8,
    state: enum { open, inactive, archived },
    messages: usize,
    active_peers: usize,
};

const BoardListToon = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    boards: []const BoardListRow,
    note: ?[]const u8 = null,
    help: []const u8,
};

const BoardStatusPeerRow = struct {
    name: []const u8,
    state: PeerState,
    provider: ?[]const u8,
    model: ?[]const u8,
    role: ?[]const u8,
    unread: usize,
    /// For a running peer: how long its turn has run and what it last did.
    activity: ?[]const u8,
    last_post: ?[]const u8,
};

const BoardPosterRow = struct {
    name: []const u8,
    last_seq: u64,
    preview: []const u8,
};

/// A table has one set of columns, so the claims table that names each
/// claim's repository is a type of its own.
fn BoardStatusToonOf(comptime ClaimRow: type) type {
    return struct {
        pub const json_schema = .{ .require_nullable_fields = false };

        board: []const u8,
        exists: ?bool = null,
        archived: ?bool = null,
        head_seq: ?u64 = null,
        messages: ?usize = null,
        active_peers: ?usize = null,
        runner: ?[]const u8 = null,
        peers: ?[]const BoardStatusPeerRow = null,
        worktrees: ?[]const BoardWorktreeRow = null,
        claims: ?[]const ClaimRow = null,
        posters: ?[]const BoardPosterRow = null,
        note: ?[]const u8 = null,
        help: ?[]const u8 = null,
    };
}

const BoardStatusToon = BoardStatusToonOf(BoardClaimRow);

/// Claims in one repository need no repository column.
fn claimsSpanRepos(claims: []const agent.Board.Claim) bool {
    for (claims) |claim| {
        if (!eql(u8, claim.repo orelse "", claims[0].repo orelse "")) return true;
    }
    return false;
}

const BoardWorktreeRow = struct {
    peer: []const u8,
    branch: []const u8,
    path: []const u8,
    /// Commits the origin checkout does not have yet.
    ahead: usize,
    dirty: usize,
};

const BoardClaimRow = struct { who: []const u8, path: []const u8 };
const BoardRepoClaimRow = struct { who: []const u8, path: []const u8, repo: []const u8 };

/// What `board claim` and `board unclaim` print, as TOON or JSON.
const BoardClaimToon = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    board: []const u8,
    holder: []const u8,
    seq: ?u64 = null,
    claimed: ?[]const []const u8 = null,
    released: ?[]const []const u8 = null,
    overlaps: ?[]const agent.Board.Overlap = null,
    note: ?[]const u8 = null,
    warning: ?[]const u8 = null,
};

fn BoardHomeToonOf(comptime BoardView: type) type {
    return struct {
        pub const json_schema = .{ .require_nullable_fields = false };

        bin: []const u8,
        description: []const u8,
        boards: ?[]const BoardListRow = null,
        board: ?BoardView = null,
        note: ?[]const u8 = null,
        help: []const []const u8,
    };
}

const BoardHomeToon = BoardHomeToonOf(BoardStatusToon);

const BoardMessageRow = struct {
    seq: u64,
    from: []const u8,
    to: ?[]const u8,
    kind: []const u8,
    reply_to: ?u64,
    /// The first later message that replies to this one, as `#12`, `#12 +2`
    /// when more follow, or `you #12` when the reader wrote it.
    replied: ?[]const u8 = null,
    text: []const u8,
};

const BoardReadToon = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    board: []const u8,
    note: ?[]const u8 = null,
    messages: ?[]const BoardMessageRow = null,
    missing_seqs: ?[]const u64 = null,
    showing: ?[]const u8 = null,
    /// Absent after a targeted read, which has nowhere to continue from.
    cursor: ?u64 = null,
    head_seq: ?u64 = null,
    help: ?[]const []const u8 = null,
};

/// What comes before the message blocks of a detail read.
const BoardDetailHead = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    board: []const u8,
    note: ?[]const u8 = null,
    missing_seqs: ?[]const u64 = null,
    showing: ?[]const u8 = null,
};

const BoardWaitTimeoutToon = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    wait: []const u8,
    board: []const u8,
    cursor: ?u64 = null,
    head_seq: ?u64 = null,
    help: []const u8,
};

const BoardPostToon = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    seq: u64,
    /// Only when the sender was not named and the default was used.
    from: ?[]const u8 = null,
    to: []const u8,
    kind: agent.Board.MessageKind,
    reply_to: ?u64 = null,
    /// Messages waiting for the sender, when it has a seat and there are any.
    unread: ?usize = null,
    note: ?[]const u8 = null,
    wait: ?[]const u8 = null,
    also: ?[]const u8 = null,
    harness_recipients: ?usize = null,
    first_unread: ?u64 = null,
    read: ?[]const u8 = null,
};

const BoardAckToon = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    board: []const u8,
    peer: []const u8,
    acked: []const u64,
    unread: usize,
    note: ?[]const u8 = null,
};

const BoardJoinToon = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    board: []const u8,
    peer: []const u8,
    state: PeerState = .interactive,
    role: ?[]const u8 = null,
    workdir: []const u8,
    seq: u64,
    note: ?[]const u8 = null,
};

const BoardLeaveStatus = enum { left, already_left, not_seated };

const BoardLeaveToon = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    status: BoardLeaveStatus,
    board: []const u8,
    peer: []const u8,
    seq: ?u64 = null,
    reason: ?[]const u8 = null,
    /// The worktree and branch that went with the seat.
    removed: ?[]const u8 = null,
};

const LeaveNoop = struct {
    type: []const u8 = "noop",
    board: []const u8,
    from: []const u8,
    reason: []const u8,
};

const default_board_read_limit: usize = 50;
const default_board_preview_bytes: usize = 1200;

fn replyCommand(arena: Allocator, cli: []const u8, board: []const u8, reader: ?[]const u8, parent: u64, peers: ?[]const u8, kind: agent.Board.MessageKind, json: bool) ![]const u8 {
    const identity = if (reader) |name| try std.fmt.allocPrint(arena, " --as {s}", .{name}) else "";
    const scope = if (peers) |names| try std.fmt.allocPrint(arena, " --from {s} --kind {t}", .{ names, kind }) else "";
    return std.fmt.allocPrint(arena, "{s} board wait --board {s}{s} --reply-to {d}{s} --timeout 5m{s}", .{ cli, board, identity, parent, scope, if (json) " --json" else "" });
}

fn samePeers(original: []const []const u8, requested: []const []const u8) bool {
    if (original.len != requested.len) return false;
    for (original) |peer| {
        for (requested) |other| {
            if (eql(u8, peer, other)) break;
        } else return false;
    }
    return true;
}

fn collectReplies(init: std.process.Init, output: *Output, writer: *Io.Writer, state: []const u8, cli: []const u8, board: agent.Board.Board, cmd: BoardCommand, parent: u64, json: bool, caller: Caller) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const first = try board.read(io, arena, gpa, .{ .seqs = &.{parent} });
    if (first.records.len == 0 or first.records[0].body != .message) {
        try writeBoardUsageError(writer, json, "--reply-to must identify a message", try std.fmt.allocPrint(arena, "{s} board read --board {s} --last 10", .{ cli, board.name }));
        output.reported = true;
        return error.BoardUsage;
    }
    const request = first.records[0].body.message;
    const respondents = request.respondents orelse cmd.respondents;
    if (respondents.len == 0 or (request.expect == null and cmd.expected == null) or (request.expect != null and cmd.expected != null and (cmd.expected != request.expect or !samePeers(respondents, cmd.respondents)))) {
        try writeBoardUsageError(writer, json, "provide the original respondent set and reply kind", if (request.expect != null) "omit --kind and --from to use the saved request" else "add --from A,B --kind answer");
        output.reported = true;
        return error.BoardUsage;
    }
    const kind = request.expect orelse cmd.expected.?;
    var reader = caller;
    if (cmd.verb == .post and reader.name == null) reader.name = "coordinator";
    const scene = try boardScene(io, arena, gpa, state, board, reader);
    // A replay cannot reconstruct the live recipients from today's seats.
    const delivery = if (cmd.verb == .post)
        try agent.Board.receipt(arena, scene.fold, first.records[0].from, request)
    else
        null;
    const names = if (request.expect == null) try std.mem.join(arena, ",", respondents) else null;
    const continuation = try replyCommand(arena, cli, board.name, reader.name, parent, names, kind, json);
    var signals: Signals = .{};
    try signals.install();
    defer signals.restore();
    const deadline: ?Io.Clock.Timestamp = if (cmd.timeout) |timeout| .fromNow(io, .{ .raw = timeout, .clock = .awake }) else null;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    while (true) {
        _ = scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const tmp = scratch.allocator();
        const current = try board.foldPeers(io, tmp, gpa);
        const log = try board.read(io, tmp, gpa, .{ .after = parent, .all_events = true });
        const active = try runner.probe(io, tmp, board);
        var recovery: ?[]const u8 = null;
        const rows = try tmp.alloc(gather.Row, respondents.len);
        var answers: std.ArrayList(agent.Board.BoardRecord) = .empty;
        var pending: usize = 0;
        for (rows, respondents) |*row, peer| {
            row.* = gather.project(peer, first.records[0], kind, log.records);
            if (row.seq) |seq| {
                for (log.records) |record| if (record.seq == seq) {
                    try answers.append(tmp, record);
                    break;
                };
            } else if (row.state == .pending) {
                if (current.seat(peer)) |seat| {
                    if (seat.harness) |harness| {
                        switch (try inspect.sessionStatus(io, gpa, state, harness.session_id) orelse .closed) {
                            .closed, .interrupted => row.state = .blocked,
                            .idle => {
                                if (seat.hasSeen(parent)) {
                                    row.state = .ended_without_reply;
                                } else if (active) |info| {
                                    if (info.paused_at == current.last_external) {
                                        row.state = .paused;
                                        recovery = try std.fmt.allocPrint(tmp, "Runner paused at --max-turns {d}. Raise the limit with {s} board run --board {s} --stop && {s} board run --board {s} --detach --max-turns <N>", .{ info.max_turns, cli, board.name, cli, board.name });
                                    }
                                } else if (cmd.verb == .post and cmd.timeout == null) {
                                    row.state = .idle;
                                    recovery = try std.fmt.allocPrint(tmp, "No runner. Start one with {s} board run --board {s} --detach or give the peer a turn manually.", .{ cli, board.name });
                                }
                            },
                            else => {},
                        }
                    }
                } else row.state = .blocked;
                if (row.state == .pending) pending += 1;
            }
        }
        var delay: Io.Duration = .fromSeconds(2);
        if (deadline) |at| delay.nanoseconds = @min(delay.nanoseconds, at.durationFromNow(io).raw.nanoseconds);
        if (pending == 0 or delay.nanoseconds <= 0) {
            const ok = answers.items.len == rows.len;
            for (rows) |*row| {
                if (row.state == .pending) row.state = .timed_out;
            }
            const report: gather.Report = .{
                .board = board.name,
                .parent = parent,
                .kind = kind,
                .also = if (delivery) |info| info.also else null,
                .harness_recipients = if (delivery) |info| info.harness_recipients else null,
                .answered = answers.items.len,
                .replies = rows,
                .continuation = if (ok) null else continuation,
                .help = if (ok) null else recovery orelse try std.fmt.allocPrint(tmp, "{s} board status --board {s}", .{ cli, board.name }),
            };
            if (json) try store.line(writer, report) else try toonLine(writer, report);
            if (scene.seat) |seat| scene.markDelivered(io, gpa, tmp, board, seat.joined_seq, answers.items, true);
            if (ok) return;
            output.reported = true;
            return if (pending != 0) error.WaitTimeout else error.ReplyMissing;
        }
        _ = try board.wait(io, tmp, gpa, .{ .filter = .{ .after = log.head_seq, .all_events = true, .limit = 1 }, .timeout = delay }, &signals.cancel);
    }
}

fn toonLine(writer: *Io.Writer, value: anytype) !void {
    try agent.codec.Toon(@TypeOf(value)).encode(writer, value);
    try writer.writeByte('\n');
    try writer.flush();
}

fn isBrokenPipe(stdout: *const Io.File.Writer, err: anyerror) bool {
    if (err == error.BrokenPipe) return true;
    if (err != error.WriteFailed) return false;
    return if (stdout.err) |io_err| io_err == error.BrokenPipe else false;
}

fn writeBoardUsageError(writer: *Io.Writer, json: bool, message: []const u8, help_text: []const u8) !void {
    const payload: BoardError = .{ .@"error" = message, .help = help_text };
    if (json) return store.line(writer, payload);
    return toonLine(writer, payload);
}

fn collapseHome(arena: Allocator, path: []const u8, home: ?[]const u8) ![]const u8 {
    const h = home orelse return path;
    if (h.len == 0) return path;
    if (eql(u8, path, h)) return "~";
    if (std.mem.startsWith(u8, path, h) and path.len > h.len and path[h.len] == '/') {
        return std.fmt.allocPrint(arena, "~{s}", .{path[h.len..]});
    }
    return path;
}

fn formatActivePeers(arena: Allocator, peers: []const agent.Board.PeerSnapshot) ![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    for (peers) |peer| {
        if (!peer.active) continue;
        try out.writer.print("{s}@{s}", .{ if (out.written().len == 0) "" else ", ", peer.name });
    }
    return if (out.written().len == 0) "none" else try out.toOwnedSlice();
}

// Native handles can receive direct mail before their first post. Match
// the same local board membership that the hook uses to collect mail.
fn receivesAppMail(init: std.process.Init, state: []const u8, name: []const u8, fold: agent.Board.FoldResult, target: []const u8) !bool {
    const arena = init.arena.allocator();
    const root = try std.fs.path.join(arena, &.{ state, "zig/boards" });
    const board = try agent.Board.Board.init(root, name);
    for (try presence.receivers(init.io, arena, init.gpa, state, board, fold)) |handle| {
        if (eql(u8, handle, target)) return true;
    }
    return false;
}

fn warnUnknownRecipient(
    init: std.process.Init,
    state: []const u8,
    output: *Output,
    board_name: []const u8,
    fold: agent.Board.FoldResult,
    target: []const u8,
    suffix: []const u8,
) void {
    if (fold.hasParticipant(target) or (receivesAppMail(init, state, board_name, fold, target) catch false)) return;
    const arena = init.arena.allocator();
    const active = formatActivePeers(arena, fold.peers) catch "none";
    const msg = std.fmt.allocPrint(arena, "No peer @{s} has joined or posted on board {s} (active: {s}). {s}", .{
        target, board_name, active, suffix,
    }) catch return;
    output.warn(arena, msg);
}

fn discardSessionDir(io: Io, root: []const u8, session_id: []const u8) void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    const sessions = Io.Dir.cwd().openDir(io, root, .{ .follow_symlinks = false }) catch return;
    defer sessions.close(io);
    sessions.deleteTree(io, session_id) catch {};
}

fn formatShellArg(arena: Allocator, text: []const u8) ![]const u8 {
    const simple = text.len > 0 and blk: {
        for (text) |c| {
            if (!(std.ascii.isAlphanumeric(c) or c == '/' or c == '.' or c == '_' or c == '-' or c == '~')) break :blk false;
        }
        break :blk true;
    };
    return if (simple) text else shellQuote(arena, text);
}

fn formatStateDirFlag(arena: Allocator, explicit_state_dir: ?[]const u8) ![]const u8 {
    const dir = explicit_state_dir orelse return "";
    return std.fmt.allocPrint(arena, " --state-dir {s}", .{try formatShellArg(arena, dir)});
}

const Directory = struct {
    rows: []const BoardListRow,
    note: ?[]const u8,
    help: []const u8,
};

const DirectoryView = enum { local, active, all };

fn boardDirectory(io: Io, arena: Allocator, gpa: Allocator, cli: []const u8, boards_root: []const u8, view: DirectoryView) !Directory {
    const scope = if (view == .local) try agent.worktree.resolve(io, arena, ".") else null;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const boards = try agent.Board.listBoards(io, arena, gpa, boards_root);
    var rows: std.ArrayList(BoardListRow) = .empty;
    var archived: usize = 0;
    var inactive: usize = 0;
    for (boards) |name| {
        const b = try agent.Board.Board.init(boards_root, name);
        _ = scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const tmp = scratch.allocator();
        const fold = if (scope) |origin|
            (dashboard.localBoard(b, io, tmp, gpa, origin) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |fatal| return fatal,
                else => continue,
            }) orelse continue
        else
            try b.foldPeers(io, tmp, gpa);
        const summary = try b.summarizeFold(tmp, fold);
        const active = summary.active_peers != 0 or summary.has_claims or (try runner.probe(io, tmp, b)) != null;
        if (view != .all) {
            if (summary.archived) {
                archived += 1;
                continue;
            }
            if (!active) {
                inactive += 1;
                continue;
            }
        }
        try rows.append(arena, .{
            .name = name,
            .state = if (summary.archived) .archived else if (active) .open else .inactive,
            .messages = summary.message_count,
            .active_peers = summary.active_peers,
        });
    }
    const note: ?[]const u8 = if (view == .local)
        try std.fmt.allocPrint(arena, "Active boards in this worktree. Across worktrees run {s} board list --all", .{cli})
    else if (archived + inactive != 0)
        try std.fmt.allocPrint(arena, "{d} of {d} boards shown ({d} archived, {d} inactive). Run {s} board list --all", .{ rows.items.len, boards.len, archived, inactive, cli })
    else if (boards.len == 0) "0 boards in this state directory" else null;
    return .{
        .rows = rows.items,
        .note = note,
        .help = if (rows.items.len == 0)
            try std.fmt.allocPrint(arena, "{s} board join --board <name> --as <peer>", .{cli})
        else
            try std.fmt.allocPrint(arena, "{s} board read --board <name> --shared", .{cli}),
    };
}

fn writeBoardList(io: Io, arena: Allocator, gpa: Allocator, writer: *Io.Writer, cli: []const u8, boards_root: []const u8, json: bool, view: DirectoryView) !void {
    const directory = try boardDirectory(io, arena, gpa, cli, boards_root, view);
    if (json) {
        const names = try arena.alloc([]const u8, directory.rows.len);
        for (names, directory.rows) |*name, row| name.* = row.name;
        return store.line(writer, BoardList{ .boards = names });
    }
    return toonLine(writer, BoardListToon{ .boards = directory.rows, .note = directory.note, .help = directory.help });
}

/// The flags that make a follow-up command read as the same reader with the same filter.
/// An unread read keeps its lower bound here; a sequential one gets its next
/// `--after` from the caller.
fn formatFilterFlags(arena: Allocator, reader: ?[]const u8, filter: agent.Board.ReadFilter, wake_for: ?[]const u8, include_all_events: bool) ![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    if (reader) |name| try out.writer.print(" --as {s}", .{name});
    if (wake_for) |peer| try out.writer.print(" --wake-for {s}", .{peer});
    if (filter.unread) try out.writer.writeAll(" --unread") else if (filter.for_peer) |peer| try out.writer.print(" --for {s}", .{peer});
    if (filter.from) |from| try out.writer.print(" --from {s}", .{from});
    if (filter.kind) |kind| try out.writer.print(" --kind {t}", .{kind});
    if (include_all_events and filter.all_events) try out.writer.writeAll(" --all-events");
    return out.toOwnedSlice();
}

/// The lower bound of a read, when it has one.
fn formatAfterFlag(arena: Allocator, after: u64) ![]const u8 {
    return if (after == 0) "" else std.fmt.allocPrint(arena, " --after {d}", .{after});
}

fn formatInlinePreview(arena: Allocator, text: []const u8, max_bytes: usize) ![]const u8 {
    const trimmed = std.mem.trim(u8, text, &std.ascii.whitespace);
    var out: Io.Writer.Allocating = .init(arena);
    var last_space = false;
    for (trimmed) |c| {
        const ch: u8 = if (c == '\n' or c == '\r' or c == '\t') ' ' else if (c == '"') '\'' else c;
        if (ch == ' ') {
            if (last_space) continue;
            last_space = true;
        } else {
            last_space = false;
        }
        try out.writer.writeByte(ch);
        if (out.written().len > max_bytes + 4) break;
    }
    const collapsed = out.written();
    if (collapsed.len <= max_bytes) return try arena.dupe(u8, collapsed);
    return std.fmt.allocPrint(arena, "{s}...", .{agent.Board.truncateUtf8Prefix(collapsed, max_bytes)});
}

fn writeBoardHome(
    init: std.process.Init,
    arena: Allocator,
    writer: *Io.Writer,
    state: []const u8,
    cli: []const u8,
    boards_root: []const u8,
) !void {
    const io = init.io;
    const gpa = init.gpa;
    const executable: []const u8 = std.process.executablePathAlloc(io, arena) catch "agent";
    const bin_display = try collapseHome(arena, executable, Config.nonempty(init.environ_map.get("HOME")));
    const description = "Coordinate multiple agents through append-only message boards";
    if (Config.nonempty(init.environ_map.get("AGENT_BOARD"))) |env_board| {
        if (agent.Board.Board.init(boards_root, env_board)) |board| {
            const status = try boardStatus(io, arena, gpa, state, board);
            const hints = try arena.dupe([]const u8, &.{
                try std.fmt.allocPrint(arena, "Run `{s} board read --board {s} --shared` to browse history", .{ cli, board.name }),
                try std.fmt.allocPrint(arena, "Run `{s} board post --board {s} --share '<message>'` for FYIs, --to NAME for action", .{ cli, board.name }),
                "Run `agent board --help` for all commands",
            });
            inline for (.{ BoardRepoClaimRow, BoardClaimRow }) |ClaimRow| {
                if (claimsSpanRepos(status.wire.claims) == @hasField(ClaimRow, "repo")) return toonLine(writer, BoardHomeToonOf(BoardStatusToonOf(ClaimRow)){
                    .bin = bin_display,
                    .description = description,
                    .board = try buildBoardStatusToon(ClaimRow, arena, status, cli),
                    .help = hints,
                });
            }
            unreachable;
        } else |_| {}
    }
    const directory = try boardDirectory(io, arena, gpa, cli, boards_root, .local);
    return toonLine(writer, BoardHomeToon{
        .bin = bin_display,
        .description = description,
        .boards = directory.rows,
        .note = directory.note,
        .help = &.{directory.help},
    });
}

fn writeBoardWaitTimeout(
    arena: Allocator,
    writer: *Io.Writer,
    board_name: []const u8,
    cli: []const u8,
    filter: agent.Board.ReadFilter,
    wake_for: ?[]const u8,
    result: agent.Board.ReadResult,
    json: bool,
    scene: BoardScene,
) !void {
    if (json) return store.line(writer, agent.Board.CursorNotice{ .cursor = .{ .seq = result.cursor } });
    const flags = try formatFilterFlags(arena, scene.self_name, filter, wake_for, false);
    return toonLine(writer, BoardWaitTimeoutToon{
        .wait = "timed out (0 matching messages arrived)",
        .board = board_name,
        .cursor = if (filter.unread) null else result.cursor,
        .head_seq = if (wake_for != null and result.head_seq > result.cursor) result.head_seq else null,
        .help = if (filter.unread)
            try std.fmt.allocPrint(arena, "run `{s} board wait --board {s}{s}{s} --timeout <duration>` to keep waiting", .{ cli, board_name, flags, try formatAfterFlag(arena, filter.after) })
        else
            try std.fmt.allocPrint(arena, "run `{s} board wait --board {s}{s} --after {d} --timeout <duration>` to keep waiting", .{
                cli, board_name, flags, result.cursor,
            }),
    });
}

fn runBoard(init: std.process.Init, output: *Output, opts: Options, cmd: BoardCommand, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const gpa = init.gpa;
    const json = cmd.json or opts.json;
    var buf: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buf);
    const writer = &stdout.interface;

    if (cmd.usage_error) |usage| {
        writeBoardUsageError(writer, usage.json or json, usage.message, usage.help) catch {};
        output.reported = true;
        return error.BoardUsage;
    }
    if (cmd.verb == .help) {
        const examples = try std.mem.replaceOwned(u8, arena, boardSubcommandHelp(cmd.help_for orelse .help), "agent board", try std.fmt.allocPrint(arena, "{s} board", .{try invokedCommand(init)}));
        Io.File.stdout().writeStreamingAll(io, examples) catch |err| {
            if (err == error.BrokenPipe) return;
            return err;
        };
        return;
    }

    const explicit_state_dir = cmd.state_dir orelse opts.state_dir;
    const state = stateRoot(init, explicit_state_dir) catch |err| {
        const msg = explainError(arena, diagnostic.*, err);
        writeBoardUsageError(writer, json, msg, "pass --state-dir <dir> or set AGENT_STATE_DIR") catch {};
        output.reported = true;
        return error.BoardUsage;
    };
    const boards_root = try std.fs.path.join(arena, &.{ state, "zig/boards" });
    // How every command this prints starts: this program, on this state root.
    const cli = try std.fmt.allocPrint(arena, "{s}{s}", .{
        try programName(init, (try init.minimal.args.toSlice(arena))[0]),
        try formatStateDirFlag(arena, if (try defaultState(init, state)) null else state),
    });

    if (cmd.verb == .home) {
        if (json) {
            writeBoardList(io, arena, gpa, writer, cli, boards_root, true, .local) catch |err| {
                if (isBrokenPipe(&stdout, err)) return;
                return err;
            };
            return;
        }
        writeBoardHome(init, arena, writer, state, cli, boards_root) catch |err| {
            if (isBrokenPipe(&stdout, err)) return;
            return err;
        };
        return;
    }

    if (cmd.verb == .list) {
        writeBoardList(io, arena, gpa, writer, cli, boards_root, json, if (cmd.all) .all else .active) catch |err| {
            if (isBrokenPipe(&stdout, err)) return;
            return err;
        };
        return;
    }

    const board = openBoard(init, state, cmd.board, diagnostic) catch |err| {
        const msg = diagnostic.* orelse explainError(arena, null, err);
        writeBoardUsageError(writer, json, msg, "pass --board <name> or set AGENT_BOARD; run 'agent board list' to see boards") catch {};
        output.reported = true;
        return error.BoardUsage;
    };
    if (cmd.verb == .close or cmd.verb == .reopen or cmd.verb == .prune) {
        return boardLifecycle(init, output, state, board, cmd.verb, writer, json, diagnostic, cli);
    }
    const inherited_peer = Config.nonempty(init.environ_map.get("AGENT_PEER"));
    // Set by the harness for a seated turn's tools. A turn on another board, or
    // a nested agent that inherited only the name, is not this seat.
    const seat_session: ?[]const u8 = if (init.environ_map.get("AGENT_BOARD")) |name|
        (if (eql(u8, name, board.name)) Config.nonempty(init.environ_map.get("AGENT_SESSION_ID")) else null)
    else
        null;
    const in_session = Config.nonempty(init.environ_map.get("AGENT_SESSION_ID")) != null;
    const self_name: ?[]const u8 = cmd.as orelse if (inherited_peer) |raw| peerName(arena, "AGENT_PEER", raw, diagnostic) catch |err| {
        const msg = diagnostic.* orelse explainError(arena, null, err);
        writeBoardUsageError(writer, json, msg, name_rule ++ " The name all is reserved.") catch {};
        output.reported = true;
        return error.BoardUsage;
    } else null;

    const caller: Caller = .{ .name = self_name, .explicit = cmd.as != null, .seat_session = seat_session, .in_session = in_session };

    switch (cmd.verb) {
        .home, .help, .list, .close, .prune, .reopen => unreachable,
        .post => {
            const raw_text = switch (cmd.text.?) {
                .literal => |text| text,
                .stdin => std.mem.trimEnd(u8, try readStdin(io, arena), "\r\n"),
            };
            if (std.mem.trim(u8, raw_text, &std.ascii.whitespace).len == 0) {
                writeBoardUsageError(writer, json, "message is empty or whitespace-only", "pass a non-empty message: agent board post --board <name> '<message>' (or pipe text to '-')") catch {};
                output.reported = true;
                return error.BoardUsage;
            }
            if (!std.unicode.utf8ValidateSlice(raw_text)) {
                writeBoardUsageError(writer, json, "message is not valid UTF-8 text", "encode the message as UTF-8") catch {};
                output.reported = true;
                return error.BoardUsage;
            }
            const fold = try board.foldPeers(io, arena, gpa);
            const from = self_name orelse "coordinator";
            const kind = cmd.filter.kind orelse .note;
            // With no --to, a message that names a peer goes to the first one named.
            const to = if (cmd.share or cmd.to_given) cmd.to else agent.Board.firstMention(raw_text);
            if (cmd.expected != null) for (cmd.respondents) |name| {
                if (eql(u8, name, from) or fold.seat(name) == null) {
                    try writeBoardUsageError(writer, json, try std.fmt.allocPrint(arena, "cannot await {s}: expected another seated peer", .{name}), try std.fmt.allocPrint(arena, "{s} board status --board {s}", .{ cli, board.name }));
                    output.reported = true;
                    return error.BoardUsage;
                }
            };
            const message: agent.Board.Message = .{ .share = if (cmd.share) true else null, .to = to, .kind = kind, .expect = cmd.expected, .respondents = if (cmd.expected != null) cmd.respondents else null, .reply_to = cmd.reply_to, .text = raw_text };
            const scope = try agent.worktree.resolve(io, arena, ".");
            const seq = try board.withCreationScope(scope).post(io, gpa, from, message);
            // Whoever the message ended up addressed to, named by flag or in the text.
            if (to) |target| warnUnknownRecipient(init, state, output, board.name, fold, target, "The message was posted.");
            if (cmd.reply_to) |reply| if (reply > fold.head_seq) {
                const warn = try std.fmt.allocPrint(arena, "Sequence #{d} does not exist yet on board {s} (head seq {d}). The message was posted.", .{ reply, board.name, fold.head_seq });
                output.emit(.{ .diagnostic = .{ .message = warn } }) catch {};
            };
            if (cmd.expected != null) return collectReplies(init, output, writer, state, cli, board, cmd, seq, json, caller);
            if (json) {
                store.line(writer, postedRecord(io, arena, gpa, board, seq) orelse agent.Board.BoardRecord{
                    .seq = seq,
                    .ts_ms = store.now(io),
                    .from = from,
                    .body = .{ .message = message },
                }) catch |err| {
                    if (isBrokenPipe(&stdout, err)) return;
                    return err;
                };
                return;
            }
            const idle = if (to) |target| try idlePeerNote(init.io, init.gpa, arena, state, cli, board, fold, target, from) else null;
            const info = try agent.Board.receipt(arena, try board.foldPeers(io, arena, gpa), from, message);
            toonLine(writer, BoardPostToon{
                .seq = seq,
                .from = if (self_name == null) "coordinator (default; pass --as NAME to post as someone else)" else null,
                .to = if (cmd.share) "shared history (no wake)" else to orelse "all",
                .kind = kind,
                .reply_to = cmd.reply_to,
                .also = info.also,
                .harness_recipients = if (cmd.share) null else info.harness_recipients,
                .first_unread = if (info.unread.len > 0) info.unread[0].seq else null,
                .unread = if (info.unread.len > 0) info.unread.len else null,
                .read = if (info.unread.len > 0) try std.fmt.allocPrint(arena, "{s} board read --board {s} --as {s} --unread", .{ cli, board.name, from }) else null,
                .wait = if (!cmd.share and (kind == .question or kind == .brief)) try replyCommand(arena, cli, board.name, from, seq, to orelse "<peers>", if (kind == .question and !(idle != null and idle.?.auto_answer)) .answer else .done, false) else null,
                .note = if (idle) |hint| hint.text else null,
            }) catch |err| {
                if (isBrokenPipe(&stdout, err)) return;
                return err;
            };
            return;
        },
        .read => {
            var effective_filter = unreadFilter(cmd.filter, self_name) catch |err| {
                writeBoardUsageError(writer, json, unreadFilterMessage(err), "pass --as <name> or set AGENT_PEER, and drop --for") catch {};
                output.reported = true;
                return error.BoardUsage;
            };
            // What a reader asks for by number, or has yet to see, it gets whole.
            const effective_full = cmd.full or effective_filter.seqs != null or effective_filter.unread;
            if (!json and !effective_full and effective_filter.limit == null and effective_filter.last == null) {
                effective_filter.limit = default_board_read_limit;
            }
            const scene = try boardScene(io, arena, gpa, state, board, caller);
            if (cmd.shared) {
                const view = try agent.Board.sharedPage(arena, scene.fold, board.name, cmd.before, cmd.filter.limit orelse 12, cli);
                if (json) return store.line(writer, view);
                return toonLine(writer, view);
            }
            effective_filter.during_turn = scene.running;
            const result = try board.read(io, arena, gpa, effective_filter);
            writeRecords(arena, writer, board.name, cli, effective_filter, result, json, effective_full, scene) catch |err| {
                if (isBrokenPipe(&stdout, err)) return;
                return err;
            };
            if (scene.seat) |seat| scene.markDelivered(io, gpa, arena, board, seat.joined_seq, result.records, json or effective_full);
            if (!json) writePeerLine(io, arena, gpa, writer, state, board);
            return;
        },
        .wait => {
            if (cmd.reply_to != null) return collectReplies(init, output, writer, state, cli, board, cmd, cmd.reply_to.?, json, caller);
            var filter = unreadFilter(cmd.filter, self_name) catch |err| {
                writeBoardUsageError(writer, json, unreadFilterMessage(err), "pass --as <name> or set AGENT_PEER, and drop --for") catch {};
                output.reported = true;
                return error.BoardUsage;
            };
            // The seat that started waiting. A later holder of the name is someone else.
            const waiting_seat: ?u64 = if (self_name) |name|
                if ((try board.foldPeers(io, arena, gpa)).seat(name)) |seat| seat.joined_seq else null
            else
                null;
            var signals: Signals = .{};
            try signals.install();
            defer signals.restore();
            // While a running turn's preamble is what hides a message, the wait
            // looks again every little while: a turn that dies appends nothing.
            const look: Io.Duration = .fromSeconds(2);
            var left = cmd.timeout;
            const result = while (true) {
                filter.during_turn = filter.unread and (try boardScene(io, arena, gpa, state, board, caller)).running;
                const slice = if (!filter.during_turn) left else if (left) |all| @as(Io.Duration, .{ .nanoseconds = @min(all.nanoseconds, look.nanoseconds) }) else look;
                const found = board.wait(io, arena, gpa, .{
                    .filter = filter,
                    .wake_for = cmd.wake_for,
                    .timeout = slice,
                }, &signals.cancel) catch |err| switch (err) {
                    error.Cancelled => return fail(arena, diagnostic, err, "Stopped waiting.", .{}),
                    else => return err,
                };
                if (!found.timed_out or !filter.during_turn) break found;
                if (left) |*all| {
                    all.nanoseconds -= slice.?.nanoseconds;
                    if (all.nanoseconds <= 0) break found;
                }
            };
            // Taken after the wait, so the seat is the one the reader acts as.
            const scene = try boardScene(io, arena, gpa, state, board, caller);

            if (result.timed_out) {
                writeBoardWaitTimeout(arena, writer, board.name, cli, filter, cmd.wake_for, result, json, scene) catch |err| {
                    if (!isBrokenPipe(&stdout, err)) return err;
                };
                if (!json) writePeerLine(io, arena, gpa, writer, state, board);
                output.reported = true;
                return error.WaitTimeout;
            }
            const whole = cmd.full or filter.unread;
            writeRecords(arena, writer, board.name, cli, filter, result, json, whole, scene) catch |err| {
                if (isBrokenPipe(&stdout, err)) return;
                return err;
            };
            if (waiting_seat) |joined_seq| scene.markDelivered(io, gpa, arena, board, joined_seq, result.records, json or whole);
            if (!json) writePeerLine(io, arena, gpa, writer, state, board);
            return;
        },
        .ack => {
            const name = self_name orelse {
                writeBoardUsageError(writer, json, "board ack requires a peer name", "pass --as <name> or set AGENT_PEER") catch {};
                output.reported = true;
                return error.BoardUsage;
            };
            const fold = try board.foldPeers(io, arena, gpa);
            const seat = fold.seat(name) orelse {
                const msg = try std.fmt.allocPrint(arena, "@{s} has no seat on board {s}, so it has nothing to acknowledge", .{ name, board.name });
                const hint = try std.fmt.allocPrint(arena, "take a seat first: {s} board join --board {s} --as {s}", .{ cli, board.name, name });
                writeBoardUsageError(writer, json, msg, hint) catch {};
                output.reported = true;
                return error.BoardUsage;
            };
            const unread = try fold.unread(arena, seat, false);
            var acked: std.ArrayList(u64) = .empty;
            for (unread) |record| {
                const wanted = if (cmd.filter.seqs) |seqs| std.mem.findScalar(u64, seqs, record.seq) != null else true;
                if (wanted) try acked.append(arena, record.seq);
            }
            // An explicit acknowledgement that cannot be kept is an error.
            if (acked.items.len > 0) try board.markSeen(io, gpa, name, seat.joined_seq, acked.items);
            const write_res = if (json)
                store.line(writer, BoardAckToon{ .board = board.name, .peer = name, .acked = acked.items, .unread = unread.len - acked.items.len })
            else
                toonLine(writer, BoardAckToon{
                    .board = board.name,
                    .peer = name,
                    .acked = acked.items,
                    .unread = unread.len - acked.items.len,
                    .note = if (acked.items.len == 0) "nothing to acknowledge: none of these is an unread message for you" else null,
                });
            write_res catch |err| {
                if (isBrokenPipe(&stdout, err)) return;
                return err;
            };
            return;
        },
        .join => {
            const name = self_name orelse {
                writeBoardUsageError(writer, json, "board join requires a seat name", "pass --as <name> or set AGENT_PEER") catch {};
                output.reported = true;
                return error.BoardUsage;
            };
            const fold = try board.foldPeers(io, arena, gpa);
            var note: ?[]const u8 = null;
            const record: agent.Board.BoardRecord = if (fold.seat(name)) |held| existing: {
                if (held.harness != null) {
                    const msg = try std.fmt.allocPrint(arena, "@{s} on board {s} is held by a harness session", .{ name, board.name });
                    const hint = try std.fmt.allocPrint(arena, "choose another name, or free it: {s} board leave --board {s} --as {s}", .{ cli, board.name, name });
                    writeBoardUsageError(writer, json, msg, hint) catch {};
                    output.reported = true;
                    return error.BoardUsage;
                }
                note = "already seated; nothing changed (leave and join again to change role or workdir)";
                // The record that took the seat, as it was stored.
                break :existing postedRecord(io, arena, gpa, board, held.joined_seq) orelse return error.BoardRecordMissing;
            } else joined: {
                const info: agent.Board.Joined = .{
                    .workdir = if (cmd.workdir) |dir| try resolvePath(io, arena, dir) else try std.process.currentPathAlloc(io, arena),
                    .role = cmd.role,
                };
                const seq = board.join(io, gpa, name, info) catch |err| {
                    const msg = try std.fmt.allocPrint(arena, "cannot join board {s} as @{s} ({s})", .{ board.name, name, @errorName(err) });
                    writeBoardUsageError(writer, json, msg, "run 'agent board status' to see who holds the seat") catch {};
                    output.reported = true;
                    return error.BoardUsage;
                };
                break :joined postedRecord(io, arena, gpa, board, seq) orelse return error.BoardRecordMissing;
            };
            const write_res = if (json) store.line(writer, record) else toonLine(writer, BoardJoinToon{
                .board = board.name,
                .peer = name,
                .role = record.body.joined.role,
                .workdir = record.body.joined.workdir,
                .seq = record.seq,
                .note = note,
            });
            write_res catch |err| {
                if (isBrokenPipe(&stdout, err)) return;
                return err;
            };
            if (!json) writePeerLine(io, arena, gpa, writer, state, board);
            return;
        },
        .run => return boardRun(init, output, cmd, state, board, json, writer, diagnostic),
        .mcp => return board_mcp.run(io, gpa, state, board, self_name orelse {
            writeBoardUsageError(writer, json, "board mcp requires a peer name", "pass --as <name>; the harness starts this server for a seated peer") catch {};
            output.reported = true;
            return error.BoardUsage;
        }),
        .status => {
            const status = try boardStatus(io, arena, gpa, state, board);
            const write_res = if (json) store.line(writer, status.wire) else formatStatus(arena, writer, status, cli);
            write_res catch |err| {
                if (isBrokenPipe(&stdout, err)) return;
                return err;
            };
            return;
        },
        .claim, .unclaim => {
            const holder = self_name orelse "coordinator";
            const cwd = try canonicalDir(io, arena, ".");
            const here = try agent.worktree.resolve(io, arena, cwd);
            const paths = try arena.alloc([]const u8, cmd.paths.len);
            for (paths, cmd.paths) |*path, raw| {
                path.* = if (here.repo != null)
                    agent.seat_worktree.claimPath(arena, here.root, cwd, raw) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        error.OutsideRepository => {
                            const msg = try std.fmt.allocPrint(arena, "'{f}' is outside this repository ({s})", .{ escaped(raw, .lower), here.root });
                            writeBoardUsageError(writer, json, msg, "claim paths inside the repository you are standing in") catch {};
                            output.reported = true;
                            return error.BoardUsage;
                        },
                    }
                else
                    try std.fs.path.resolve(arena, &.{ cwd, raw });
            }
            const repo = here.repo;
            var view: BoardClaimToon = .{ .board = board.name, .holder = holder };
            if (cmd.verb == .claim) {
                const result = try board.withCreationScope(here).claim(io, arena, gpa, holder, repo, paths);
                view.seq = result.seq;
                if (result.claimed.len > 0) view.claimed = result.claimed else view.note = "already held; nothing recorded";
                if (result.overlaps.len > 0) {
                    view.overlaps = result.overlaps;
                    view.warning = "these paths overlap another peer's claim. Both claims stand; settle who edits what with the holder before editing";
                }
            } else {
                const result = try board.unclaim(io, arena, gpa, holder, repo, paths);
                view.seq = result.seq;
                if (result.released.len == 0) {
                    view.note = "nothing to release";
                } else {
                    const released = try arena.alloc([]const u8, result.released.len);
                    for (released, result.released) |*path, held| path.* = held.path;
                    view.released = released;
                }
            }
            const write_res = if (json) store.line(writer, view) else toonLine(writer, view);
            write_res catch |err| {
                if (isBrokenPipe(&stdout, err)) return;
                return err;
            };
            return;
        },
        .leave => {
            const name = self_name orelse {
                writeBoardUsageError(writer, json, "board leave requires a peer name", "pass --as <name> or set AGENT_PEER") catch {};
                output.reported = true;
                return error.BoardUsage;
            };
            const fold = try board.foldPeers(io, arena, gpa);
            const peer: ?agent.Board.PeerSnapshot = for (fold.peers) |candidate| {
                if (candidate.active and eql(u8, candidate.name, name)) break candidate;
            } else null;
            const owned: ?agent.Board.Worktree = if (peer) |seated| seated.worktree else null;
            const leave_command = try std.fmt.allocPrint(arena, "{s} board leave --board {s} --as {s} --close", .{ cli, board.name, name });
            if (owned) |worktree| {
                if (!cmd.close) {
                    const msg = try std.fmt.allocPrint(arena, "@{s} has its own worktree at {s}, and leaving without --close would orphan it", .{ name, worktree.path });
                    writeBoardUsageError(writer, json, msg, try std.fmt.allocPrint(arena, "run: {s}", .{leave_command})) catch {};
                    output.reported = true;
                    return error.BoardUsage;
                }
                // Holding the session means no turn can add work between
                // the look and the removal. A busy session keeps the seat.
                const sessions = try std.fs.path.join(arena, &.{ state, "zig/sessions" });
                var owner: ?store.Owner = if (peer.?.harness) |harness| drainOwner(io, arena, gpa, sessions, harness.session_id) catch |err| switch (err) {
                    error.FileNotFound => null,
                    else => return err,
                } else null;

                defer if (owner) |*held| held.deinit();
                if (!cmd.force) if (try worktreeHolds(io, arena, worktree, name)) |held| {
                    writeBoardUsageError(writer, json, held, try worktreeRecovery(io, arena, worktree, leave_command)) catch {};
                    output.reported = true;
                    return error.WorktreeHoldsWork;
                };
                if (owner) |*held| if (held.session.state != .closed) {
                    try closeSession(init, held, diagnostic);
                    try output.closed(held.session);
                };
                if (try agent.seat_worktree.remove(io, arena, worktree)) |refusal| {
                    const msg = try std.fmt.allocPrint(arena, "Git could not remove @{s}'s worktree or branch: {s}. The seat is kept", .{ name, refusal.message });
                    writeBoardUsageError(writer, json, msg, try std.fmt.allocPrint(arena, "fix that, then run again: {s}", .{leave_command})) catch {};
                    output.reported = true;
                    return error.WorktreeHoldsWork;
                }
            } else if (cmd.close and peer != null) {
                // A close that can be retried has to leave the seat in place.
                try closePeer(init, output.*, state, board, name, diagnostic);
            }
            const removed: ?[]const u8 = if (owned) |worktree|
                try std.fmt.allocPrint(arena, "worktree {s} and branch {s}", .{ worktree.path, worktree.branch })
            else
                null;
            const leave_res = try board.leaveIdempotent(io, gpa, name, cmd.reason);
            const write_res = switch (leave_res) {
                .left => |seq| if (json)
                    store.line(writer, postedRecord(io, arena, gpa, board, seq) orelse agent.Board.BoardRecord{
                        .seq = seq,
                        .ts_ms = store.now(io),
                        .from = name,
                        .body = .{ .left = .{ .reason = cmd.reason } },
                    })
                else
                    toonLine(writer, BoardLeaveToon{
                        .status = .left,
                        .board = board.name,
                        .peer = name,
                        .seq = seq,
                        .reason = cmd.reason,
                        .removed = removed,
                    }),
                .already_left => |seq| if (json)
                    store.line(writer, postedRecord(io, arena, gpa, board, seq) orelse agent.Board.BoardRecord{
                        .seq = seq,
                        .ts_ms = store.now(io),
                        .from = name,
                        .body = .{ .left = .{ .reason = cmd.reason } },
                    })
                else
                    toonLine(writer, BoardLeaveToon{
                        .status = .already_left,
                        .board = board.name,
                        .peer = name,
                        .seq = seq,
                        .reason = "no-op",
                    }),
                .not_seated => |why| if (json)
                    store.line(writer, LeaveNoop{
                        .board = board.name,
                        .from = name,
                        .reason = @tagName(why),
                    })
                else
                    toonLine(writer, BoardLeaveToon{
                        .status = .not_seated,
                        .board = board.name,
                        .peer = name,
                        .reason = @tagName(why),
                    }),
            };
            write_res catch |err| {
                if (isBrokenPipe(&stdout, err)) return;
                return err;
            };
            return;
        },
    }
}

/// True for a directory inside a worktree that `--worktree` created.
fn inBoardWorktree(arena: Allocator, state: []const u8, workdir: []const u8) !bool {
    const boards = try std.fs.path.join(arena, &.{ state, "zig/boards" });
    if (!std.mem.startsWith(u8, workdir, boards) or workdir.len == boards.len or workdir[boards.len] != '/') return false;
    var parts = std.mem.splitScalar(u8, workdir[boards.len + 1 ..], '/');
    _ = parts.next();
    return eql(u8, parts.next() orelse return false, "worktrees") and parts.next() != null;
}

/// What removing the worktree would lose, or null when nothing would be.
fn worktreeHolds(io: Io, arena: Allocator, owned: agent.Board.Worktree, name: []const u8) !?[]const u8 {
    const now = try agent.seat_worktree.inspect(io, arena, owned);
    if (now.disposable(owned)) return null;
    var out: Io.Writer.Allocating = .init(arena);
    try out.writer.print("@{s}'s worktree still holds work:", .{name});
    var listed = false;
    switch (now.presence) {
        .unreadable => {
            try out.writer.print(" Git cannot read {s} as the checkout of {s}, so what it holds is unknown", .{ owned.path, owned.branch });
            listed = true;
        },
        .gone => {},
        .checkout => {
            if (!now.onBranch(owned)) {
                if (now.head.len == 0)
                    try out.writer.print(" HEAD is detached instead of on {s}", .{owned.branch})
                else
                    try out.writer.print(" HEAD is on '{s}' instead of {s}", .{ now.head, owned.branch });
                listed = true;
            }
            if (now.dirty > 0) {
                try out.writer.print("{s} {d} uncommitted or untracked path{s}", .{ if (listed) ";" else "", now.dirty, if (now.dirty == 1) "" else "s" });
                listed = true;
            }
        },
    }
    if (now.ahead) |count| {
        if (count > 0) try out.writer.print("{s} {d} commit{s} on {s} not merged into {s}", .{ if (listed) ";" else "", count, if (count == 1) "" else "s", owned.branch, owned.origin });
    } else if (now.branch_exists) {
        try out.writer.print("{s} cannot compare {s} with the checkout at {s}", .{ if (listed) ";" else "", owned.branch, owned.origin });
    }
    return try out.toOwnedSlice();
}

fn worktreeRecovery(io: Io, arena: Allocator, owned: agent.Board.Worktree, leave_command: []const u8) ![]const u8 {
    // With the directory gone only the branch is left to keep or discard.
    Io.Dir.cwd().access(io, owned.path, .{}) catch |err| switch (err) {
        error.FileNotFound => return std.fmt.allocPrint(arena, "the worktree directory is gone, so only branch {s} is left | keep its commits: git -C {s} merge {s} | then: {s} | to discard them instead: {s} --force", .{
            owned.branch, try shellQuote(arena, owned.origin), owned.branch, leave_command, leave_command,
        }),
        else => {},
    };
    return std.fmt.allocPrint(arena, "inspect: git -C {s} status | keep the work: commit it there, then git -C {s} merge {s} | then: {s} | to discard the work instead: {s} --force (a cherry-picked or squash-merged branch also needs --force)", .{
        try shellQuote(arena, owned.path), try shellQuote(arena, owned.origin), owned.branch, leave_command, leave_command,
    });
}

/// Closes the session of the peer that holds `name`. With no session left to
/// close it says so, and the peer can still leave.
fn closePeer(init: std.process.Init, output: Output, state: []const u8, board: agent.Board.Board, name: []const u8, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    const fold = try board.foldPeers(init.io, arena, init.gpa);
    const seat = fold.seat(name) orelse {
        const message = try std.fmt.allocPrint(arena, "No active peer @{s} on board {s}, so there is no session to close.", .{ name, board.name });
        return output.emit(.{ .diagnostic = .{ .message = message } });
    };
    const id = if (seat.harness) |harness| harness.session_id else {
        const message = try std.fmt.allocPrint(arena, "@{s} is an interactive seat, so there is no session to close.", .{name});
        return output.emit(.{ .diagnostic = .{ .message = message } });
    };
    const root = try std.fs.path.join(arena, &.{ state, "zig/sessions" });
    var owner = drainOwner(init.io, arena, init.gpa, root, id) catch |err| switch (err) {
        error.FileNotFound => {
            const message = try std.fmt.allocPrint(arena, "Session {s} is missing, so there is nothing to close.", .{id});
            return output.emit(.{ .diagnostic = .{ .message = message } });
        },
        else => return err,
    };
    defer owner.deinit();
    if (owner.session.state == .closed) {
        const message = try std.fmt.allocPrint(arena, "Session {s} is already closed ({t}).", .{ id, owner.session.release });
        return output.emit(.{ .diagnostic = .{ .message = message } });
    }
    try closeSession(init, &owner, diagnostic);
    try output.closed(owner.session);
}

const SkillRow = struct { skill: []const u8, app: skill.Target, state: []const u8, path: []const u8 };

const SkillReport = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    /// What an installed skill runs: `agent`, or this executable's path.
    command: []const u8,
    skills: []const SkillRow,
    help: ?[]const u8 = null,
};

fn runSkill(init: std.process.Init, output: *Output, opts: Options, cmd: SkillCommand) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const json = cmd.json or opts.json;
    var buf: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buf);
    const writer = &stdout.interface;
    if (cmd.usage_error) |usage| {
        writeBoardUsageError(writer, json, usage.@"error", usage.help) catch {};
        output.reported = true;
        return error.BoardUsage;
    }
    switch (cmd.verb) {
        .help => return Io.File.stdout().writeStreamingAll(io, skill_help),
        // Portable text: the committed copies under zig/skills are exactly this.
        .show => return Io.File.stdout().writeStreamingAll(io, try skill.render(arena, skill.find(cmd.name.?).?, "agent")),
        .status, .install => {},
    }
    const invoke = try skill.commandName(io, arena, init.environ_map);
    const home = Config.nonempty(init.environ_map.get("HOME"));
    var rows: std.ArrayList(SkillRow) = .empty;
    var behind = false;
    for (skill.all) |one| for (cmd.targets) |target| {
        const copy = try skill.Copy.find(io, arena, one, target, invoke, init.environ_map);
        const state: []const u8 = if (cmd.verb == .status) @tagName(copy.state) else switch (copy.state) {
            .current => "unchanged",
            .missing => "installed",
            .stale => "repaired",
        };
        if (cmd.verb == .install and copy.state != .current) try copy.write(io);
        if (copy.state != .current) behind = true;
        try rows.append(arena, .{ .skill = copy.skill, .app = target, .state = state, .path = try collapseHome(arena, copy.path, home) });
    };
    const report: SkillReport = .{
        .command = invoke,
        .skills = rows.items,
        .help = if (cmd.verb == .install)
            "start a new session in each app to load the skills; print one with `agent skill show NAME`"
        else if (behind)
            "run `agent skill install` to write the missing and stale copies"
        else
            null,
    };
    if (json) return store.line(writer, report);
    // Installing again with nothing to change is a silent success.
    if (cmd.verb == .install and !behind) return;
    return toonLine(writer, report);
}

const BoardList = struct { boards: []const []const u8 };
/// A done post can arrive just before the provider releases its session.
/// Never wait on a busy session while holding the board append lock.
fn drainOwner(io: Io, arena: Allocator, gpa: Allocator, root: []const u8, id: []const u8) !store.Owner {
    const until = Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromSeconds(3), .clock = .awake });
    while (true) {
        return store.Owner.open(io, arena, gpa, root, id) catch |err| switch (err) {
            error.SessionBusy => {
                if (until.durationFromNow(io).raw.nanoseconds <= 0) return err;
                try io.sleep(.fromMilliseconds(100), .awake);
                continue;
            },
            else => return err,
        };
    }
}

fn boardLifecycle(init: std.process.Init, output: *Output, state: []const u8, board: agent.Board.Board, verb: BoardVerb, writer: *Io.Writer, json: bool, diagnostic: *?[]const u8, cli: []const u8) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const gpa = init.gpa;
    const Result = struct { board: []const u8, status: []const u8 };
    const result: Result = .{
        .board = board.name,
        .status = status: {
            if (verb == .close) _ = try stopRunner(init, board, diagnostic);
            const sessions = try std.fs.path.join(arena, &.{ state, "zig/sessions" });
            // Drain before taking the append lock. A turn may still be writing its finish event.
            if (verb == .close) {
                const initial = try board.foldPeers(io, arena, gpa);
                for (initial.peers) |peer| {
                    if (!peer.active) continue;
                    const h = peer.harness orelse continue;
                    var owner = drainOwner(io, arena, gpa, sessions, h.session_id) catch |err| switch (err) {
                        error.FileNotFound => continue,
                        else => return err,
                    };
                    owner.deinit();
                }
            }
            const guard = (try board.lifecycle(io, arena, gpa)) orelse {
                if (verb == .prune) break :status "already absent";
                try writeBoardUsageError(writer, json, "No board history found", try std.fmt.allocPrint(arena, "{s} board list --all", .{cli}));
                output.reported = true;
                return error.BoardNotFound;
            };
            defer guard.deinit();
            if (verb == .reopen) {
                try guard.setArchived(false);
                break :status if (guard.fold.archived) "reopened" else "already open";
            }
            if (try runner.probe(io, arena, board) != null) return fail(arena, diagnostic, error.RunnerActive, "Stop the runner with {s} board run --board {s} --stop", .{ cli, board.name });
            if (verb == .prune) {
                try guard.prune(board, arena);
                break :status "pruned";
            }
            if (guard.fold.archived) break :status "already closed";

            // Validate every checkout and reserve every session before retiring any.
            var owners: std.ArrayList(store.Owner) = .empty;
            defer for (owners.items) |*owner| owner.deinit();
            try owners.ensureTotalCapacity(arena, guard.fold.peers.len);
            for (guard.fold.peers) |peer| {
                if (!peer.active) continue;
                if (peer.harness) |h| {
                    if (store.Owner.open(io, arena, gpa, sessions, h.session_id)) |owner| {
                        owners.appendAssumeCapacity(owner);
                    } else |err| if (err != error.FileNotFound) return err;
                }
                if (peer.worktree) |wt| if (try worktreeHolds(io, arena, wt, peer.name)) |held| {
                    try writeBoardUsageError(writer, json, held, try std.fmt.allocPrint(arena, "preserve and merge your changes in {s}, then run {s} board close --board {s}", .{ wt.path, cli, board.name }));
                    output.reported = true;
                    return error.WorktreeHoldsWork;
                };
            }
            for (owners.items) |*owner| {
                if (owner.session.state != .closed) try closeSession(init, owner, diagnostic);
            }
            for (guard.fold.peers) |peer| {
                if (!peer.active) continue;
                if (peer.worktree) |wt| if (try agent.seat_worktree.remove(io, arena, wt)) |refusal| return fail(arena, diagnostic, error.WorktreeHoldsWork, "Could not remove {s}: {s}", .{ wt.path, refusal.message });
            }
            try guard.setArchived(true);
            break :status "closed";
        },
    };
    if (json) return store.line(writer, result);
    return toonLine(writer, result);
}

const SecretList = struct { secrets: []const agent.secret.Summary };

fn runSecret(init: std.process.Init, opts: Options, cmd: SecretCommand, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const gpa = init.gpa;
    if (cmd.verb == .help) return Io.File.stdout().writeStreamingAll(io, secret_help);
    var buf: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buf);
    const writer = &stdout.interface;
    switch (cmd.verb) {
        .help => unreachable,
        .set => {
            const name = cmd.name.?;
            const prompt = try std.fmt.allocPrint(arena, "Enter secret value for '{s}': ", .{name});
            const value = try agent.secret.readSecretInput(io, gpa, Io.File.stdin(), Io.File.stderr(), prompt);
            defer agent.secret.scrubAndFree(gpa, value);
            try agent.secret.setApiKey(io, gpa, name, value, init.environ_map);
            try writer.print("Stored secret '{s}' in OS keyring.\n", .{name});
            return writer.flush();
        },
        .list => {
            const json = cmd.json or opts.json;
            const summaries = try agent.secret.list(io, gpa, arena, init.environ_map);
            if (json) return store.line(writer, SecretList{ .secrets = summaries });
            if (summaries.len == 0) {
                try writer.writeAll("(no secrets)\n");
                return writer.flush();
            }
            for (summaries) |item| {
                try writer.print("{s}\t{t}\n", .{ item.name, item.kind });
            }
            return writer.flush();
        },
        .delete => {
            const name = cmd.name.?;
            const deleted = try agent.secret.delete(io, gpa, name, init.environ_map);
            if (!deleted) {
                return fail(arena, diagnostic, error.SecretNotFound, "Secret '{s}' was not found in the OS keyring.", .{name});
            }
            try writer.print("Deleted secret '{s}'.\n", .{name});
            return writer.flush();
        },
    }
}

/// The stored form of a message, with its exact timestamp.
fn postedRecord(io: Io, arena: Allocator, gpa: Allocator, board: agent.Board.Board, seq: u64) ?agent.Board.BoardRecord {
    const found = board.read(io, arena, gpa, .{ .after = seq - 1, .all_events = true, .limit = 1 }) catch return null;
    return if (found.records.len == 1 and found.records[0].seq == seq) found.records[0] else null;
}

/// The cursor is the value to pass as the next `--after`.
fn writeRecords(
    arena: Allocator,
    writer: *Io.Writer,
    board_name: []const u8,
    cli: []const u8,
    filter: agent.Board.ReadFilter,
    result: agent.Board.ReadResult,
    json: bool,
    full: bool,
    scene: BoardScene,
) !void {
    if (json) {
        for (result.records) |record| try store.line(writer, record);
        // A targeted read has no next page, so it reports the head and no cursor.
        const notice: agent.Board.CursorNotice = if (filter.seqs != null)
            .{ .head = .{ .seq = result.head_seq } }
        else
            .{ .cursor = .{ .seq = result.cursor } };
        return store.line(writer, notice);
    }
    var doc = try buildBoardReadToon(arena, board_name, cli, scene.self_name, filter, result, full);

    if (filter.seqs != null) {
        doc.cursor = null;
        doc.head_seq = result.head_seq;
    }
    // An unread reader never continues from a position, unless a page was cut short.
    if (filter.unread and doc.showing == null) {
        doc.cursor = null;
        doc.head_seq = null;
    }
    if (filter.unread and scene.seat == null) {
        const hint = try std.fmt.allocPrint(arena, "@{s} has no seat on this board, so nothing it reads is remembered; run `{s} board join --board {s} --as {s}`", .{
            filter.for_peer.?, cli, board_name, filter.for_peer.?,
        });
        var hints: std.ArrayList([]const u8) = .empty;
        if (doc.help) |items| try hints.appendSlice(arena, items);
        try hints.append(arena, hint);
        doc.help = try hints.toOwnedSlice(arena);
    }
    if (filter.unread and result.records.len == 0 and scene.fold.messages.len > 0) {
        const hint = try std.fmt.allocPrint(arena, "{d} messages in shared history: {s} board read --board {s} --shared", .{ scene.fold.messages.len, cli, board_name });
        doc.help = try std.mem.concat(arena, []const u8, &.{ doc.help orelse &.{}, &.{hint} });
    }
    const rows = doc.messages orelse &.{};
    for (@constCast(rows), result.records) |*row, record| {
        if (record.body == .message) row.replied = try scene.repliedMark(arena, record.seq);
    }
    if (!full) return toonLine(writer, doc);

    // Detail view: each message whole, under one line that says what it is.
    try toonLine(writer, BoardDetailHead{
        .board = doc.board,

        .note = doc.note,
        .missing_seqs = doc.missing_seqs,
        .showing = doc.showing,
    });
    for (rows, result.records) |row, record| {
        try writer.print("\n--- #{d} {s}", .{ row.seq, row.from });
        if (record.body == .message) try writer.print(" -> {s}", .{row.to orelse "all"});
        try writer.print(" | {s}", .{row.kind});
        if (row.reply_to) |reply| try writer.print(" | reply #{d}", .{reply});
        try scene.fold.writeLinks(writer, record.seq);
        if (try inspect.formatTime(arena, record.ts_ms)) |time| try writer.print(" | {s}", .{time});
        try writer.print("\n{s}\n", .{row.text});
    }
    if (doc.cursor == null and doc.head_seq == null and doc.help == null) return writer.flush();
    if (rows.len != 0) try writer.writeByte('\n');
    if (doc.cursor) |cursor| try writer.print("cursor: {d}\n", .{cursor});
    if (doc.head_seq) |head| try writer.print("head_seq: {d}\n", .{head});
    if (doc.help) |hints| return toonLine(writer, struct { help: []const []const u8 }{ .help = hints });
    return writer.flush();
}

/// `--unread` is the reader's own inbox, so it needs the reader's name.
fn unreadFilter(filter: agent.Board.ReadFilter, self_name: ?[]const u8) error{ UnreadWithoutReader, UnreadForAnother }!agent.Board.ReadFilter {
    if (!filter.unread) return filter;
    const me = self_name orelse return error.UnreadWithoutReader;
    if (filter.for_peer) |peer| if (!eql(u8, peer, me)) return error.UnreadForAnother;
    var own = filter;
    own.for_peer = me;
    return own;
}

fn unreadFilterMessage(err: error{ UnreadWithoutReader, UnreadForAnother }) []const u8 {
    return switch (err) {
        error.UnreadWithoutReader => "--unread needs to know whose unread messages to use",
        error.UnreadForAnother => "--unread is your own inbox, so --for must name you",
    };
}

/// Who is running a board command, as far as its arguments and environment say.
const Caller = struct {
    name: ?[]const u8,
    /// `--as` was written, which is always meant.
    explicit: bool,
    /// The session whose turn on this board is running this command.
    seat_session: ?[]const u8,
    /// Some harness session's environment was inherited, on whatever board.
    in_session: bool,
};

/// What a board command knows about its caller and the other seats.
const BoardScene = struct {
    fold: agent.Board.FoldResult,
    self_name: ?[]const u8,
    /// The caller's seat, when it holds one.
    seat: ?agent.Board.PeerSnapshot,
    /// The caller is that seat's own reader, so what it is shown whole it has
    /// seen. Anyone else looking at the same inbox only looks.
    reader: bool,
    /// The seat's turn is running now, so its preamble has delivered what it offered.
    running: bool,

    /// Records that the caller's seat has now had these messages. `whole` says
    /// every body was printed in full. The read has already succeeded, so a
    /// board that cannot be written, as in a read-only sandbox, is not an error.
    ///
    /// `joined_seq` is the seat that asked. The board checks it under its lock,
    /// so a seat that took the name meanwhile is never spoken for.
    fn markDelivered(self: BoardScene, io: Io, gpa: Allocator, arena: Allocator, board: agent.Board.Board, joined_seq: u64, records: []const agent.Board.BoardRecord, whole: bool) void {
        const seat = self.seat orelse return;
        if (!self.reader) return;
        var seqs: std.ArrayList(u64) = .empty;
        for (records) |record| {
            if (!seat.owes(record, false)) continue;
            if (!whole and record.body.message.text.len > default_board_preview_bytes) continue;
            seqs.append(arena, record.seq) catch return;
        }
        if (seqs.items.len == 0) return;
        board.markSeen(io, gpa, seat.name, joined_seq, seqs.items) catch {};
    }

    fn repliedMark(self: BoardScene, arena: Allocator, seq: u64) !?[]const u8 {
        const replies = try self.fold.replies(arena, seq);
        if (replies.len == 0) return null;
        // A reply from an earlier holder of this name is not the reader's.
        const since = if (self.seat) |seat| seat.joined_seq else 0;
        const mine: ?u64 = if (self.self_name) |me| for (replies) |reply| {
            if (reply.seq > since and eql(u8, reply.from, me)) break reply.seq;
        } else null else null;
        var out: Io.Writer.Allocating = .init(arena);
        try out.writer.print("{s}#{d}", .{ if (mine != null) "you " else "", mine orelse replies[0].seq });
        if (replies.len > 1) try out.writer.print(" +{d}", .{replies.len - 1});
        return try out.toOwnedSlice();
    }
};

fn boardScene(io: Io, arena: Allocator, gpa: Allocator, state: []const u8, board: agent.Board.Board, caller: Caller) !BoardScene {
    const fold = try board.foldPeers(io, arena, gpa);
    const seat = if (caller.name) |name| fold.seat(name) else null;
    const harness = if (seat) |held| held.harness else null;
    return .{
        .fold = fold,
        .self_name = caller.name,
        .seat = seat,
        .reader = seat != null and (caller.explicit or if (harness) |h|
            eql(u8, caller.seat_session orelse "", h.session_id)
        else
            // An interactive seat has no session. A name a harness turn passed down is not it.
            !caller.in_session),
        .running = if (harness) |h| (inspect.sessionStatus(io, gpa, state, h.session_id) catch null) == .running else false,
    };
}

/// For a message sent to a seated harness peer that is not working: the
/// command that gives it a turn, with its seat's access. A peer that cannot
/// write the board answers through the harness instead. Nothing when a runner
/// is on the board, since it wakes the peer itself.
const IdleHint = struct { text: []const u8, auto_answer: bool };
fn idlePeerNote(
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    state: []const u8,
    cli: []const u8,
    board: agent.Board.Board,
    fold: agent.Board.FoldResult,
    target: []const u8,
    from: []const u8,
) !?IdleHint {
    const peer = fold.seat(target) orelse return null;
    const harness = peer.harness orelse return null;
    if ((runner.probe(io, arena, board) catch null) != null) return null;
    const info = inspect.inspectSession(io, gpa, arena, state, harness.session_id) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    if (info.status != .idle) return null;
    // A seat that has never had a turn still has the access it was seated with.
    const access = peer.access orelse if (info.latest_turn) |turn| turn.access else return null;
    const answer = if (access == .@"read-only") try std.fmt.allocPrint(arena, " --post-answer={s}", .{from}) else "";
    return .{ .auto_answer = answer.len != 0, .text = try std.fmt.allocPrint(arena, "@{s} is idle and will not see this until its next turn. Wake it: {s} --board {s} --to {s} --access {t}{s}", .{
        target, cli, board.name, target, access, answer,
    }) };
}

fn buildBoardReadToon(
    arena: Allocator,
    board_name: []const u8,
    cli: []const u8,
    reader: ?[]const u8,
    filter: agent.Board.ReadFilter,
    result: agent.Board.ReadResult,
    full: bool,
) !BoardReadToon {
    if (result.records.len == 0) {
        if (!result.board_exists) {
            return .{
                .board = board_name,
                .note = try std.fmt.allocPrint(arena, "0 messages (board '{s}' does not exist yet)", .{board_name}),
                .messages = &.{},
                .cursor = result.cursor,
                .help = try arena.dupe([]const u8, &.{
                    try std.fmt.allocPrint(arena, "run `{s} board post --board {s} '<message>'` to start this board", .{ cli, board_name }),
                }),
            };
        }
        if (filter.seqs) |wanted| {
            return .{
                .board = board_name,
                .note = try std.fmt.allocPrint(arena, "0 messages (requested seqs not found on board '{s}')", .{board_name}),
                .messages = &.{},
                .missing_seqs = wanted,
                .cursor = result.cursor,
                .head_seq = result.head_seq,
            };
        }
        if (filter.limit != null and filter.limit.? == 0) {
            return .{
                .board = board_name,
                .note = "0 messages (limit 0)",
                .messages = &.{},
                .cursor = result.cursor,
                .head_seq = result.head_seq,
            };
        }
        if (filter.unread) {
            return .{
                .board = board_name,
                .note = try std.fmt.allocPrint(arena, "0 {s}unread messages for @{s}", .{
                    if (filter.from != null or filter.kind != null or filter.after != 0) "matching " else "", filter.for_peer.?,
                }),
                .messages = &.{},
                // The same reader and the same filter, so waiting delivers nothing the read left out.
                .help = try arena.dupe([]const u8, &.{
                    try std.fmt.allocPrint(arena, "run `{s} board wait --board {s}{s}{s} --timeout 5m` to block until one arrives", .{
                        cli, board_name, try formatFilterFlags(arena, filter.for_peer, filter, null, false), try formatAfterFlag(arena, filter.after),
                    }),
                }),
            };
        }
        if (filter.after > result.head_seq) {
            return .{
                .board = board_name,
                .note = try std.fmt.allocPrint(arena, "0 messages (cursor --after {d} is past board head {d})", .{ filter.after, result.head_seq }),
                .messages = &.{},
                .cursor = result.cursor,
                .head_seq = result.head_seq,
                .help = try arena.dupe([]const u8, &.{
                    try std.fmt.allocPrint(arena, "run `{s} board read --board {s}` from start or pass --after {d}", .{ cli, board_name, result.head_seq }),
                }),
            };
        }
        if (filter.after == result.head_seq and result.head_seq > 0) {
            return .{
                .board = board_name,
                .note = try std.fmt.allocPrint(arena, "0 new messages since seq {d}", .{filter.after}),
                .messages = &.{},
                .cursor = result.cursor,
                .head_seq = result.head_seq,
            };
        }
        if (filter.for_peer != null or filter.from != null or filter.kind != null) {
            return .{
                .board = board_name,
                .note = try std.fmt.allocPrint(arena, "0 matching messages on board '{s}'", .{board_name}),
                .messages = &.{},
                .cursor = result.cursor,
                .head_seq = result.head_seq,
            };
        }
        return .{
            .board = board_name,
            .note = try std.fmt.allocPrint(arena, "0 messages on board '{s}'", .{board_name}),
            .messages = &.{},
            .cursor = result.cursor,
        };
    }

    const rows = try arena.alloc(BoardMessageRow, result.records.len);
    var truncated_seqs: std.ArrayList(u64) = .empty;
    defer truncated_seqs.deinit(arena);
    for (rows, result.records) |*row, record| {
        const built = try buildBoardMessageRow(arena, board_name, cli, reader, record, full);
        row.* = built.row;
        if (built.truncated) try truncated_seqs.append(arena, record.seq);
    }

    var missing: ?[]const u64 = null;
    var showing: ?[]const u8 = null;
    var head_seq: ?u64 = null;
    var help_items: std.ArrayList([]const u8) = .empty;
    defer help_items.deinit(arena);

    if (filter.seqs) |wanted| {
        var missing_list: std.ArrayList(u64) = .empty;
        for (wanted) |seq| {
            const found = for (result.records) |r| {
                if (r.seq == seq) break true;
            } else false;
            if (!found) try missing_list.append(arena, seq);
        }
        if (missing_list.items.len > 0) missing = try missing_list.toOwnedSlice(arena);
    } else if (filter.last != null and result.total_matches > result.records.len) {
        showing = try std.fmt.allocPrint(arena, "last {d} of {d} matching (seqs {d}-{d})", .{
            result.records.len,
            result.total_matches,
            result.records[0].seq,
            result.records[result.records.len - 1].seq,
        });
        head_seq = result.head_seq;
    } else if (result.total_matches > result.records.len) {
        const remaining = result.total_matches - result.records.len;
        const noun = if (remaining == 1) "message" else "messages";
        const flags = try formatFilterFlags(arena, reader, filter, null, true);
        showing = try std.fmt.allocPrint(arena, "{d} of {d} matching ({d} more)", .{
            result.records.len, result.total_matches, remaining,
        });
        head_seq = result.head_seq;
        try help_items.append(arena, try std.fmt.allocPrint(arena, "run `{s} board read --board {s}{s} --after {d}` for remaining {d} {s}", .{
            cli, board_name, flags, result.cursor, remaining, noun,
        }));
    }

    if (truncated_seqs.items.len > 1) {
        const shown_n = @min(truncated_seqs.items.len, 5);
        var seq_buf: Io.Writer.Allocating = .init(arena);
        for (truncated_seqs.items[0..shown_n], 0..) |seq, idx| {
            try seq_buf.writer.print("{s}{d}", .{ if (idx == 0) "" else ",", seq });
        }
        try help_items.append(arena, try std.fmt.allocPrint(arena, "run `{s} board read --board {s}{s} --seqs {s}` (or add --full) to see all {d} complete message bodies", .{
            cli, board_name, try formatFilterFlags(arena, reader, .{}, null, false), seq_buf.written(), truncated_seqs.items.len,
        }));
    }

    return .{
        .board = board_name,
        .messages = rows,
        .missing_seqs = missing,
        .showing = showing,
        .cursor = result.cursor,
        .head_seq = head_seq,
        .help = if (help_items.items.len > 0) try help_items.toOwnedSlice(arena) else null,
    };
}

fn buildBoardMessageRow(
    arena: Allocator,
    board_name: []const u8,
    cli: []const u8,
    reader: ?[]const u8,
    record: agent.Board.BoardRecord,
    full: bool,
) !struct { row: BoardMessageRow, truncated: bool } {
    switch (record.body) {
        .message => |m| {
            const truncated = !full and m.text.len > default_board_preview_bytes;
            var out: Io.Writer.Allocating = .init(arena);
            if (truncated) {
                try out.writer.print("{s}... (truncated, {d} bytes; run: {s} board read --board {s}{s} --seqs {d})", .{
                    agent.Board.truncateUtf8Prefix(m.text, default_board_preview_bytes),
                    m.text.len,
                    cli,
                    board_name,
                    try formatFilterFlags(arena, reader, .{}, null, false),
                    record.seq,
                });
            } else {
                try out.writer.writeAll(m.text);
            }
            if (m.truncated == true) {
                if (m.session_id) |id|
                    try out.writer.print(" [answer truncated at 16 KiB; full answer: {s} status {s}]", .{ cli, id })
                else
                    try out.writer.writeAll(" [answer truncated at 16 KiB]");
            }
            return .{
                .row = .{
                    .seq = record.seq,
                    .from = record.from,
                    .to = if (m.share == true) "shared history" else m.to orelse "all",
                    .kind = @tagName(m.kind),
                    .reply_to = m.reply_to,
                    .text = try out.toOwnedSlice(),
                },
                .truncated = truncated,
            };
        },
        .joined => |j| return .{
            .row = .{
                .seq = record.seq,
                .from = record.from,
                .to = null,
                .kind = "joined",
                .reply_to = null,
                .text = if (j.session_id) |id|
                    try std.fmt.allocPrint(arena, "{s}/{s}, {s}", .{ j.provider orelse "unknown", j.model orelse "default", id })
                else
                    try std.fmt.allocPrint(arena, "interactive{s}{s}", .{ if (j.role != null) ", " else "", j.role orelse "" }),
            },
            .truncated = false,
        },
        .turn_started => |t| return .{
            .row = .{
                .seq = record.seq,
                .from = record.from,
                .to = null,
                .kind = "turn_started",
                .reply_to = null,
                .text = if (t.trigger) |seq| try std.fmt.allocPrint(arena, "{s} triggered by #{d}", .{ t.run_id, seq }) else t.run_id,
            },
            .truncated = false,
        },
        .turn_finished => |t| return .{
            .row = .{
                .seq = record.seq,
                .from = record.from,
                .to = null,
                .kind = "turn_finished",
                .reply_to = null,
                .text = try std.fmt.allocPrint(arena, "{s} ({t})", .{ t.run_id, t.outcome }),
            },
            .truncated = false,
        },
        .left => |l| return .{
            .row = .{
                .seq = record.seq,
                .from = record.from,
                .to = null,
                .kind = "left",
                .reply_to = null,
                .text = l.reason orelse "",
            },
            .truncated = false,
        },
        .claimed => |c| return .{
            .row = .{
                .seq = record.seq,
                .from = record.from,
                .to = null,
                .kind = "claimed",
                .reply_to = null,
                .text = try std.mem.join(arena, ", ", c.paths),
            },
            .truncated = false,
        },
        .unclaimed => |u| return .{
            .row = .{
                .seq = record.seq,
                .from = record.from,
                .to = null,
                .kind = "unclaimed",
                .reply_to = null,
                .text = if (u.paths.len == 0) "all" else try std.mem.join(arena, ", ", u.paths),
            },
            .truncated = false,
        },
        .closed, .reopened => return .{ .row = .{ .seq = record.seq, .from = record.from, .to = null, .kind = @tagName(record.body), .reply_to = null, .text = "" }, .truncated = false },
        .seen => |seen| {
            var out: Io.Writer.Allocating = .init(arena);
            // No read returns a receipt; this keeps the switch total.
            if (seen.through) |through| try out.writer.print("through {d}", .{through});
            for (seen.seqs orelse &.{}) |seq| try out.writer.print("{s}#{d}", .{ if (out.written().len == 0) "" else " ", seq });
            return .{
                .row = .{ .seq = record.seq, .from = record.from, .to = null, .kind = "seen", .reply_to = null, .text = try out.toOwnedSlice() },
                .truncated = false,
            };
        },
    }
}

/// `interrupted` is a turn that was stopped, or whose process is gone.
/// `interactive` is a seat no harness session backs.
const PeerState = enum { running, idle, interrupted, interactive, closed, left };

const PeerStatus = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    name: []const u8,
    state: PeerState,
    /// Absent, with `provider`, for an interactive seat.
    session_id: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    role: ?[]const u8 = null,
    access: ?agent.Access = null,
    /// Messages for this peer that it has yet to see.
    unread: usize = 0,
    /// One below the peer's first unread message.
    committed_through: u64,
    active_run_id: ?[]const u8 = null,
    /// When the running turn started.
    turn_started_ms: ?i64 = null,
    /// When its provider last reported anything.
    last_event_ms: ?i64 = null,
    /// What it was last seen doing.
    doing: ?[]const u8 = null,
    last_outcome: ?agent.Board.TurnOutcome = null,
    last_activity_ms: i64,
    left_reason: ?[]const u8 = null,
    worktree: ?PeerWorktree = null,
};

/// A seated peer's worktree as Git reports it now.
const PeerWorktree = struct {
    path: []const u8,
    branch: []const u8,
    base: []const u8,
    origin: []const u8,
    repo: []const u8,
    /// `checkout` when Git reads the path as this peer's worktree.
    presence: enum { gone, checkout, unreadable },
    /// The branch HEAD is on. Empty when detached.
    head: []const u8,
    /// Changed and untracked paths.
    dirty: usize,
    /// Commits the origin checkout does not have. Null when Git cannot say.
    ahead: ?usize,
};

const BoardStatus = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    board: []const u8,
    head_seq: u64,
    archived: ?bool = null,
    /// Present while `agent board run` holds the board.
    runner: ?runner.Info = null,
    now_ms: i64,
    peers: []const PeerStatus,
    claims: []const agent.Board.Claim = &.{},
};

/// `session` is how the peer's session stands, by its checkpoint and its turn
/// lock. Null when the session cannot be read.
fn derivePeerState(peer: agent.Board.PeerSnapshot, session: ?inspect.Status) PeerState {
    if (!peer.active) return .left;
    if (peer.harness == null) return .interactive;
    return switch (session orelse return .closed) {
        .running => .running,
        .idle => .idle,
        .interrupted => .interrupted,
        .closed => .closed,
    };
}

const PeerPostMeta = struct {
    last_post_seq: ?u64 = null,
    last_post_preview: ?[]const u8 = null,
};

const PosterSummary = struct {
    name: []const u8,
    last_post_seq: u64,
    last_post_preview: []const u8,
};

const BoardStatusView = struct {
    wire: BoardStatus,
    board_exists: bool,
    message_count: usize,
    peer_posts: []const PeerPostMeta,
    unseated_posters: []const PosterSummary,
};

/// Never waits for a session's lock, so a running turn does not block it.
fn boardStatus(io: Io, arena: Allocator, gpa: Allocator, state: []const u8, board: agent.Board.Board) !BoardStatusView {
    const fold = try board.foldPeers(io, arena, gpa);
    const peers = try arena.alloc(PeerStatus, fold.peers.len);
    const peer_posts = try arena.alloc(PeerPostMeta, fold.peers.len);
    for (peers, peer_posts, fold.peers) |*status, *post_meta, peer| {
        const info: ?inspect.SessionInspection = if (peer.harness) |harness| inspect.inspectSession(io, gpa, arena, state, harness.session_id) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        } else null;
        const peer_state = derivePeerState(peer, if (info) |i| i.status else null);
        const progress = if (peer_state == .running) info.?.progress else null;
        const unread = if (peer.active) try fold.unread(arena, peer, false) else &.{};
        status.* = .{
            .name = peer.name,
            .state = peer_state,
            .session_id = if (peer.harness) |harness| harness.session_id else null,
            .provider = if (peer.harness) |harness| harness.provider else null,
            .model = if (peer.harness) |harness| harness.model else null,
            .role = peer.role,
            .access = peer.access,
            .unread = unread.len,
            .committed_through = if (unread.len > 0) unread[0].seq - 1 else fold.head_seq,
            .active_run_id = peer.active_run_id,
            .turn_started_ms = if (peer_state == .running) peer.active_started_ms else null,
            .last_event_ms = if (progress) |p| p.last_event_ms else null,
            .doing = if (progress) |p| p.doing else null,
            .last_outcome = peer.last_outcome,
            .last_activity_ms = peer.last_activity_ms,
            .left_reason = peer.left_reason,
            .worktree = if (peer.active) if (peer.worktree) |owned| view: {
                const now = try agent.seat_worktree.inspect(io, arena, owned);
                break :view .{
                    .path = owned.path,
                    .branch = owned.branch,
                    .base = owned.base,
                    .origin = owned.origin,
                    .repo = owned.repo,
                    .presence = switch (now.presence) {
                        .gone => .gone,
                        .checkout => .checkout,
                        .unreadable => .unreadable,
                    },
                    .head = now.head,
                    .dirty = now.dirty,
                    .ahead = now.ahead,
                };
            } else null else null,
        };
        post_meta.* = .{
            .last_post_seq = peer.last_post_seq,
            .last_post_preview = if (peer.last_post_text) |txt| try formatInlinePreview(arena, txt, 60) else null,
        };
    }
    const posters = try arena.alloc(PosterSummary, fold.unseated_posters.len);
    for (posters, fold.unseated_posters) |*out_poster, p| {
        out_poster.* = .{
            .name = p.name,
            .last_post_seq = p.last_post_seq,
            .last_post_preview = try formatInlinePreview(arena, p.last_post_text, 60),
        };
    }
    return .{
        .wire = .{
            .board = board.name,
            .head_seq = fold.head_seq,
            .archived = if (fold.archived) true else null,
            .runner = runner.probe(io, arena, board) catch null,
            .now_ms = store.now(io),
            .peers = peers,
            .claims = fold.claims,
        },
        .board_exists = fold.board_exists,
        .message_count = fold.messages.len,
        .peer_posts = peer_posts,
        .unseated_posters = posters,
    };
}

fn buildBoardStatusToon(comptime ClaimRow: type, arena: Allocator, view: BoardStatusView, cli: []const u8) !BoardStatusToonOf(ClaimRow) {
    const status = view.wire;
    if (!view.board_exists) {
        return .{
            .board = status.board,
            .exists = false,
            .help = try std.fmt.allocPrint(arena, "run `{s} board post --board {s} '<message>'` to create it", .{ cli, status.board }),
        };
    }
    var active: usize = 0;
    for (status.peers) |peer| {
        if (peer.state != .left and peer.state != .closed) active += 1;
    }
    const peer_rows: ?[]const BoardStatusPeerRow = if (status.peers.len > 0) blk: {
        const rows = try arena.alloc(BoardStatusPeerRow, status.peers.len);
        for (rows, status.peers, view.peer_posts) |*row, peer, post_meta| {
            row.* = .{
                .name = peer.name,
                .state = peer.state,
                .provider = peer.provider,
                .model = peer.model,
                .role = peer.role,
                .unread = peer.unread,
                .activity = try peerActivity(arena, peer, status.now_ms),
                .last_post = if (post_meta.last_post_seq) |seq|
                    try std.fmt.allocPrint(arena, "#{d} {s}", .{ seq, post_meta.last_post_preview orelse "" })
                else
                    null,
            };
        }
        break :blk rows;
    } else null;
    var worktree_rows: std.ArrayList(BoardWorktreeRow) = .empty;
    for (status.peers) |peer| {
        const owned = peer.worktree orelse continue;
        try worktree_rows.append(arena, .{
            .peer = peer.name,
            .branch = owned.branch,
            .path = if (owned.presence != .checkout)
                try std.fmt.allocPrint(arena, "{s} ({t})", .{ owned.path, owned.presence })
            else if (owned.ahead == null)
                try std.fmt.allocPrint(arena, "{s} (cannot compare with {s})", .{ owned.path, owned.origin })
            else
                owned.path,
            .ahead = owned.ahead orelse 0,
            .dirty = owned.dirty,
        });
    }
    var claim_rows: std.ArrayList(ClaimRow) = .empty;
    for (status.claims) |claim| {
        try claim_rows.append(arena, if (@hasField(ClaimRow, "repo"))
            .{ .who = claim.holder, .path = claim.path, .repo = claim.repo orelse "none" }
        else
            .{ .who = claim.holder, .path = claim.path });
    }
    const poster_rows: ?[]const BoardPosterRow = if (view.unseated_posters.len > 0) blk: {
        const rows = try arena.alloc(BoardPosterRow, view.unseated_posters.len);
        for (rows, view.unseated_posters) |*row, poster| {
            row.* = .{
                .name = poster.name,
                .last_seq = poster.last_post_seq,
                .preview = poster.last_post_preview,
            };
        }
        break :blk rows;
    } else null;
    return .{
        .board = status.board,
        .head_seq = status.head_seq,
        .archived = status.archived,
        .messages = view.message_count,
        .active_peers = active,
        .runner = if (status.runner) |r|
            try std.fmt.allocPrint(arena, "{s} (pid {d}, max-turns {d})", .{ if (r.paused) "paused" else "active", r.pid, r.max_turns })
        else
            "none",
        .peers = peer_rows,
        .worktrees = if (worktree_rows.items.len > 0) worktree_rows.items else null,
        .claims = if (claim_rows.items.len > 0) claim_rows.items else null,
        .posters = poster_rows,
        .note = if (peer_rows == null and poster_rows == null and status.claims.len == 0)
            try std.fmt.allocPrint(arena, "0 peers on board '{s}'", .{status.board})
        else
            null,
        .help = if (status.archived == true) try std.fmt.allocPrint(arena, "{s} board reopen --board {s}", .{ cli, status.board }) else if (worktree_rows.items.len > 0)
            try std.fmt.allocPrint(arena, "merge a peer's work from the checkout it was seated in with `git merge <branch>`, then run `{s} board leave --board {s} --as <peer> --close` to remove its worktree and branch", .{ cli, status.board })
        else
            null,
    };
}

/// `3m12s` for a running turn.
fn elapsed(arena: Allocator, ms: i64) ![]const u8 {
    const text = try ago(arena, ms);
    return text[0 .. text.len - " ago".len];
}

/// How long a running peer's turn has run, and its last step. Null otherwise.
fn peerActivity(arena: Allocator, peer: PeerStatus, now_ms: i64) !?[]const u8 {
    if (peer.state != .running) return null;
    var out: Io.Writer.Allocating = .init(arena);
    if (peer.turn_started_ms) |started| try out.writer.print("{s}", .{try elapsed(arena, now_ms - started)});
    if (peer.last_event_ms) |at| {
        try out.writer.print("{s}{s}", .{ if (out.written().len == 0) "" else ", ", try ago(arena, now_ms - at) });
        if (peer.doing) |doing| try out.writer.print(": {s}", .{try formatInlinePreview(arena, doing, 70)});
    }
    return if (out.written().len == 0) null else try out.toOwnedSlice();
}

/// One line on every active peer, such as
/// `author(running 3m12s, 8s ago: running Bash: zig build), verifier(idle)`.
fn peerLine(arena: Allocator, status: BoardStatus) ![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    for (status.peers) |peer| {
        if (peer.state == .left) continue;
        try out.writer.print("{s}{s}({t}", .{ if (out.written().len == 0) "" else ", ", peer.name, peer.state });
        if (try peerActivity(arena, peer, status.now_ms)) |activity| try out.writer.print(" {s}", .{activity});
        try out.writer.writeByte(')');
    }
    return out.toOwnedSlice();
}

/// After a read or a wait: who is working, so that no second command is needed to tell.
fn writePeerLine(io: Io, arena: Allocator, gpa: Allocator, writer: *Io.Writer, state: []const u8, board: agent.Board.Board) void {
    const view = boardStatus(io, arena, gpa, state, board) catch return;
    const line = peerLine(arena, view.wire) catch return;
    if (line.len == 0) return;
    writer.print("peers: {s}\n", .{line}) catch return;
    writer.flush() catch {};
}

fn stopRunner(init: std.process.Init, board: agent.Board.Board, diagnostic: *?[]const u8) !?i64 {
    const io = init.io;
    const arena = init.arena.allocator();
    const info = try runner.probe(io, arena, board) orelse return null;
    std.posix.kill(@intCast(info.pid), .TERM) catch {};
    var tries: usize = 0;
    while (tries < 200 and (try runner.probe(io, arena, board)) != null) : (tries += 1) try io.sleep(.fromMilliseconds(50), .awake);
    if (tries == 200) return fail(arena, diagnostic, error.RunnerActive, "The runner on board {s} (pid {d}) did not stop.", .{ board.name, info.pid });
    return info.pid;
}

fn boardRun(init: std.process.Init, output: *Output, cmd: BoardCommand, state: []const u8, board: agent.Board.Board, json: bool, writer: *Io.Writer, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    output.peer = agent.Board.runner_name;
    const io = init.io;
    const executable: []const u8 = std.process.executablePathAlloc(io, arena) catch "agent";
    if (!cmd.stop and (try board.foldPeers(io, arena, init.gpa)).archived) return error.BoardClosed;
    if (cmd.stop) {
        const pid = try stopRunner(init, board, diagnostic) orelse {
            try dispatch.writeReceipt(writer, json, .{ .peer = agent.Board.runner_name, .state = .idle, .detail = "no runner on this board" });
            return;
        };
        return dispatch.writeReceipt(writer, json, .{ .peer = agent.Board.runner_name, .state = .idle, .detail = "stopped", .pid = pid });
    }
    const max_turns = try std.fmt.allocPrint(arena, "{d}", .{cmd.max_turns orelse 30});
    if (cmd.detach) {
        const argv = [_][]const u8{ executable, "board", "run", "--board", board.name, "--state-dir", state, "--max-turns", max_turns };
        const admission = dispatch.launch(io, arena, init.gpa, init.environ_map, &argv, try std.fs.path.join(arena, &.{ state, "zig/admissions" })) catch |err| switch (err) {
            error.NoAdmission => return fail(arena, diagnostic, err, "The runner ended before it reported. Run agent board run --board {s} without --detach to see why.", .{board.name}),
            else => return err,
        };
        try dispatch.writeReceipt(writer, json, admission);
        if (admission.state == .failed) {
            output.reported = true;
            return error.BoardUsage;
        }
        std.process.exit(0);
    }
    var signals: Signals = .{};
    try signals.install();
    defer signals.restore();
    var active = runner.start(io, init.gpa, .{
        .board = board,
        .state = state,
        .executable = executable,
        .environ_map = init.environ_map,
        .max_turns = cmd.max_turns orelse 30,
        .cancel = &signals.cancel,
        .echo = if (output.admission == null) writer else null,
    }) catch |err| switch (err) {
        error.RunnerActive => {
            const info = runner.probe(io, arena, board) catch null;
            return fail(arena, diagnostic, err, "Board {s} already has a runner (pid {d}). Stop it with: agent board run --board {s} --stop", .{ board.name, if (info) |i| i.pid else 0, board.name });
        },
        else => return err,
    };
    defer active.deinit();
    output.admit(.{ .peer = agent.Board.runner_name, .state = .running, .pid = active.runner.info.pid, .detail = try std.fmt.allocPrint(arena, "waking peers on board {s}, max-turns {s}", .{ board.name, max_turns }) });
    try active.loop();
}

fn formatStatus(arena: Allocator, writer: *Io.Writer, view: BoardStatusView, cli: []const u8) !void {
    if (claimsSpanRepos(view.wire.claims)) return toonLine(writer, try buildBoardStatusToon(BoardRepoClaimRow, arena, view, cli));
    return toonLine(writer, try buildBoardStatusToon(BoardClaimRow, arena, view, cli));
}

/// The named peer that a turn runs as.
const Seat = struct {
    io: Io,
    gpa: Allocator,
    board: agent.Board.Board,
    name: []const u8,
    /// The active peer's session. Null when this turn has to join.
    session_id: ?[]const u8,
    /// This turn joined, and its session has yet to prove usable.
    joined: bool = false,
    /// The seat's own Git worktree, when it has one.
    worktree: ?agent.Board.Worktree = null,
    /// This turn created `worktree`, and nothing depends on it yet.
    created: bool = false,
    /// ` --state-dir DIR` when the caller named one, for commands it is told to run.
    state_flag: []const u8 = "",
    /// What the seat was given when it joined. A turn that names neither keeps them.
    access: ?agent.Access = null,
    role: ?[]const u8 = null,

    fn find(init: std.process.Init, state: []const u8, name: []const u8, opts: Options, diagnostic: *?[]const u8) !Seat {
        const arena = init.arena.allocator();
        const board = try openBoard(init, state, opts.board, diagnostic);
        const fold = try board.foldPeers(init.io, arena, init.gpa);
        if (fold.archived) return fail(arena, diagnostic, error.BoardClosed, "Board is closed. Run agent board reopen --board {s}", .{board.name});
        var seat: Seat = .{ .io = init.io, .gpa = init.gpa, .board = board, .name = name, .session_id = null, .state_flag = try formatStateDirFlag(arena, opts.state_dir) };
        var active: Io.Writer.Allocating = .init(arena);
        for (fold.peers) |peer| {
            if (!peer.active) continue;
            if (eql(u8, peer.name, name)) {
                const harness = peer.harness orelse
                    return fail(arena, diagnostic, error.InteractiveSeat, "@{s} on board {s} is an interactive seat, which the harness cannot run. Reach it with agent board post --board {s} --to {s} 'MESSAGE'.", .{ name, board.name, board.name, name });
                seat.session_id = harness.session_id;
                seat.worktree = peer.worktree;
                seat.access = peer.access;
                seat.role = peer.role;
                return seat;
            }
            try active.writer.print("{s}@{s}", .{ if (active.written().len == 0) "" else ", ", peer.name });
        }
        if (opts.to == null) return seat;
        return fail(arena, diagnostic, error.PeerNotFound, "No active peer @{s} on board {s}. Active peers: {s}. Use --as {s} to join as a new peer.", .{
            name, board.name, if (active.written().len == 0) "none" else active.written(), name,
        });
    }

    fn join(self: *Seat, arena: Allocator, owner: *store.Owner, role: ?[]const u8, access: agent.Access, diagnostic: *?[]const u8) !void {
        // Peers can look the session up as soon as the board names it.
        try owner.checkpoint();
        const selection = owner.session.selection;
        // A board that a worktree peer opens belongs to the checkout the peer
        // was seated from, where its coordinator looks for it.
        const origin: agent.worktree.Identity = if (self.worktree) |owned| .{ .root = owned.origin, .repo = owned.repo } else owner.session.scope;
        _ = self.board.withCreationScope(origin).join(self.io, self.gpa, self.name, .{
            .session_id = owner.session.id,
            .provider = @tagName(selection.provider),
            .model = selection.model,
            .workdir = selection.workdir,
            .role = role,
            .worktree = self.worktree,
            .access = access,
        }) catch |err| {
            if (err == error.PeerAlreadyJoined)
                return fail(arena, diagnostic, err, "Another process just joined board {s} as @{s}. Retry with --board {s} --to {s} to continue its session, or choose another --as name.", .{ self.board.name, self.name, self.board.name, self.name });
            return fail(arena, diagnostic, err, "Cannot join board {s} as @{s} ({s}).", .{ self.board.name, self.name, @errorName(err) });
        };
        self.joined = true;
    }

    /// Frees the name when the turn that took it left nothing to continue.
    fn abandon(self: *Seat) void {
        if (self.created) {
            self.created = false;
            var scratch: std.heap.ArenaAllocator = .init(self.gpa);
            defer scratch.deinit();
            _ = agent.seat_worktree.remove(self.io, scratch.allocator(), self.worktree.?) catch {};
        }
        if (!self.joined) return;
        self.joined = false;
        _ = self.board.leave(self.io, self.gpa, self.name, "unbound_launch_failure") catch {};
    }

    /// The seat has something to continue, so it and its worktree stay.
    fn keep(self: *Seat) void {
        self.joined = false;
        self.created = false;
    }

    /// Gives a new seat its own worktree, cut from the commit `dir` has
    /// checked out. Returns the peer's working directory inside it.
    fn isolate(self: *Seat, arena: Allocator, state: []const u8, dir: []const u8, diagnostic: *?[]const u8) ![]const u8 {
        const io = self.io;
        const source = canonicalDir(io, arena, dir) catch |err|
            return fail(arena, diagnostic, err, "Cannot open working directory '{f}' ({s}).", .{ escaped(dir, .lower), @errorName(err) });
        const checkout = try agent.worktree.resolve(io, arena, source);
        const repo = checkout.repo orelse
            return fail(arena, diagnostic, error.NotAGitCheckout, "--worktree needs a Git checkout, and '{f}' is not inside one.", .{escaped(source, .lower)});
        const found = agent.seat_worktree.head(io, arena, source) catch |err| switch (err) {
            error.GitNotFound => return fail(arena, diagnostic, error.NotAGitCheckout, "--worktree needs the git command, and it is not on PATH.", .{}),
            else => return err,
        };
        const base = found orelse
            return fail(arena, diagnostic, error.NotAGitCheckout, "--worktree branches from the current commit, and this repository has none yet.", .{});
        const parent = try std.fs.path.join(arena, &.{ state, "zig/boards", self.board.name, "worktrees" });
        try Io.Dir.cwd().createDirPath(io, parent);
        const owned: agent.Board.Worktree = .{
            .path = try std.fs.path.join(arena, &.{ parent, self.name }),
            .branch = try std.fmt.allocPrint(arena, "board/{s}/{s}", .{ self.board.name, self.name }),
            .base = base,
            .origin = checkout.root,
            .repo = repo,
        };
        if (try agent.seat_worktree.create(io, arena, owned)) |refusal|
            return fail(arena, diagnostic, error.WorktreeUnavailable, "Git could not create a worktree for @{s} on branch {s}: {s}. If an earlier peer of that name left work there, merge or delete that branch, or choose another --as name.", .{ self.name, owned.branch, refusal.message });
        self.worktree = owned;
        self.created = true;
        // The peer starts where the caller stands, in its own copy.
        return std.fs.path.join(arena, &.{ owned.path, source[checkout.root.len..] });
    }

    /// The error for a seat whose session can no longer take a turn.
    fn unusable(self: Seat, arena: Allocator, err: anyerror, what: []const u8, diagnostic: *?[]const u8) anyerror {
        return fail(arena, diagnostic, err, "The session of @{s} on board {s} is {s} ({s}). Run agent board leave{s} --board {s} --as {s}{s}, then use --as {s} to start a new one.", .{
            self.name, self.board.name, what, self.session_id.?, self.state_flag, self.board.name, self.name, if (self.worktree != null) " --close" else "", self.name,
        });
    }

    fn postAnswer(self: Seat, arena: Allocator, output: *Output, target: agent.Board.PostAnswer, answer: []const u8, session_id: []const u8, parent: ?u64) ?u64 {
        const text = agent.Board.truncateUtf8Prefix(answer, 16 * 1024);
        return self.board.post(self.io, self.gpa, self.name, .{
            .to = switch (target) {
                .broadcast => null,
                .peer => |peer| peer,
            },
            .kind = .done,
            .reply_to = parent,
            .text = text,
            .truncated = if (text.len < answer.len) true else null,
            .session_id = session_id,
        }) catch |err| {
            self.warn(arena, output, "post the answer to", err);
            return null;
        };
    }

    fn finish(self: Seat, arena: Allocator, output: *Output, info: agent.Board.TurnFinished) void {
        _ = self.board.recordTurnFinished(self.io, self.gpa, self.name, info) catch |err|
            self.warn(arena, output, "record the end of the turn on", err);
    }

    /// The turn is over, so a board failure must not hide its result.
    fn warn(self: Seat, arena: Allocator, output: *Output, what: []const u8, err: anyerror) void {
        const message = std.fmt.allocPrint(arena, "Could not {s} board {s} ({s}). agent status shows the outcome of the turn.", .{ what, self.board.name, @errorName(err) }) catch return;
        output.warn(arena, message);
    }
};

/// How a failed turn ended. A run stays pending when the provider may have
/// acted on it, and a saved answer whose checkpoint failed is just as uncertain.
fn turnOutcome(err: anyerror, attempt: store.Attempt) agent.Board.TurnOutcome {
    if (attempt.owner.session.pending != null or attempt.answered) return .unknown;
    return switch (err) {
        error.CodexFailed,
        error.AppServerFailed,
        error.ClaudeFailed,
        error.AgyFailed,
        error.PiFailed,
        error.MissingStructuredOutput,
        error.MissingAnswer,
        error.TurnInterrupted,
        error.TurnTimedOut,
        error.UnsupportedToolFilter,
        => .refused,
        else => .not_started,
    };
}

fn writeAtomic(io: Io, dir: Io.Dir, path: []const u8, permissions: Io.File.Permissions, bytes: []const u8) !void {
    var file = try dir.createFileAtomic(io, path, .{ .replace = true, .permissions = permissions });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.file.sync(io);
    try file.replace(io);
}

/// Resolve the destination before spending a turn on its contents.
fn resultPath(io: Io, arena: Allocator, path: []const u8, diagnostic: *?[]const u8) ![]const u8 {
    if (path.len == 0 or std.fs.path.isSep(path[path.len - 1]))
        return fail(arena, diagnostic, error.InvalidResultFile, "--result-file needs a file path, not '{f}'.", .{escaped(path, .lower)});
    const parent = std.fs.path.dirname(path) orelse ".";
    const dir = canonicalDir(io, arena, parent) catch |err|
        return fail(arena, diagnostic, err, "Cannot open the --result-file directory '{f}' ({s}).", .{ escaped(parent, .lower), @errorName(err) });
    const resolved = try std.fs.path.join(arena, &.{ dir, std.fs.path.basename(path) });
    if (canonicalDir(io, arena, resolved)) |_| {
        return fail(arena, diagnostic, error.InvalidResultFile, "--result-file '{f}' is a directory. Name a file.", .{escaped(path, .lower)});
    } else |_| return resolved;
}

fn readStdin(io: Io, arena: Allocator) ![]const u8 {
    var buf: [4096]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &buf);
    return input.interface.allocRemaining(arena, .unlimited);
}

fn readPrompt(io: Io, arena: Allocator, opts: Options, diagnostic: *?[]const u8) ![]const u8 {
    const prompt = switch (opts.prompt.?) {
        .text => |text| text,
        .stdin => try readStdin(io, arena),
        .file => |path| Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch |err|
            return fail(arena, diagnostic, err, "Cannot read --prompt-file '{f}' ({s}).", .{ escaped(path, .lower), @errorName(err) }),
    };
    if (std.mem.trim(u8, prompt, &std.ascii.whitespace).len == 0) return error.MissingPrompt;
    if (!std.unicode.utf8ValidateSlice(prompt))
        return fail(arena, diagnostic, error.InvalidPrompt, "The prompt is not valid UTF-8 text.", .{});
    return prompt;
}

test "readPrompt rejects empty and whitespace-only prompts" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var diagnostic: ?[]const u8 = null;
    for ([_][]const u8{ "", "   ", "\t\r\n  " }) |blank| {
        try testing.expectError(error.MissingPrompt, readPrompt(testing.io, arena, .{ .prompt = .{ .text = blank } }, &diagnostic));
    }
    try testing.expectEqualStrings(" hi ", try readPrompt(testing.io, arena, .{ .prompt = .{ .text = " hi " } }, &diagnostic));
}

const Schema = union(enum) {
    inline_json: []const u8,
    /// Absolute, because providers run in the session's working directory.
    path: []const u8,

    fn load(io: Io, arena: Allocator, value: []const u8, diagnostic: *?[]const u8) !Schema {
        const text = std.mem.trimStart(u8, value, " \t\r\n");
        if (std.mem.startsWith(u8, text, "{")) {
            if (!try validateJson(arena, text))
                return fail(arena, diagnostic, error.InvalidSchema, "The inline --output-schema is not valid JSON. Check its quoting.", .{});
            return .{ .inline_json = text };
        }
        const bytes = Io.Dir.cwd().readFileAlloc(io, value, arena, .unlimited) catch |err|
            return fail(arena, diagnostic, err, "Cannot read --output-schema file '{f}' ({s}). Inline JSON must start with {{.", .{ escaped(value, .lower), @errorName(err) });
        if (!try validateJson(arena, bytes))
            return fail(arena, diagnostic, error.InvalidSchema, "The --output-schema file '{f}' is not valid JSON.", .{escaped(value, .lower)});
        return .{ .path = try Io.Dir.cwd().realPathFileAlloc(io, value, arena) };
    }
};

fn saveSchema(io: Io, arena: Allocator, dir: Io.Dir, json: []const u8) ![]const u8 {
    try writeAtomic(io, dir, "schema.json", .fromMode(0o600), json);
    return dir.realPathFileAlloc(io, "schema.json", arena);
}

/// Steers or interrupts another process's turn. It reads the session without
/// its lock, which that process holds.
fn control(init: std.process.Init, output: *Output, opts: Options, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const state = try stateRoot(init, opts.state_dir);
    const id = if (opts.saved) |saved| saved.id else (try Seat.find(init, state, opts.to.?, opts, diagnostic)).session_id.?;
    const snapshot = store.readSessionSnapshot(io, init.gpa, arena, state, id) catch |err| switch (err) {
        error.FileNotFound => return fail(arena, diagnostic, err, "Cannot find session {s} under '{f}'. Run agent sessions, and check --state-dir.", .{ id, escaped(state, .lower) }),
        error.InvalidSessionId => return fail(arena, diagnostic, err, "Invalid session ID '{f}'. Use the session_... ID printed by agent.", .{escaped(id, .lower)}),
        else => return err,
    };
    const session_dir = try std.fs.path.join(arena, &.{ state, "zig/sessions", id });
    const action: agent.control.ControlAction = if (opts.steer)
        .{ .steer = .{ .text = try readPrompt(io, arena, opts, diagnostic) } }
    else
        .{ .interrupt = .{} };
    const receipt = try agent.control.send(io, init.gpa, arena, session_dir, if (snapshot.pending) |pending| pending.run_id else null, action);

    // An interrupt that may have landed is settled by watching the turn end.
    if (opts.interrupt and (receipt.status == .interrupted or receipt.status == .uncertain))
        return stopped(init, output, opts, state, id, session_dir, diagnostic);
    switch (receipt.status) {
        .steered, .interrupted => {},
        .idle, .unsupported, .uncertain => |status| {
            diagnostic.* = receipt.detail;
            output.receipt = status;
            return if (status == .idle) error.SessionIdle else error.ControlFailed;
        },
    }
    const writer = output.stdout;
    if (opts.json) return store.line(writer, receipt);
    if (receipt.detail) |detail|
        try writer.print("{t}: {s}\n", .{ receipt.status, detail })
    else
        try writer.print("{t}\n", .{receipt.status});
    try writer.flush();
}

/// Long enough for a provider to be terminated after its grace period, and for
/// the turn's process to record how the turn ended.
const stop_wait: Io.Duration = .fromSeconds(20);

/// Reports an interrupt once the turn has ended, with the session's next
/// command. The turn's process holds `owner.lock` until it has saved the outcome.
fn stopped(init: std.process.Init, output: *Output, opts: Options, state: []const u8, id: []const u8, session_dir: []const u8, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const lock = try Io.Dir.cwd().openFile(io, try std.fs.path.join(arena, &.{ session_dir, "owner.lock" }), .{});
    defer lock.close(io);
    const end: Io.Clock.Timestamp = .fromNow(io, .{ .clock = .awake, .raw = stop_wait });
    while (!try lock.tryLock(io, .shared)) {
        if (end.untilNow(io).raw.nanoseconds >= 0) {
            output.receipt = .uncertain;
            return fail(arena, diagnostic, error.ControlFailed, "The turn was told to stop and is still running after {d}s. Check it with agent status {s}", .{ stop_wait.toSeconds(), id });
        }
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    const info = try inspect.inspectSession(io, init.gpa, arena, state, id);
    const session = info.session;
    const continues = session.state == .open and session.native_bound and session.pending == null;
    const access: agent.Access = if (info.latest_turn) |latest| latest.access else .full;
    const next = if (continues)
        try resumeLine(init, state, try sessionTarget(arena, null, id), access)
    else
        try std.fmt.allocPrint(arena, "{s}{s} --close {s}", .{
            try programName(init, (try init.minimal.args.toSlice(arena))[0]),
            try formatStateDirFlag(arena, opts.state_dir),
            id,
        });
    const writer = output.stdout;
    if (opts.json) return store.line(writer, agent.control.ControlReceipt{
        .status = .interrupted,
        .detail = if (continues) "The turn has stopped. The session can be resumed." else "The turn has stopped. The session cannot be resumed, so retire it with --close.",
    });
    try toonLine(writer, struct { session: []const u8, status: inspect.Status }{ .session = id, .status = info.status });
    try writer.print("{s}: {s}\n", .{ if (continues) "resume" else "close", next });
    try writer.flush();
}

/// Whether a seated turn on this route gets the board tools. A route that
/// cannot offer them posts with the CLI, or not at all under read-only access.
fn offersBoardTools(selection: store.Selection, access: agent.Access) bool {
    return switch (selection.transport) {
        .claude, .codex_exec => true,
        // Full access keeps MCP off; see `Agy.runTurn`.
        .agy => access == .@"read-only" and (selection.harness_args == null or selection.harness_args.?.len == 0),
        .pi, .codex_app_server => true,
    };
}

/// Starts this same command in the background and prints what became of it.
fn detach(init: std.process.Init, output: *Output, opts: Options, argv: []const [:0]const u8, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    const state = try stateRoot(init, opts.state_dir);
    var child_argv: std.ArrayList([]const u8) = .empty;
    try child_argv.append(arena, std.process.executablePathAlloc(init.io, arena) catch argv[0]);
    var literal = false;
    for (argv[1..]) |arg| {
        if (!literal and eql(u8, arg, "--detach")) continue;
        if (eql(u8, arg, "--")) literal = true;
        try child_argv.append(arena, arg);
    }
    const admission = dispatch.launch(init.io, arena, init.gpa, init.environ_map, child_argv.items, try std.fs.path.join(arena, &.{ state, "zig/admissions" })) catch |err| switch (err) {
        error.NoAdmission => return fail(arena, diagnostic, err, "The background turn ended before it reported whether it started. Run the same command without --detach to see why.", .{}),
        else => return err,
    };
    try dispatch.writeReceipt(output.stdout, opts.json, admission);
    if (admission.state == .failed) {
        output.reported = true;
        return fail(arena, diagnostic, error.DetachedTurnFailed, "{s}", .{admission.detail orelse "The background turn failed to start."});
    }
    // The child goes on alone, so its exit is not waited for.
    std.process.exit(0);
}

fn mapToolFilter(filter: ?selection_cli.ToolFilter) ?agent.ToolFilter {
    const f = filter orelse return null;
    return switch (f) {
        .allow => |a| .{ .allow = a.names },
        .deny => |d| .{ .deny = d.names },
    };
}

const plugin_help =
    \\agent plugin install codex|claude|agy   Install or repair through the native CLI
    \\agent plugin status codex|claude|agy    Check installation and last hook in this worktree
    \\agent plugin hook codex|claude|agy      Receive lifecycle JSON on stdin
    \\
;

fn runPlugin(init: std.process.Init, output: *Output, args: []const [:0]const u8, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    for (args) |arg| if (eql(u8, arg, "--help") or eql(u8, arg, "-h")) return Io.File.stdout().writeStreamingAll(init.io, plugin_help);
    const action = if (args.len == 2) std.meta.stringToEnum(enum { install, status, hook }, args[0]) else null;
    const command_kind = action orelse return fail(arena, diagnostic, error.UnexpectedArgument, "Expected agent plugin install|status|hook codex|claude|agy. No flags except --help.", .{});
    const target = std.meta.stringToEnum(plugin.Target, args[1]) orelse return fail(arena, diagnostic, error.UnexpectedArgument, "Expected codex, claude or agy. Run agent plugin --help.", .{});
    const provider: store.Provider = switch (target) {
        .codex => .codex,
        .claude => .claude,
        .agy => .agy,
    };
    // Codex reserves exit 2 for blocking a prompt or continuing a stopped
    // turn. Hook failures are diagnostics on stderr and must never do either.
    if (command_kind == .hook) output.layout = .plain;
    const writer = output.stdout;
    const state = try stateRoot(init, null);
    const reports = try presence.Store.init(init.io, arena, state);
    if (command_kind != .hook) {
        const here = try agent.worktree.resolve(init.io, arena, ".");
        const last = for (try reports.list()) |report| {
            if (report.provider == provider and try presence.isLocal(init.io, arena, here, report.workdir)) break report.updated_ms;
        } else null;
        return plugin.run(init, target, state, try stateCommand(init, state, try invokedCommand(init)), command_kind == .install, last, diagnostic);
    }
    if (init.environ_map.get("AGENT_HARNESS_SESSION_ID") != null) return store.line(writer, struct {}{});
    const input = try readStdin(init.io, arena);
    const allow_stop = struct { decision: []const u8 }{ .decision = "stop" };
    const event = switch (target) {
        .codex, .claude => presence.Lifecycle.parse(arena, input) catch
            return fail(arena, diagnostic, error.InvalidPrompt, "Expected native lifecycle JSON with session_id, cwd and hook_event_name on stdin.", .{}),
        .agy => switch (presence.parseAgy(arena, input) catch
            return fail(arena, diagnostic, error.InvalidPrompt, "Expected Antigravity JSON with conversationId, cwd and hookEventName on stdin.", .{})) {
            .event => |event| event,
            .skip_call => return store.line(writer, struct {}{}),
            .background_stop => return store.line(writer, allow_stop),
        },
    };
    var report = event.apply(provider, try reports.get(provider, event.session_id), store.now(init.io));
    if (event.hook_event_name == .SessionStart or event.hook_event_name == .UserPromptSubmit) {
        var context: Io.Writer.Allocating = .init(arena);
        try dashboard.inject(init, try stateCommand(init, state, try invokedCommand(init)), state, &report, event.hook_event_name == .SessionStart, &context.writer);
        if (context.written().len == 0) {
            try store.line(writer, struct {}{});
        } else if (target == .agy) {
            const Response = struct { injectSteps: [1]struct { systemMessage: struct { systemMessage: []const u8 } } };
            try store.line(writer, Response{ .injectSteps = .{.{ .systemMessage = .{ .systemMessage = context.written() } }} });
        } else {
            const Response = struct { hookSpecificOutput: struct { hookEventName: []const u8, additionalContext: []const u8 } };
            try store.line(writer, Response{ .hookSpecificOutput = .{ .hookEventName = @tagName(event.hook_event_name), .additionalContext = context.written() } });
        }
    } else if (event.hook_event_name == .Stop) {
        if (target == .agy) try store.line(writer, allow_stop) else try store.line(writer, struct {}{});
    }
    try reports.save(report);
}

fn stateCommand(init: std.process.Init, state: []const u8, exe: []const u8) ![]const u8 {
    const arena = init.arena.allocator();
    if (init.environ_map.get("HOME")) |home| {
        if (eql(u8, state, try std.fs.path.join(arena, &.{ home, ".agent" }))) return exe;
    }
    return std.mem.concat(arena, u8, &.{ try plugin.statePrefix(arena, state), exe });
}

fn invokedPath(init: std.process.Init) ![]const u8 {
    const arena = init.arena.allocator();
    const absolute = try std.process.executablePathAlloc(init.io, arena);
    const argv = try init.minimal.args.toSlice(arena);
    // Keep an explicitly invoked symlink in examples when it resolves to us.
    if (argv.len == 0 or std.mem.indexOfScalar(u8, argv[0], '/') == null) return absolute;
    const candidate = try std.fs.path.resolveAlloc(arena, &.{ try canonicalDir(init.io, arena, "."), argv[0] });
    const real = Io.Dir.cwd().realPathFileAlloc(init.io, candidate, arena) catch return absolute;
    return if (eql(u8, real, absolute)) candidate else absolute;
}

fn invokedCommand(init: std.process.Init) ![]const u8 {
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len > 0 and std.mem.findScalar(u8, argv[0], '/') == null) return formatShellArg(arena, argv[0]);
    const path = try invokedPath(init);
    const bin = try collapseHome(arena, path, init.environ_map.get("HOME"));
    const display = try formatShellArg(arena, bin);
    return if (eql(u8, display, bin)) display else try formatShellArg(arena, path);
}

fn run(init: std.process.Init, output: *Output, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len > 1 and eql(u8, argv[1], "plugin")) return runPlugin(init, output, argv[2..], diagnostic);
    var opts: Options = .{};
    const parsed = opts.parse(arena, argv[1..], diagnostic);
    output.events = opts.events;
    if (parsed) |_| {} else |_| {
        // The mistake can come before the flag.
        if (argvHasJson(argv[1..])) opts.json = true;
    }
    output.layout = opts.layout();
    parsed catch |err| {
        opts.readSession(argv[1..]);
        const saved = opts.saved orelse return err;
        if (saved.action != .@"resume" or opts.steer or opts.interrupt) return err;
        const mistake = diagnostic.*;
        defer diagnostic.* = mistake;
        const resolver = selection_cli.Resolver.load(configFile(init, diagnostic) catch return err, io, init.gpa) catch return err;
        const state = stateRoot(init, opts.state_dir) catch return err;
        nameSession(init, output, opts, resolver, state, null, saved.id, diagnostic) catch {};
        return err;
    };
    if (opts.info) |info| return Io.File.stdout().writeStreamingAll(io, switch (info) {
        .help => commandHelp(opts.verb),
        .version => version,
    });
    if (opts.home_view) return writeHome(init, opts, diagnostic);
    if (opts.board_command) |cmd| return runBoard(init, output, opts, cmd, diagnostic) catch |err| {
        if (output.reported) return err;
        const name = cmd.board orelse init.environ_map.get("AGENT_BOARD") orelse "<name>";
        const cli = try std.fmt.allocPrint(arena, "{s}{s}", .{ try invokedCommand(init), try formatStateDirFlag(arena, cmd.state_dir orelse opts.state_dir) });
        const action = switch (err) {
            error.BoardOpen => "close",
            error.BoardClosed => "reopen",
            else => "status",
        };
        const help_text = try std.fmt.allocPrint(arena, "{s} board {s} --board {s}", .{ cli, action, name });
        const message = diagnostic.* orelse switch (err) {
            error.SessionBusy => "A peer is still running. Let its turn finish before closing.",
            error.BoardClosed => "This board is archived. Its history remains readable.",
            error.WorktreeHoldsWork => "A worktree remains on disk. Preserve its work before cleanup.",
            error.BoardOpen => "Only archived boards can be pruned. Close this board first.",
            error.InvalidBoardLog => "The board log is incomplete or damaged. Inspect its history before cleanup.",
            else => return err,
        };
        try writeBoardUsageError(output.stdout, cmd.json or opts.json, message, help_text);
        output.reported = true;
        return err;
    };
    if (opts.secret_command) |cmd| return runSecret(init, opts, cmd, diagnostic);
    if (opts.skill_command) |cmd| return runSkill(init, output, opts, cmd);
    if (opts.verb) |verb| return discover(init, opts, verb, diagnostic);
    if (opts.create_config) {
        const config_file = try configFile(init, diagnostic);
        const created = try config_file.create(io);
        var buf: [4096]u8 = undefined;
        var stdout = Io.File.stdout().writerStreaming(io, &buf);
        try stdout.interface.print("{s} {s}\n", .{ if (created) "Created" else "Config already exists at", config_file.path });
        return stdout.interface.flush();
    }
    if (opts.steer or opts.interrupt) return control(init, output, opts, diagnostic);
    output.peer = opts.as orelse opts.to orelse "";
    if (opts.detach) return detach(init, output, opts, argv, diagnostic);

    const fork = opts.saved != null and opts.saved.?.action == .fork;
    const close = opts.saved != null and opts.saved.?.action == .close;
    const resolver: ?selection_cli.Resolver = if (close) null else try .load(try configFile(init, diagnostic), io, init.gpa);
    if (opts.explain) {
        var buf: [4096]u8 = undefined;
        var stdout = Io.File.stdout().writerStreaming(io, &buf);
        return store.line(&stdout.interface, try resolver.?.fresh(opts.request, .detect(init.environ_map)));
    }
    const state = try stateRoot(init, opts.state_dir);
    var seat: ?Seat = if (opts.as orelse opts.to) |name| try .find(init, state, name, opts, diagnostic) else null;
    errdefer if (seat) |*s| s.abandon();
    // Asking again for a taken seat is answered from the board. It starts no
    // turn and waits for none.
    if (seat) |s| if (opts.as != null and opts.prompt == null and s.session_id != null and !close and !fork) {
        const fold = try s.board.foldPeers(io, arena, init.gpa);
        for (fold.peers) |peer| {
            if (!peer.active or !eql(u8, peer.name, s.name)) continue;
            const harness = peer.harness orelse continue;
            const receipt: dispatch.Admission = .{ .peer = s.name, .session = harness.session_id, .state = if (peer.active_run_id == null) .idle else .running, .detail = "already seated" };
            if (output.admission != null) return output.admit(receipt);
            return dispatch.writeReceipt(output.stdout, opts.json, receipt);
        }
    };
    // A wake names neither, so a read-only seat stays read-only.
    if (seat) |s| {
        if (opts.request.access == null) opts.request.access = s.access;
        if (opts.request.role == null) opts.request.role = s.role;
    }
    const id: ?[]const u8 = if (opts.saved) |saved| saved.id else if (seat) |s| s.session_id else null;
    const decision = if (id == null) try resolver.?.fresh(opts.request, .detect(init.environ_map)) else null;
    const root = try std.fs.path.join(arena, &.{ state, "zig/sessions" });
    const executable: []const u8 = std.process.executablePathAlloc(io, arena) catch "agent";
    if (id) |key| if (!close and !fork) {
        try nameSession(init, output, opts, resolver.?, state, seat, key, diagnostic);
    };
    var source: ?store.Owner = if (id) |key| store.Owner.open(io, arena, init.gpa, root, key) catch |err| switch (err) {
        error.FileNotFound => return if (seat) |s| s.unusable(arena, err, "missing", diagnostic) else fail(arena, diagnostic, err, "Cannot find session {s} or its checkpoint under '{f}'. Check the ID and use the session's original --state-dir.", .{ key, escaped(root, .lower) }),
        error.InvalidSessionId => return fail(arena, diagnostic, err, "Invalid session ID '{f}'. Use the session_... ID printed by agent.", .{escaped(key, .lower)}),
        else => return err,
    } else null;
    defer if (source) |owner| owner.deinit();
    if (source) |*owner| {
        const source_dir = try std.fs.path.join(arena, &.{ root, owner.session.id });
        agent.control.sweep(io, init.gpa, source_dir);
        const s = &owner.session;
        if (close) {
            if (opts.request.provider) |p| {
                const same = switch (s.selection.transport) {
                    .codex_exec => p == .codex,
                    .codex_app_server => p == .@"codex-app-server",
                    .claude => p == .claude,
                    .agy => p == .agy,
                    .pi => p == .pi,
                };
                if (!same) return error.ProviderConflict;
            }
            try closeSession(init, owner, diagnostic);
            if (opts.json) {
                var buf: [4096]u8 = undefined;
                var stdout = Io.File.stdout().writerStreaming(io, &buf);
                var event = closedEvent(s.*);
                stampEvent(&event, io);
                return store.line(&stdout.interface, event);
            }
            return output.closed(s.*);
        }
        if (s.state != .open) {
            const err = if (s.state == .closed) error.SessionClosed else error.SessionClosing;
            return if (seat) |held| held.unusable(arena, err, "closed", diagnostic) else err;
        }
        if (s.pending) |pending| {
            output.resume_command = null;
            _ = pending;
            const retire = try command(arena, executable, state, "close", s.id, null);
            const status = try handoff(arena, executable, state, try std.fmt.allocPrint(arena, "status {s}", .{s.id}), null);
            return fail(arena, diagnostic, error.SessionPending, "The last turn of this session was stopped or its process died, so the session cannot be continued. Start a new one. {s} shows what is recorded of that turn. To retire the session use {s}", .{ status, retire });
        }
    }
    if (opts.worktree and id != null)
        return fail(arena, diagnostic, error.UnexpectedArgument, "@{s} is already seated on board {s}. --worktree applies only when a new peer is seated.", .{ seat.?.name, seat.?.board.name });
    const isolated: ?[]const u8 = if (opts.worktree) try seat.?.isolate(arena, state, opts.workdir orelse ".", diagnostic) else null;
    const dir = isolated orelse opts.workdir orelse if (source) |owner| owner.session.selection.workdir else ".";
    const resolved_dir = canonicalDir(io, arena, dir) catch |err|
        return fail(arena, diagnostic, err, "Cannot open working directory '{f}' ({s}).", .{ escaped(dir, .lower), @errorName(err) });
    var turn: agent.Turn = .{ .access = .full, .idle_timeout = opts.idle_timeout orelse .fromSeconds(600), .prompt = "" };
    // A role's tool filter applies to this invocation and is never saved.
    var role_tools: ?selection_cli.ToolFilter = null;
    const selection: store.Selection = if (source) |owner| blk: {
        const saved = owner.session.selection;
        if (opts.harness_args != null)
            return fail(arena, diagnostic, error.HarnessArgsConflict, "--harness-args can only be set when starting a new session. Omit it to reuse the session's saved arguments.", .{});
        const continued = try resolver.?.continued(opts.request, saved);
        turn.access = continued.value;
        try store.validateHarnessArgsContinuation(saved, turn.access, opts.harness_args != null);
        role_tools = try resolver.?.roleTools(opts.request.role, saved.provider, turn.access);
        if (!eql(u8, resolved_dir, saved.workdir))
            return fail(arena, diagnostic, error.WorkdirConflict, "Working directory '{f}' conflicts with the saved directory '{f}'. Omit -C to use the saved directory.", .{ escaped(resolved_dir, .lower), escaped(saved.workdir, .lower) });
        try checkProviderHome(init, saved, diagnostic);
        break :blk saved;
    } else blk: {
        const chosen = decision.?;
        turn.access = chosen.access;
        role_tools = chosen.tools;
        const extra_args: ?[]const []const u8 = if (opts.harness_args) |raw| args: {
            const args = try harness_args.split(arena, raw, diagnostic);
            try harness_args.validate(arena, chosen.transport, chosen.access, args, diagnostic);
            break :args args;
        } else null;
        break :blk .{
            .harness_args = extra_args,
            .provider = chosen.provider,
            .transport = chosen.transport,
            .model = chosen.model,
            .effort = chosen.effort,
            .workdir = resolved_dir,
            .provider_home = try providerHome(init, chosen.provider, state),
        };
    };
    // A --resume of a peer's session carries no seat, so the directory decides.
    if (selection.provider == .codex and turn.access == .workspace and try inBoardWorktree(arena, state, selection.workdir))
        return fail(arena, diagnostic, error.WorktreeAccessConflict, "This session works in a board peer's own Git worktree, and Codex at workspace access cannot commit there: Git has to write to the repository's .git, outside the worktree. Use --access full, or read-only for a turn that only reads.", .{});
    if (opts.prompt == null and source == null) {
        // A seat with no prompt is taken without calling the model. Its first
        // turn starts the provider session.
        var cold = try store.Owner.create(io, arena, root, selection);
        defer cold.deinit();
        seat.?.join(arena, &cold, opts.request.role, turn.access, diagnostic) catch |err| {
            cold.dir.deleteFile(io, "session.json") catch {};
            discardSessionDir(io, root, cold.session.id);
            return err;
        };
        seat.?.keep();
        const receipt: dispatch.Admission = .{ .peer = seat.?.name, .session = cold.session.id, .state = .idle, .detail = "seated" };
        if (output.admission != null) return output.admit(receipt);
        return dispatch.writeReceipt(output.stdout, opts.json, receipt);
    }
    if (selection.transport == .codex_exec and fork) return error.CodexForkUnsupported;
    if (selection.provider == .agy and fork) return error.AgyForkUnsupported;
    const result_file = if (opts.result_file) |path| try resultPath(io, arena, path, diagnostic) else null;
    const schema = if (opts.schema) |value| try Schema.load(io, arena, value, diagnostic) else null;
    if (schema) |s| if (s == .path) {
        turn.schema_path = s.path;
    };
    var wake_trigger: ?u64 = null;
    if (opts.prompt == null) {
        // A drain: act on unread mail, and call no model when there is none.
        // The session lock is held, so no other turn of this seat can commit
        // the same mail meanwhile.
        const s = seat.?;
        const fold = try s.board.foldPeers(io, arena, init.gpa);
        const me: agent.Board.PeerSnapshot = for (fold.peers) |peer| {
            if (peer.active and eql(u8, peer.name, s.name)) break peer;
        } else return fail(arena, diagnostic, error.PeerNotFound, "@{s} left board {s} before this turn could start.", .{ s.name, s.board.name });
        const session_id = if (me.harness) |harness| harness.session_id else "";
        if (!eql(u8, session_id, source.?.session.id))
            return fail(arena, diagnostic, error.PeerNotFound, "The seat @{s} on board {s} was taken by another session before this turn could start. Retry.", .{ s.name, s.board.name });
        // An automatic turn does not start for mail a turn already failed to deliver.
        if (opts.auto) wake_trigger = fold.wakes(me);
        const pending = if (opts.auto) wake_trigger != null else (try fold.unread(arena, me, false)).len != 0;
        if (!pending) {
            const receipt: dispatch.Admission = .{ .peer = s.name, .session = session_id, .state = .idle, .detail = "nothing unread" };

            if (output.admission != null) return output.admit(receipt);
            return dispatch.writeReceipt(output.stdout, opts.json, receipt);
        }
        turn.prompt = "Act on the unread board messages addressed to you above. When there is nothing left for you to do, stop.";
    } else turn.prompt = try readPrompt(io, arena, opts, diagnostic);
    // A missing binding fails here, before a fork creates its session. Codex and
    // Claude IDs are UUIDs. An agy conversation ID is opaque. A Pi session also
    // needs its transcript and router.
    var native: ?[36]u8 = null;
    var conversation: ?[]const u8 = null;
    var saved_pi: ?struct { session_id: []const u8, history_path: []const u8, router: agent.PiRouter } = null;
    if (source) |o| unbound: {
        const c = o.session.continuation;
        const bound = c.nativeId() orelse {
            // A seat that has yet to take a turn starts its provider session now.
            if (seat != null and !fork) break :unbound;
            return error.MissingBinding;
        };
        switch (c) {
            .codex_exec, .codex_app_server, .claude => native = try agent.nativeId(bound),
            .agy => conversation = bound,
            .pi => |pi| saved_pi = .{
                .session_id = bound,
                .history_path = pi.history_path orelse return error.InvalidSession,
                .router = try resolver.?.savedRouter(pi.router orelse return error.InvalidSession),
            },
        }
    }
    var fresh = if (source == null or fork) try store.Owner.create(io, arena, root, selection) else null;
    defer if (fresh) |o| o.deinit();
    const owner = if (fresh) |*o| o else &source.?;
    var child_env = try childEnv(init.gpa, init.environ_map, if (seat) |s| .{
        .AGENT_BOARD = s.board.name,
        .AGENT_BOARD_DIR = try s.board.dirPath(arena),
        .AGENT_PEER = s.name,
        .AGENT_SESSION_ID = owner.session.id,
        .AGENT_STATE_DIR = state,
        .AGENT_BIN = executable,
    } else null);
    defer child_env.deinit();
    try child_env.put("AGENT_CALLER", @tagName(selection.provider));
    try child_env.put("AGENT_HARNESS_SESSION_ID", owner.session.id);
    var harness: agent.AgentHarness = switch (selection.transport) {
        .codex_exec => .{ .codex_exec = .{
            .workdir = selection.workdir,
            .model = selection.model,
            .effort = selection.effort,
            .environ_map = &child_env,
            .thread_id = native,
            .extra_args = selection.harness_args orelse &.{},
            .session_total = if (source) |o| o.session.session_total else null,
        } },
        .codex_app_server => .{ .codex_app_server = .{
            .workdir = selection.workdir,
            .model = selection.model,
            .effort = selection.effort,
            .environ_map = &child_env,
            .session = if (native) |uuid| (if (fork) .{ .fork = uuid } else .{ .existing = uuid }) else .fresh,
            .session_total = if (source != null and !fork) source.?.session.session_total else null,
        } },
        .claude => .{ .claude = .{
            .workdir = selection.workdir,
            .model = selection.model,
            .effort = selection.effort,
            .environ_map = &child_env,
            .session = if (native) |uuid| (if (fork) .{ .fork = uuid } else .{ .existing = uuid }) else .fresh,
            .tools = mapToolFilter(role_tools),
        } },
        .agy => agy: {
            var provider: agent.Agy = .{
                .workdir = selection.workdir,
                .model = selection.model,
                .effort = selection.effort,
                .environ_map = &child_env,
                .extra_args = selection.harness_args orelse &.{},
            };
            if (conversation) |bound| try provider.setConversationId(bound);
            break :agy .{ .agy = provider };
        },
        .pi => pi: {
            const model_id = selection.model orelse return error.InvalidSession;
            const router = if (saved_pi) |saved| saved.router else try resolver.?.routerForModel(opts.request, model_id);
            var provider: agent.Pi = .{
                .workdir = selection.workdir,
                .model = model_id,
                .router = router,
                .effort = selection.effort,
                .tools = mapToolFilter(role_tools),
                .environ_map = &child_env,
            };
            if (saved_pi != null and !fork) {
                try provider.setSessionId(saved_pi.?.session_id);
                provider.history_path = saved_pi.?.history_path;
            } else {
                provider.history_path = try std.fs.path.join(arena, &.{ root, owner.session.id, "pi", "history.jsonl" });
                if (saved_pi) |parent| provider.fork_from = parent.history_path;
                // Saved with the first checkpoint. The turn then adds the ID.
                owner.session.continuation = .{ .pi = .{ .history_path = provider.history_path, .router = .from(router) } };
            }
            break :pi .{ .pi = provider };
        },
    };
    if (seat) |s| if (offersBoardTools(selection, turn.access)) {
        turn.board_tools = .{
            .command = try arena.dupe([]const u8, &.{ executable, "board", "mcp", "--board", s.board.name, "--as", s.name, "--state-dir", state }),
            .boards_root = s.board.boards_root,
            .board = s.board.name,

            .peer = s.name,
            .apps = presence.receivers(io, arena, init.gpa, state, s.board, try s.board.foldPeers(io, arena, init.gpa)) catch &.{},
        };
    };
    const resume_command = try handoffFor(arena, executable, state, seat, owner.session.id, turn.access);
    if (seat) |*s| if (s.session_id == null) s.join(arena, owner, opts.request.role, turn.access, diagnostic) catch |err| {
        if (fresh) |*o| {
            const discard_id = o.session.id;
            o.dir.deleteFile(io, "session.json") catch {};
            o.deinit();
            fresh = null;
            discardSessionDir(io, root, discard_id);
        }
        return err;
    };
    if (seat) |s| if (opts.post_answer) |answer| switch (answer) {
        .peer => |target| {
            const fold = try s.board.foldPeers(io, arena, init.gpa);
            warnUnknownRecipient(init, state, output, s.board.name, fold, target, "The answer will still be posted.");
        },
        .broadcast => {},
    };
    const preamble: ?agent.Board.PreambleResult = if (seat) |s| try s.board.buildPreamble(io, arena, init.gpa, .{
        .peer_name = s.name,
        .repo = (try agent.worktree.resolve(io, arena, selection.workdir)).repo,
        .access = turn.access,
        .post_answer = opts.post_answer,
        .skip_failed = opts.auto,
        .tools = turn.board_tools != null,
        .command = .{ .executable = executable, .state_dir = if (try defaultState(init, state)) null else state },
    }) else null;
    // Install signal handlers before admitting the run so a signal arriving
    // right after admission still records how the turn ended.
    var signals: Signals = .{};
    try signals.install();
    defer signals.restore();
    if (try signals.cancel.isTriggered()) return error.Cancelled;

    // The session keeps the user's prompt apart from the board's preamble.
    var provider_turn = turn;
    if (preamble) |p| provider_turn.prompt = try std.fmt.allocPrint(arena, "{s}\n\n{s}", .{ p.text, turn.prompt });
    const session_dir = try std.fs.path.join(arena, &.{ root, owner.session.id });

    var attempt = try owner.begin(arena, turn, if (fork) id else null);
    var sink: Sink = .{ .output = output.*, .attempt = &attempt, .arena = arena, .progress = .init(init.gpa) };
    // A fork needs its parent only until the provider confirms a distinct binding.
    // The selection strings live in the invocation arena, independently of the lock.
    if (fork) {
        sink.parent = source;
        source = null;
    }
    defer sink.deinit();
    const session_path = std.fs.path.join(arena, &.{ session_dir, "session.json" }) catch |err| {
        attempt.fail(err, .not_started) catch {};
        return err;
    };
    if (output.announce(session_path, owner.session.id, attempt.pending, resume_command)) |_| {} else |_| {
        sink.stderr_lost = true;
    }
    output.run_id = attempt.pending.run_id;
    output.resume_command = null;
    output.head = .{
        .session = owner.session.id,
        .access = turn.access,
        .@"resume" = try resumeLine(init, state, try sessionTarget(arena, seat, owner.session.id), turn.access),
        .worktree = if (seat) |s| s.worktree else null,
    };
    // A closed stdout is reported when the answer cannot be written.
    output.writeHead() catch {};

    const inline_schema = if (schema) |s| (if (s == .inline_json) s.inline_json else null) else null;
    const outcome = launch: {
        if (signals.cancel.isTriggered() catch false) {
            attempt.fail(error.Cancelled, .not_started) catch {};
            break :launch error.Cancelled;
        }
        if (seat) |s| _ = s.board.recordTurnStarted(io, init.gpa, s.name, .{
            .run_id = attempt.pending.run_id,
            .auto = if (opts.auto) true else null,
            .trigger = wake_trigger,
            .offered = preamble.?.offered,
            .stubbed = preamble.?.stubbed,
        }) catch |err| {
            attempt.fail(err, .not_started) catch {};
            diagnostic.* = try std.fmt.allocPrint(arena, "Cannot record the turn on board {s} ({s}). The provider was not started.", .{ s.board.name, @errorName(err) });
            break :launch err;
        };
        if (seat) |s| output.admit(.{ .peer = s.name, .session = owner.session.id, .run = attempt.pending.run_id, .state = .running });
        break :launch execute(io, init.gpa, &harness, provider_turn, inline_schema, &sink, session_dir, init.environ_map, &signals.cancel);
    };
    const next: ?[]const u8 = if (resumable(owner.session)) resume_command else null;
    const execution = outcome catch |err| {
        const message = explainTurn(arena, diagnostic.*, sink.said(), err);
        diagnostic.* = message;
        if (seat) |*s| {
            const ended = turnOutcome(err, attempt);
            s.finish(arena, output, .{ .run_id = attempt.pending.run_id, .outcome = ended, .diagnostic = message });
            if (ended == .unknown or owner.session.nativeId() != null) s.keep();
            s.abandon();
        }
        if (!sink.stderr_lost) output.finished(attempt, next, null, message) catch {};
        output.reported = true;
        output.resume_command = next;
        return err;
    };
    const result = execution.result;
    defer result.deinit(init.gpa);
    const save_error = execution.save_error;
    const resumable_next: ?[]const u8 = if (save_error == null) next else null;
    var posted_seq: ?u64 = null;
    if (seat) |*s| {
        s.keep();
        if (opts.post_answer) |target| posted_seq = s.postAnswer(arena, output, target, result.output, owner.session.id, if (opts.prompt == null) preamble.?.parent else null);
        if (save_error) |err| {
            const message = std.fmt.allocPrint(arena, "The answer was delivered, but saving the session failed ({s}).", .{@errorName(err)}) catch @errorName(err);
            s.finish(arena, output, .{ .run_id = attempt.pending.run_id, .outcome = .unknown, .diagnostic = message });
        } else {
            s.finish(arena, output, .{
                .run_id = attempt.pending.run_id,
                .outcome = .completed,
            });
        }
    }

    const json: ?[]const u8 = if (opts.json) json: {
        var object: Io.Writer.Allocating = .init(arena);
        try store.line(&object.writer, RunResult{
            .session_id = owner.session.id,
            .run_id = attempt.pending.run_id,
            .provider = selection.provider,
            .transport = selection.transport,
            .model = selection.model,
            .effort = selection.effort,
            .access = turn.access,
            .output = result.output,
            .usage = result.usage,
            .resumable = resumable_next != null,
            .resume_command = resumable_next,
            .posted_seq = posted_seq,
            .warning = output.warning(),
        });
        break :json object.written();
    } else null;
    // A watcher can read the file once it sees run_finished. If saving or writing
    // --result-file fails, run_finished says so and the answer still reaches stdout.
    const unsaved: ?anyerror = if (result_file) |path|
        if (writeAtomic(io, Io.Dir.cwd(), path, .default_file, json orelse result.output)) null else |err| err
    else
        null;
    if (save_error) |err| {
        const retire = try command(arena, executable, state, "close", owner.session.id, null);
        diagnostic.* = try std.fmt.allocPrint(arena, "The answer was delivered, but saving the session failed ({s}). Retire this session with {s}", .{ @errorName(err), retire });
    } else if (unsaved) |err| {
        diagnostic.* = try std.fmt.allocPrint(arena, "Cannot write --result-file '{f}' ({s}). The answer is here and in agent status.", .{ escaped(result_file.?, .lower), @errorName(err) });
    }
    const undelivered: ?anyerror = save_error orelse unsaved;
    if (!sink.stderr_lost) output.finished(attempt, resumable_next, posted_seq, if (undelivered != null) diagnostic.* else null) catch {};
    if (undelivered) |err| {
        output.reported = true;
        output.resume_command = resumable_next;
        output.answer = try arena.dupe(u8, result.output);
        // Not the caller's mistake, whatever the error is called.
        return if (statusOf(err) == .failed) err else error.Undelivered;
    }
    if (json) |object| {
        try output.stdout.writeAll(object);
        return output.stdout.flush();
    }
    output.resume_command = resumable_next;
    try output.writeAnswer(result.output, posted_seq);
}

/// Has whatever fails next reported under the session, which exists already.
fn nameSession(
    init: std.process.Init,
    output: *Output,
    opts: Options,
    resolver: selection_cli.Resolver,
    state: []const u8,
    seat: ?Seat,
    id: []const u8,
    diagnostic: *?[]const u8,
) !void {
    const arena = init.arena.allocator();
    const before = diagnostic.*;
    defer diagnostic.* = before;
    const saved = store.readSessionSnapshot(init.io, init.gpa, arena, state, id) catch return;
    // Settings that conflict with the session are the failure to report. The
    // access to continue it with does not depend on them.
    const access = for ([_]selection_cli.Request{ opts.request, .{ .access = opts.request.access }, .{} }) |request| {
        break (resolver.continued(request, saved.selection) catch continue).value;
    } else return;
    output.head = .{ .session = saved.id, .access = access, .@"resume" = try resumeLine(init, state, try sessionTarget(arena, seat, saved.id), access) };
    if (!resumable(saved)) return;
    const executable: []const u8 = std.process.executablePathAlloc(init.io, arena) catch "agent";
    output.resume_command = try handoffFor(arena, executable, state, seat, saved.id, access);
}

/// How a command names the session: a board peer by its seat, and any other by ID.
fn sessionTarget(arena: Allocator, seat: ?Seat, id: []const u8) ![]const u8 {
    if (seat) |s| return std.fmt.allocPrint(arena, "--board {s} --to {s}", .{ s.board.name, s.name });
    return std.fmt.allocPrint(arena, "--resume {s}", .{id});
}

fn handoffFor(arena: Allocator, executable: []const u8, state: []const u8, seat: ?Seat, id: []const u8, access: agent.Access) ![]const u8 {
    if (seat) |s| return peerCommand(arena, executable, state, s.board.name, s.name, access);
    return command(arena, executable, state, "resume", id, access);
}

fn resumable(session: store.Session) bool {
    return session.state == .open and session.nativeId() != null and session.pending == null;
}

const Execution = struct {
    result: agent.Result,
    save_error: ?anyerror = null,
};

/// Run an admitted turn with signals wired to cancel it, serving `--steer` and
/// `--interrupt` meanwhile, and record the outcome. The caller owns `result`
/// even when `save_error` is non-null.
fn execute(
    io: Io,
    gpa: Allocator,
    harness: *agent.AgentHarness,
    admitted: agent.Turn,
    inline_schema: ?[]const u8,
    sink: *Sink,
    session_dir: []const u8,
    environ_map: ?*const std.process.Environ.Map,
    cancel: *const agent.Cancel,
) !Execution {
    const attempt = sink.attempt;
    var turn = admitted;
    if (inline_schema) |json| {
        turn.schema_path = saveSchema(io, sink.arena, attempt.owner.dir, json) catch |err| {
            attempt.fail(err, .not_started) catch {};
            return err;
        };
    }
    turn.cancel = cancel;
    var steering: ?agent.Steering = switch (harness.*) {
        .claude, .codex_app_server, .pi => agent.Steering.init() catch |err| {
            attempt.fail(err, .not_started) catch {};
            return err;
        },
        .codex_exec, .agy => null,
    };
    defer if (steering) |*st| st.deinit();
    turn.steering = if (steering) |*st| st else null;
    const server = agent.control.Server.init(io, gpa, .{
        .session_dir = session_dir,
        .transport = @tagName(harness.*),
        .steering = turn.steering,
        .cancel = cancel,
        .environ_map = environ_map,
    }) catch |err| {
        attempt.fail(err, .not_started) catch {};
        return err;
    };
    defer server.deinit(io);
    if (cancel.isTriggered() catch false) {
        attempt.fail(error.Cancelled, .not_started) catch {};
        return error.Cancelled;
    }
    const outcome = harness.runTurn(io, gpa, turn, sink);
    // Wake waiting callers with `idle` before the server stops.
    if (turn.steering) |st| st.close(io);
    const result = outcome catch |err| {
        attempt.detail = sink.failures.getLastOrNull();
        const kept_total = attempt.usage.session_total orelse attempt.owner.session.session_total;
        try attempt.fail(err, switch (err) {
            error.ProviderLaunchFailed, error.PromptTooLarge, error.AgyWorkspaceUnsupported, error.EffortConflict => .not_started,
            error.ThreadBusy, error.ThreadArchived, error.DaemonNotRunning => .not_started,
            error.MissingApiKey, error.InvalidApiKey, error.InvalidBaseUrl, error.InvalidApiKeyEnv, error.MissingApiKeyEnv, error.InvalidSecretName, error.MissingAuthSource, error.KeyringUnavailable, error.KeyringFailed, error.InvalidVault, error.UnsupportedVaultVersion, error.InvalidTokenLimits => .not_started,
            error.MissingHistory => .not_started,
            // The app-server checks the thread before it submits the prompt. The
            // other providers have the prompt by the time they name their thread.
            error.UnexpectedThread => if (harness.* == .codex_app_server) .not_started else .unknown,
            // The provider exited or sent its terminal error. Anything the
            // harness stopped itself can still be running remotely.
            error.CodexFailed => .{ .refused = if (harness.* == .codex_exec) harness.codex_exec.session_total else null },
            // A successful Claude turn can also end without the requested structure.
            error.AppServerFailed, error.ClaudeFailed, error.AgyFailed, error.PiFailed, error.MissingStructuredOutput => .{
                .refused = if (harness.* == .codex_exec) null else kept_total,
            },
            // The provider confirmed the interrupt, so nothing is left running.
            error.TurnInterrupted, error.TurnTimedOut => .{ .refused = if (harness.* == .codex_exec) null else kept_total },
            // Claude names its tools only after it has the prompt, and is then
            // stopped. A bound session stays resumable.
            error.UnsupportedToolFilter => .{ .refused = kept_total },
            // The daemon or router confirmed that the turn completed, just
            // without text.
            error.MissingAnswer => if (harness.* == .codex_app_server or harness.* == .pi) .{ .refused = kept_total } else .unknown,
            else => .unknown,
        });
        return err;
    };
    const save_error: ?anyerror = if (attempt.finish(result)) null else |err| err;
    return .{ .result = result, .save_error = save_error };
}

fn skillArg(arena: Allocator, word: []const u8) ![:0]const u8 {
    // Placeholders stand for values: a number where the CLI wants one, else a name.
    if (eql(u8, word, "CURSOR")) return "7";
    for (word) |c| if (!std.ascii.isUpper(c)) return arena.dupeSentinel(u8, word, 0);
    return arena.dupeSentinel(u8, try std.ascii.allocLowerString(arena, word), 0);
}

test "the committed skills are what this CLI generates, and every command in them parses" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    // Regenerate a stale copy with `just zig-skills`.
    try testing.expectEqualStrings(@embedFile("skill-agent-boards-peer"), try skill.render(arena, skill.peer, "agent"));
    try testing.expectEqualStrings(@embedFile("skill-agent-orchestrator"), try skill.render(arena, skill.orchestrator, "agent"));

    var commands: usize = 0;
    for (skill.all) |one| for (one.parts) |part| switch (part) {
        .text => {},
        .command => |example| {
            var argv: std.ArrayList([:0]const u8) = .empty;
            for (example.argv) |word| try argv.append(arena, try skillArg(arena, word));
            var diagnostic: ?[]const u8 = null;
            const opts = parseForTest(arena, argv.items, &diagnostic) catch |err| {
                std.debug.print("{s}: {s} does not parse: {t} {?s}\n", .{ one.name, try std.mem.join(arena, " ", example.argv), err, diagnostic });
                return err;
            };
            if (opts.board_command) |board| if (board.usage_error) |usage| {
                std.debug.print("{s}: {s}: {s}\n", .{ one.name, try std.mem.join(arena, " ", example.argv), usage.message });
                return usage.err;
            };
            commands += 1;
        },
    };
    try testing.expect(commands >= 12);
}

test "a read ends with the cursor line the skills tell peers to carry forward" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var out: Io.Writer.Allocating = .init(arena);
    const scene: BoardScene = .{ .fold = .{ .peers = &.{}, .messages = &.{}, .head_seq = 9 }, .self_name = null, .seat = null, .reader = false, .running = false };
    try writeRecords(arena, &out.writer, "b", "agent", .{ .after = 4, .for_peer = "me" }, .{ .records = &.{}, .head_seq = 9, .cursor = 9 }, false, false, scene);

    try testing.expect(std.mem.indexOf(u8, out.written(), "\ncursor: 9\n") != null);
    try testing.expect(std.mem.indexOf(u8, agent.Board.conventions.cursor, "`cursor: N`") != null);
}

test "skill commands parse, and a mistake is kept for the report" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var diagnostic: ?[]const u8 = null;
    const status = (try parseForTest(arena, &.{"skill"}, &diagnostic)).skill_command.?;
    try testing.expect(status.verb == .status and status.targets.len == 3 and status.usage_error == null);
    const install = (try parseForTest(arena, &.{ "skill", "install", "--target=codex", "--json" }, &diagnostic)).skill_command.?;
    try testing.expect(install.verb == .install and install.json and install.targets.len == 1 and install.targets[0] == .codex);
    try testing.expectEqual(@as(usize, 3), (try parseForTest(arena, &.{ "skill", "install", "--target", "all" }, &diagnostic)).skill_command.?.targets.len);
    try testing.expectEqualStrings("agent-orchestrator", (try parseForTest(arena, &.{ "skill", "show", "agent-orchestrator" }, &diagnostic)).skill_command.?.name.?);
    try testing.expectEqual(SkillVerb.help, (try parseForTest(arena, &.{ "skill", "install", "--help" }, &diagnostic)).skill_command.?.verb);
    for ([_][]const [:0]const u8{
        &.{ "skill", "install", "--target", "cursor" },
        &.{ "skill", "install", "--target" },
        &.{ "skill", "remove" },
        &.{ "skill", "show" },
        &.{ "skill", "show", "nope" },
        &.{ "skill", "show", "agent-boards-peer", "--target", "codex" },
        &.{ "skill", "install", "extra" },
        &.{ "skill", "--force" },
    }) |argv| try testing.expect((try parseForTest(arena, argv, &diagnostic)).skill_command.?.usage_error != null);
    try testing.expectEqualStrings("skill", (try parseForTest(arena, &.{ "--", "skill" }, &diagnostic)).prompt.?.text);
}

fn parseForTest(arena: Allocator, argv: []const [:0]const u8, diagnostic: *?[]const u8) !Options {
    diagnostic.* = null;
    var opts: Options = .{};
    try opts.parse(arena, argv, diagnostic);
    return opts;
}

test "near-miss command words require an explicit prompt separator" {
    const testing = std.testing;
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var diagnostic: ?[]const u8 = null;
    for ([_][2][:0]const u8{
        .{ "session", "sessions" }, .{ "sesions", "sessions" }, .{ "sessinos", "sessions" },
        .{ "model", "models" },     .{ "role", "roles" },       .{ "boards", "board" },
        .{ "secrets", "secret" },   .{ "stat", "status" },      .{ "stauts", "status" },
    }) |case| {
        try testing.expectError(error.UnexpectedArgument, parseForTest(arena, &.{case[0]}, &diagnostic));
        try testing.expectEqual(Status.usage, statusOf(error.UnexpectedArgument));
        const suggestion = try std.fmt.allocPrint(arena, "Use 'agent {s}' for the command, or 'agent -- {s}'", .{ case[1], case[0] });
        try testing.expect(std.mem.startsWith(u8, diagnostic.?, suggestion));
        try testing.expectEqualStrings(case[0], (try parseForTest(arena, &.{ "--", case[0] }, &diagnostic)).prompt.?.text);
    }
    for ([_][:0]const u8{ "Summarize", "session log", "model?" }) |prompt|
        try testing.expectEqualStrings(prompt, (try parseForTest(arena, &.{prompt}, &diagnostic)).prompt.?.text);
    try testing.expectEqual(Verb.sessions, (try parseForTest(arena, &.{"sessions"}, &diagnostic)).verb.?);
}

test "sessions and status have focused help and global help still works" {
    const testing = std.testing;
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var diagnostic: ?[]const u8 = null;
    for ([_]struct { []const [:0]const u8, []const u8, []const u8 }{
        .{ &.{ "sessions", "--help" }, "Usage: agent sessions", "--repo" },
        .{ &.{ "status", "-h" }, "Usage: agent status ID", "latest answer" },
    }) |case| {
        const opts = try parseForTest(arena, case[0], &diagnostic);
        try testing.expect(opts.info.? == .help);
        const page = commandHelp(opts.verb);
        try testing.expect(std.mem.startsWith(u8, page, case[1]));
        try testing.expect(std.mem.find(u8, page, case[2]) != null);
        try testing.expect(std.mem.find(u8, page, "--post-answer") == null);
    }
    try testing.expectEqualStrings(help, commandHelp((try parseForTest(arena, &.{"--help"}, &diagnostic)).verb));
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
    try testing.expect(closing.close);
    try testing.expectEqualStrings("amy", closing.as.?);

    try testing.expectError(error.UnexpectedArgument, parseForTest(arena, &.{ "--model", "fable", "board", "list" }, &diagnostic));
    try testing.expect(diagnostic != null);

    for ([_]struct { anyerror, []const [:0]const u8 }{
        .{ error.UnexpectedArgument, &.{ "board", "shout" } },
        .{ error.UnexpectedArgument, &.{ "board", "post", "--share", "--to", "all", "hi" } },
        .{ error.UnexpectedArgument, &.{ "board", "post", "--to", "all", "--await", "review", "hi" } },
        .{ error.UnexpectedArgument, &.{ "board", "wait", "--reply-to", "2", "--kind", "answer", "--from", "amy,@amy" } },
        .{ error.UnexpectedArgument, &.{ "board", "read", "--shared", "--unread" } },
        .{ error.UnexpectedArgument, &.{ "board", "prune" } },
        .{ error.UnexpectedArgument, &.{ "board", "--board", "b", "read" } },
        .{ error.UnexpectedArgument, &.{ "board", "list", "extra" } },
        .{ error.UnexpectedArgument, &.{ "board", "post", "two", "words" } },
        .{ error.UnexpectedArgument, &.{ "board", "status", "--limit", "2" } },
        .{ error.UnexpectedArgument, &.{ "board", "read", "--json=yes" } },
        .{ error.UnexpectedArgument, &.{ "board", "leave", "--close=yes" } },
        .{ error.UnexpectedArgument, &.{ "board", "post", "--close", "hi" } },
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
        const usage = parsed.board_command.?.usage_error.?;
        try testing.expectEqual(case[0], usage.err);
        try testing.expect(usage.message.len > 0 and usage.help.len > 0);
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

test "board turns take one seat and explain conflicts" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var diagnostic: ?[]const u8 = null;

    const joined = try parseForTest(arena, &.{ "--as", "@amy", "--board=b", "--post-answer", "--", "bob" }, &diagnostic);
    try testing.expectEqualStrings("amy", joined.as.?);
    try testing.expect(joined.post_answer.? == .broadcast);
    try testing.expectEqualStrings("bob", joined.prompt.?.text);
    const prose = try parseForTest(arena, &.{ "--as", "@amy", "--board=b", "--post-answer", "Review the code." }, &diagnostic);
    try testing.expect(prose.post_answer.? == .broadcast);
    try testing.expectEqualStrings("Review the code.", prose.prompt.?.text);
    try testing.expectError(error.UnexpectedArgument, parseForTest(arena, &.{ "--as", "amy", "--board=b", "--post-answer", "bob" }, &diagnostic));
    try testing.expect(std.mem.find(u8, diagnostic.?, "--post-answer=PEER PROMPT") != null);
    try testing.expect(std.mem.find(u8, diagnostic.?, "--post-answer -- PROMPT") != null);
    for ([_][:0]const u8{ "--post-answer=all", "--post-answer=@all" }) |flag| {
        try testing.expect((try parseForTest(arena, &.{ "--to", "amy", flag, "hi" }, &diagnostic)).post_answer.? == .broadcast);
    }
    const direct = try parseForTest(arena, &.{ "--to", "amy", "--post-answer=@bob", "hi" }, &diagnostic);
    try testing.expectEqualStrings("bob", direct.post_answer.?.peer);
    try testing.expectError(error.InvalidPeerName, parseForTest(arena, &.{ "--to", "amy", "--post-answer=", "hi" }, &diagnostic));

    const saved = "Use --board B --to NAME for named peers, or --resume ID directly — not both.";
    const explain = "--explain previews a fresh selection. Pass selection options only.";
    const create = "Run --create-config on its own.";
    for ([_]struct { []const u8, []const [:0]const u8 }{
        .{ saved, &.{ "--as", "amy", "--resume", "session_1", "hi" } },
        .{ saved, &.{ "--to", "amy", "--fork", "session_1", "hi" } },
        .{ saved, &.{ "--to", "amy", "--close", "session_1" } },
        .{ "Choose either --as NAME or --to NAME, not both.", &.{ "--as", "amy", "--to", "bob", "hi" } },
        .{ "--board requires --as NAME or --to NAME on a turn.", &.{ "--board", "b", "hi" } },
        .{ "--post-answer requires a board turn (--as NAME or --to NAME).", &.{ "--post-answer", "hi" } },
        .{ explain, &.{ "--explain", "--board", "b" } },
        .{ explain, &.{ "--explain", "--as", "amy" } },
        .{ explain, &.{ "--explain", "--post-answer" } },
        .{ create, &.{ "--create-config", "--to", "amy" } },
    }) |case| {
        try testing.expectError(error.UnexpectedArgument, parseForTest(arena, case[1], &diagnostic));
        try testing.expectEqualStrings(case[0], diagnostic.?);
    }
}

test "a provider sees only its own board seat" {
    const testing = std.testing;
    var source: std.process.Environ.Map = .init(testing.allocator);
    defer source.deinit();
    const seat_only = [_][]const u8{ "AGENT_BOARD", "AGENT_BOARD_DIR", "AGENT_PEER", "AGENT_SESSION_ID" };
    for (seat_only) |name| try source.put(name, "parent");
    try source.put("AGENT_STATE_DIR", "/state");

    var plain = try childEnv(testing.allocator, &source, null);
    defer plain.deinit();
    for (seat_only) |name| try testing.expect(plain.get(name) == null);
    try testing.expectEqualStrings("/state", plain.get("AGENT_STATE_DIR").?);

    const values: SeatEnv = .{
        .AGENT_BOARD = "b",
        .AGENT_BOARD_DIR = "/s/zig/boards/b",
        .AGENT_PEER = "amy",
        .AGENT_SESSION_ID = "session_1",
        .AGENT_STATE_DIR = "/s",
        .AGENT_BIN = "/bin/agent",
    };
    var seated = try childEnv(testing.allocator, &source, values);
    defer seated.deinit();
    inline for (comptime std.meta.fieldNames(SeatEnv)) |name| {
        try testing.expectEqualStrings(@field(values, name), seated.get(name).?);
    }
}

test "peer state follows the seat and the session's lock" {
    const testing = std.testing;
    const seated: agent.Board.PeerSnapshot = .{ .name = "amy", .active = true, .joined_seq = 1, .harness = .{ .session_id = "s", .provider = "codex" }, .workdir = "/w" };
    var running_peer = seated;
    running_peer.active_run_id = "run_1";
    var left_peer = seated;
    left_peer.active = false;

    for ([_]struct { PeerState, agent.Board.PeerSnapshot, ?inspect.Status }{
        .{ .left, left_peer, .running },
        .{ .closed, seated, null },
        .{ .closed, running_peer, .closed },
        .{ .idle, seated, .idle },
        .{ .running, running_peer, .running },
        // The board still names a run, but nothing holds the session's lock.
        .{ .interrupted, running_peer, .interrupted },
        .{ .interactive, .{ .name = "you", .active = true, .joined_seq = 2, .workdir = "/w" }, null },
    }) |case| try testing.expectEqual(case[0], derivePeerState(case[1], case[2]));
}

test "steer and interrupt take one target and no turn options" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var diagnostic: ?[]const u8 = null;

    const steer = try parseForTest(arena, &.{ "--state-dir", "/s", "--resume", "session_1", "--steer", "--json", "go left" }, &diagnostic);
    try testing.expect(steer.steer and !steer.interrupt and steer.json);
    try testing.expectEqualStrings("go left", steer.prompt.?.text);
    // The flag takes no value, so the next word is the prompt.
    const word = try parseForTest(arena, &.{ "--to", "amy", "--board", "b", "--steer", "sessions-are-text" }, &diagnostic);
    try testing.expectEqualStrings("sessions-are-text", word.prompt.?.text);
    try testing.expect((try parseForTest(arena, &.{ "--to", "amy", "--steer", "-" }, &diagnostic)).prompt.? == .stdin);
    try testing.expect((try parseForTest(arena, &.{ "--to", "amy", "--steer", "--prompt-file", "p" }, &diagnostic)).prompt.? == .file);
    try testing.expectEqualStrings("--x", (try parseForTest(arena, &.{ "--to", "amy", "--steer", "--", "--x" }, &diagnostic)).prompt.?.text);
    try testing.expect((try parseForTest(arena, &.{ "--resume", "session_1", "--interrupt" }, &diagnostic)).interrupt);
    try testing.expect((try parseForTest(arena, &.{ "--board", "b", "--to", "amy", "--interrupt", "--json" }, &diagnostic)).interrupt);
    try testing.expectEqualStrings("--color never", (try parseForTest(arena, &.{ "--harness-args=--color never", "hi" }, &diagnostic)).harness_args.?);

    try testing.expectError(error.MissingPrompt, parseForTest(arena, &.{ "--resume", "session_1", "--steer" }, &diagnostic));
    try testing.expectError(error.MissingOptionValue, parseForTest(arena, &.{ "--harness-args", "--color", "hi" }, &diagnostic));

    for ([_][]const [:0]const u8{
        &.{ "--steer", "hi" },
        &.{"--interrupt"},
        &.{ "--resume", "session_1", "--steer", "--interrupt", "hi" },
        &.{ "--resume", "session_1", "--to", "amy", "--interrupt" },
        &.{ "--resume", "session_1", "--board", "b", "--interrupt" },
        &.{ "--resume", "session_1", "--interrupt", "hi" },
        &.{ "--resume", "session_1", "--interrupt", "--prompt-file", "p" },
        &.{ "--resume", "session_1", "--steer=yes", "hi" },
        &.{ "--resume", "session_1", "--interrupt=now" },
        &.{ "--fork", "session_1", "--steer", "hi" },
        &.{ "--close", "session_1", "--interrupt" },
        &.{ "--as", "amy", "--steer", "hi" },
        &.{ "--to", "amy", "--post-answer", "--steer", "hi" },
        &.{ "--explain", "--interrupt" },
        &.{ "--create-config", "--interrupt" },
        &.{ "--steer", "sessions" },
        &.{ "--interrupt", "board", "list" },
        &.{ "--explain", "--harness-args=x" },
        &.{ "--create-config", "--harness-args=x" },
        &.{ "--close", "session_1", "--harness-args=x" },
        &.{ "roles", "--harness-args=x" },
        &.{ "--close", "session_1", "--router=r" },
        &.{ "--create-config", "--api-key-env=K" },
        &.{ "models", "--router=r" },
    }) |argv| {
        try testing.expectError(error.UnexpectedArgument, parseForTest(arena, argv, &diagnostic));
        try testing.expect(diagnostic != null);
    }
    for ([_][:0]const u8{
        "--model=m",         "--role=r",         "--effort=low",    "--access=full",
        "--provider=agy",    "--workdir=/w",     "--result-file=r", "--output-schema={}",
        "--idle-timeout=1m", "--harness-args=x", "--router=r",      "--api-key-env=K",
        "--secret=s",
    }) |option| {
        for ([_][]const [:0]const u8{
            &.{ "--resume", "session_1", option, "--interrupt" },
            &.{ "--to", "amy", option, "--steer", "hi" },
        }) |argv| try testing.expectError(error.UnexpectedArgument, parseForTest(arena, argv, &diagnostic));
    }
}

test "secret commands parse and refuse secret values on argv" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var diagnostic: ?[]const u8 = null;

    for ([_][]const [:0]const u8{ &.{"secret"}, &.{ "secret", "--help" }, &.{ "secret", "-h" }, &.{ "secret", "set", "--help" } }) |argv| {
        try testing.expectEqual(SecretVerb.help, (try parseForTest(arena, argv, &diagnostic)).secret_command.?.verb);
    }
    const set = (try parseForTest(arena, &.{ "secret", "set", "diffusion" }, &diagnostic)).secret_command.?;
    try testing.expectEqual(SecretVerb.set, set.verb);
    try testing.expectEqualStrings("diffusion", set.name.?);

    const list = (try parseForTest(arena, &.{ "secret", "list", "--json" }, &diagnostic)).secret_command.?;
    try testing.expectEqual(SecretVerb.list, list.verb);
    try testing.expect(list.json);

    const del = (try parseForTest(arena, &.{ "secret", "delete", "diffusion" }, &diagnostic)).secret_command.?;
    try testing.expectEqual(SecretVerb.delete, del.verb);
    try testing.expectEqualStrings("diffusion", del.name.?);

    const prompt = try parseForTest(arena, &.{ "--", "secret" }, &diagnostic);
    try testing.expect(prompt.secret_command == null);
    try testing.expectEqualStrings("secret", prompt.prompt.?.text);

    // Passing a secret value on argv must be rejected with clear guidance.
    try testing.expectError(error.UnexpectedArgument, parseForTest(arena, &.{ "secret", "set", "diffusion", "sk-never-argv" }, &diagnostic));
    try testing.expect(std.mem.find(u8, diagnostic.?, "Do not pass secret values") != null);
    try testing.expect(std.mem.find(u8, diagnostic.?, "sk-never-argv") == null);

    for ([_]struct { anyerror, []const [:0]const u8 }{
        .{ error.UnexpectedArgument, &.{ "secret", "get", "diffusion" } },
        .{ error.UnexpectedArgument, &.{ "secret", "list", "extra" } },
        .{ error.UnexpectedArgument, &.{ "secret", "set", "diffusion", "--json" } },
        .{ error.UnexpectedArgument, &.{ "--state-dir", "/s", "secret", "list" } },
        .{ error.MissingSecretName, &.{ "secret", "set" } },
        .{ error.MissingSecretName, &.{ "secret", "delete" } },
        .{ error.InvalidSecretName, &.{ "secret", "set", "bad/name" } },
        .{ error.UnknownOption, &.{ "secret", "list", "--nope" } },
    }) |case| {
        try testing.expectError(case[0], parseForTest(arena, case[1], &diagnostic));
        try testing.expect(diagnostic != null);
    }
}

test "a turn's document holds the head, then the answer or the failure" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const head: Head = .{ .session = "session_1", .access = .full, .@"resume" = "agent --resume session_1 --access full 'PROMPT'" };
    const opening = "session: session_1\naccess: full\n";
    const next = "resume: agent --resume session_1 --access full 'PROMPT'\n";
    const answer = "Two paragraphs.\n\n```\nanswer:\n```";
    for ([_]struct { layout: Layout, fails: bool = false, late: bool = false, continues: bool = false, stdout: []const u8, stderr: []const u8 = "" }{
        .{ .layout = .document, .stdout = opening ++ "posted: 7\nwarning: Nobody is there.\nanswer:\n" ++ answer },
        .{ .layout = .document, .continues = true, .stdout = opening ++ "posted: 7\nwarning: Nobody is there.\n" ++ next ++ "answer:\n" ++ answer },
        .{ .layout = .document, .fails = true, .continues = true, .stdout = opening ++ "warning: Nobody is there.\nerror: In use.\nstatus: busy\n" ++ next },
        .{ .layout = .answer, .stdout = answer, .stderr = opening ++ "posted: 7\nwarning: Nobody is there.\n" },
        .{ .layout = .document, .fails = true, .stdout = opening ++ "warning: Nobody is there.\nerror: In use.\nstatus: busy\n" },
        .{ .layout = .answer, .fails = true, .stdout = "", .stderr = opening ++ "warning: Nobody is there.\nerror: In use.\nstatus: busy\n" },
        .{ .layout = .document, .fails = true, .late = true, .stdout = opening ++ "warning: Nobody is there.\nerror: In use.\nstatus: busy\nanswer:\n" ++ answer },
        .{ .layout = .json, .fails = true, .stdout = "{\"error\":\"In use.\",\"status\":\"busy\",\"session_id\":\"session_1\",\"access\":\"full\",\"warning\":\"Nobody is there.\"}\n" },
        .{ .layout = .plain, .fails = true, .stdout = "", .stderr = "Nobody is there.\nIn use.\n" },
    }) |case| {
        var stdout: Io.Writer.Allocating = .init(arena);
        var stderr: Io.Writer.Allocating = .init(arena);
        var output: Output = .{ .io = testing.io, .layout = case.layout, .writer = &stderr.writer, .stdout = &stdout.writer, .head = head };
        output.warn(arena, "Nobody is there.");
        if (case.late) output.answer = answer;
        if (case.continues) output.resume_command = "/bin/agent --resume session_1 --access full";
        if (case.fails) try output.fail(error.SessionBusy, "In use.") else try output.writeAnswer(answer, 7);
        try testing.expectEqualStrings(case.stdout, stdout.written());
        try testing.expectEqualStrings(case.stderr, stderr.written());
    }
}

test "announce writes only events, with monotonic ts_ms" {
    const testing = std.testing;
    const io = testing.io;
    const session_id = "session_00000000000000000000000000000000";
    const turn: store.Pending = .{ .run_id = "run_00000000000000000000000000000000", .started_ms = 1, .access = .@"read-only" };
    var owner: store.Owner = undefined;
    const attempt: store.Attempt = .{ .owner = &owner, .pending = turn, .turns = &.{} };

    var plain: Io.Writer.Allocating = .init(testing.allocator);
    defer plain.deinit();
    const plain_out: Output = .{ .io = io, .events = .none, .writer = &plain.writer, .stdout = &plain.writer };
    try plain_out.announce("/s/session.json", session_id, turn, "agent --resume id --access read-only");
    try testing.expectEqualStrings("", plain.written());

    var json_out: Io.Writer.Allocating = .init(testing.allocator);
    defer json_out.deinit();
    const ev_out: Output = .{ .io = io, .events = .action, .writer = &json_out.writer, .stdout = &json_out.writer };
    try ev_out.announce("/s/session.json", session_id, turn, "agent --resume id --access read-only");
    try ev_out.finished(attempt, "agent --resume id --access read-only", null, null);
    var lines = std.mem.tokenizeScalar(u8, json_out.written(), '\n');
    var prev_ts: i64 = 1_700_000_000_000;
    var count: usize = 0;
    while (lines.next()) |raw| {
        var scratch = std.heap.ArenaAllocator.init(testing.allocator);
        defer scratch.deinit();
        const ev = try Json(agent.Event).decode(scratch.allocator(), raw, null);
        const ts: i64 = switch (ev) {
            inline else => |p| p.ts_ms,
        };
        try testing.expect(ts > 1_700_000_000_000);
        try testing.expect(ts >= prev_ts);
        prev_ts = ts;
        count += 1;
    }
    try testing.expectEqual(2, count);
}

test "Sink.onEvent survives a broken stderr writer" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const root = try std.fs.path.join(arena, &.{ try tmp.dir.realPathFileAlloc(io, ".", arena), "zig/sessions" });
    var owner = try store.Owner.create(io, arena, root, .{
        .provider = .claude,
        .transport = .claude,
        .provider_home = "/h",
        .workdir = "/w",
        .model = "sonnet",
        .effort = .low,
    });
    defer owner.deinit();
    var attempt = try owner.begin(arena, .{ .prompt = "hi", .access = .full }, null);

    // Fixed zero-capacity writer always returns error.WriteFailed on flush/write.
    var broken_buf: [0]u8 = .{};
    var broken_stderr: Io.Writer = .fixed(&broken_buf);
    var sink: Sink = .{
        .output = .{ .io = io, .events = .action, .writer = &broken_stderr, .stdout = &broken_stderr },
        .attempt = &attempt,
        .arena = arena,
        .progress = .init(testing.allocator),
    };
    defer sink.deinit();
    try sink.onEvent(.{ .text = .{ .text = "first" } });
    try testing.expect(sink.stderr_lost);
    try sink.onEvent(.{ .text = .{ .text = "second" } });
    try sink.onEvent(.{ .step_ended = .{ .step = 1, .turn = null, .session_total = .{ .input = 1, .output = 2, .reasoning = 0, .cache = .{ .read = 0, .write = 0 } } } });
    try testing.expectEqual(2, attempt.usage.session_total.?.output);
}

test "Signals catches SIGHUP when not ignored and preserves SIG.IGN for nohup" {
    const testing = std.testing;
    var saved_hup: std.posix.Sigaction = undefined;
    std.posix.sigaction(.HUP, null, &saved_hup);
    defer std.posix.sigaction(.HUP, &saved_hup, null);

    // Case 1: SIGHUP is default -> Signals installs handler and cancel triggers.
    const dfl: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.HUP, &dfl, null);
    {
        var sigs: Signals = .{};
        try sigs.install();
        defer sigs.restore();
        try testing.expect(sigs.hup_installed);
        try std.posix.raise(.HUP);
        try testing.expect(try sigs.cancel.isTriggered());
    }

    // Case 2: SIGHUP is ignored (nohup) -> Signals leaves it ignored.
    const ign: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.HUP, &ign, null);
    {
        var sigs: Signals = .{};
        try sigs.install();
        defer sigs.restore();
        try testing.expect(!sigs.hup_installed);
        try std.posix.raise(.HUP);
        try testing.expect(!try sigs.cancel.isTriggered());
    }
}

fn expectJsonRoundTrip(comptime T: type, arena: Allocator, value: T) !void {
    const JsonCodec = agent.codec.Json(T);
    var encoded: Io.Writer.Allocating = .init(arena);
    try JsonCodec.encode(&encoded.writer, value);
    var ws: JsonCodec.Workspace = if (@hasDecl(JsonCodec.Workspace, "init")) .init(arena) else .{};
    defer if (@hasDecl(JsonCodec.Workspace, "deinit")) ws.deinit();
    const decoded = try JsonCodec.decodeWithWorkspace(arena, &ws, encoded.written(), null);
    var reencoded: Io.Writer.Allocating = .init(arena);
    try JsonCodec.encode(&reencoded.writer, decoded);
    try std.testing.expectEqualStrings(encoded.written(), reencoded.written());
}

test "agent board TOON views encode canonically via codec.Toon and round-trip via codec.Json" {
    const testing = std.testing;
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();

    // 1. BoardStatusToon: tabular peers + posters with commas/quotes safely escaped by codec.Toon
    const status_view: BoardStatusView = .{
        .wire = .{
            .board = "collab",
            .head_seq = 5,
            .runner = .{ .pid = 4242, .started_ms = 1, .max_turns = 30 },
            .now_ms = 200_000,
            .peers = &.{
                .{
                    .name = "worker",
                    .state = .idle,
                    .provider = "claude",
                    .model = "claude-sonnet-5-6",
                    .role = "builder",
                    .unread = 1,
                    .committed_through = 4,
                    .last_activity_ms = 100,
                    .session_id = "s1",
                },
                .{
                    .name = "auditor",
                    .state = .running,
                    .provider = "agy",
                    .model = null,
                    .committed_through = 2,
                    .last_activity_ms = 200,
                    .session_id = "s2",
                    .turn_started_ms = 8_000,
                    .last_event_ms = 192_000,
                    .doing = "running Bash: zig build",
                },
            },
        },
        .board_exists = true,
        .message_count = 3,
        .peer_posts = &.{
            .{ .last_post_seq = 4, .last_post_preview = "Done, ready for review" },
            .{},
        },
        .unseated_posters = &.{
            .{ .name = "coordinator", .last_post_seq = 1, .last_post_preview = "Start task, then report" },
        },
    };
    const status_toon = try buildBoardStatusToon(BoardClaimRow, arena, status_view, "");
    try expectJsonRoundTrip(BoardStatusToon, arena, status_toon);
    var status_out: Io.Writer.Allocating = .init(arena);
    try toonLine(&status_out.writer, status_toon);
    try testing.expectEqualStrings(
        \\board: collab
        \\head_seq: 5
        \\messages: 3
        \\active_peers: 2
        \\runner: "active (pid 4242, max-turns 30)"
        \\peers[2]{name,state,provider,model,role,unread,activity,last_post}:
        \\  worker,idle,claude,claude-sonnet-5-6,builder,1,null,"#4 Done, ready for review"
        \\  auditor,running,agy,null,null,0,"3m12s, 8s ago: running Bash: zig build",null
        \\posters[1]{name,last_seq,preview}:
        \\  coordinator,1,"Start task, then report"
        \\
    , status_out.written());

    // 2. BoardReadToon: tabular messages with multiline text, null reply_to vs non-null reply_to, missing_seqs
    const read_records = [_]agent.Board.BoardRecord{
        .{
            .seq = 1,
            .ts_ms = 10,
            .from = "coordinator",
            .body = .{ .message = .{ .to = null, .kind = .brief, .text = "Line 1\nLine 2, with comma" } },
        },
        .{
            .seq = 2,
            .ts_ms = 20,
            .from = "worker",
            .body = .{ .message = .{ .to = "coordinator", .kind = .done, .reply_to = 1, .text = "All good" } },
        },
    };
    const wanted_seqs = [_]u64{ 1, 2, 99 };
    const read_doc = try buildBoardReadToon(arena, "collab", "agent --state-dir /tmp/st", "worker", .{ .seqs = &wanted_seqs }, .{
        .board_exists = true,
        .records = &read_records,
        .total_matches = 2,
        .cursor = 2,
        .head_seq = 2,
    }, true);
    try expectJsonRoundTrip(BoardReadToon, arena, read_doc);
    var read_out: Io.Writer.Allocating = .init(arena);
    try toonLine(&read_out.writer, read_doc);
    try testing.expectEqualStrings(
        \\board: collab
        \\messages[2]{seq,from,to,kind,reply_to,replied,text}:
        \\  1,coordinator,all,brief,null,null,"Line 1\nLine 2, with comma"
        \\  2,worker,coordinator,done,1,null,All good
        \\missing_seqs[1]: 99
        \\cursor: 2
        \\
    , read_out.written());

    // 3. BoardHomeToon, BoardListToon, BoardWaitTimeoutToon, BoardPostToon, BoardLeaveToon, BoardError
    const home_doc: BoardHomeToon = .{
        .bin = "~/bin/agent",
        .description = "Coordinate multiple agents through append-only message boards",
        .boards = &.{.{ .name = "collab", .messages = 3, .active_peers = 2, .state = .open }},
        .help = &.{ "run `agent board read --board <name>`", "run `agent board --help` for all commands" },
    };
    try expectJsonRoundTrip(BoardHomeToon, arena, home_doc);
    var home_out: Io.Writer.Allocating = .init(arena);
    try toonLine(&home_out.writer, home_doc);
    try testing.expect(std.mem.find(u8, home_out.written(), "boards[1]{name,state,messages,active_peers}:\n") != null);

    const list_empty: BoardListToon = .{ .boards = &.{}, .note = "0 boards found under '/tmp/st'", .help = "run post" };
    try expectJsonRoundTrip(BoardListToon, arena, list_empty);
    var list_out: Io.Writer.Allocating = .init(arena);
    try toonLine(&list_out.writer, list_empty);
    try testing.expect(std.mem.find(u8, list_out.written(), "boards: []\n") != null);

    const wait_doc: BoardWaitTimeoutToon = .{
        .wait = "timed out (0 matching messages arrived)",
        .board = "collab",
        .cursor = 0,
        .head_seq = 2,
        .help = "run wait --after 0",
    };
    try expectJsonRoundTrip(BoardWaitTimeoutToon, arena, wait_doc);
    var wait_out: Io.Writer.Allocating = .init(arena);
    try toonLine(&wait_out.writer, wait_doc);
    try testing.expect(std.mem.find(u8, wait_out.written(), "cursor: 0\nhead_seq: 2\n") != null);

    const post_doc: BoardPostToon = .{ .seq = 2, .to = "worker", .kind = .answer, .reply_to = 1 };
    try expectJsonRoundTrip(BoardPostToon, arena, post_doc);
    var post_out: Io.Writer.Allocating = .init(arena);
    try toonLine(&post_out.writer, post_doc);
    try testing.expectEqualStrings("seq: 2\nto: worker\nkind: answer\nreply_to: 1\n", post_out.written());

    const leave_doc: BoardLeaveToon = .{ .status = .left, .board = "collab", .peer = "worker", .seq = 6, .reason = "done" };
    try expectJsonRoundTrip(BoardLeaveToon, arena, leave_doc);
    var leave_out: Io.Writer.Allocating = .init(arena);
    try toonLine(&leave_out.writer, leave_doc);
    try testing.expectEqualStrings("status: left\nboard: collab\npeer: worker\nseq: 6\nreason: done\n", leave_out.written());

    const err_doc: BoardError = .{ .@"error" = "unknown flag '--since'", .help = "Valid flags: --after" };
    try expectJsonRoundTrip(BoardError, arena, err_doc);
    var err_out: Io.Writer.Allocating = .init(arena);
    try writeBoardUsageError(&err_out.writer, false, err_doc.@"error", err_doc.help);
    try testing.expectEqualStrings("error: unknown flag '--since'\nhelp: \"Valid flags: --after\"\n", err_out.written());
}
