# Handoff: mailbox delivery for agent teams

Written 2026-12-27 by the session that built the prototype. Tyler's words are quoted; everything else is that session's account. Tyler said: "I think we're almost ready to take action on this information but not exactly there yet."

## Where things are

| What | Where | State |
|---|---|---|
| Mailbox prototype (Zig) | this worktree, `/home/tyler/src/agent-harness/.claude/worktrees/gifted-hodgkin-759956`, branch `claude/gifted-hodgkin-759956`, base `6616de9` | **uncommitted**; `just zig-check` passed (255 tests, both modes) |
| Sprint 0025 plan and drafts | the other worktree, `/home/tyler/src/agent-harness/.claude/worktrees/agent-interplay-handoff-9a2144`, under `docs/sprints/` | uncommitted; third version passed its gate; **Tyler has not approved it** |
| Hand-run stand-in (`.team/`) | that other worktree, ignored through a `.team/` line in the main checkout's `.git/info/exclude` | delete both when the plan is settled |
| Original session | `local_f5662384-727d-4978-bfe7-063095a835af` (this one was forked from it) | has the same history up to the fork |
| Live-run scripts and outputs | `/tmp/claude-1000/-home-tyler-src-agent-harness--claude-worktrees-gifted-hodgkin-759956/be73b28b-cd91-4361-ad19-beab900e2851/scratchpad/live` | may be cleared; `run-mid.sh` and `run-end.sh` there show the trial shape |

Built binary with the prototype: `zig/zig-out/bin/agent` in this worktree. Rebuild: `(cd zig && zig build)`, about 6 seconds. AGENTS.md still applies: talk to other agents only through the Zig `agent` binary; proof is a live run you watch, not tests.

## The idea

Tyler: "This could be a super important primitive for us. Find out what our options are for injecting messages into the session via some plugin hooks."

A harness hook can put text in front of the model at the seams of a turn. So a teammate's message can be a file in a folder, and the harness itself delivers it:

```
prompt → model → tool → model → tool → model writes final answer → turn ends → idle
               ↑              ↑                                  ↑            ↑
           mailbox        mailbox                            mailbox     host starts
                                                        (holds it open)   next turn
```

## What the prototype is

- `zig/src/cli/mailbox.zig` (new, 189 lines): `teammates`, `send`, `drain`, `hookCommand`, `eventName`, `reply`, `tell`, one test.
- `agent --mailbox DIR …` on a turn: DIR is that seat's mailbox; the folders beside it are its teammates. The launcher sets `AGENT_MAILBOX` for the harness, drops an inherited one (so a turn a seat starts is not that seat), and puts its own folder first on `PATH`.
- `agent tell NAME 'text'` inside such a turn writes a `.msg` file into `../NAME`. One argument tells everyone. Outside a mailbox turn `tell` is still the start of a prompt.
- `agent plugin mail claude|codex|agy` is the hook: it drains the mailbox and answers in that harness's format.
- The launcher switches the hook on per run, nothing installed:
  - Claude: `--settings` JSON with `PostToolUse` and `Stop` hooks (`providers/claude.zig`).
  - Codex exec: `-c hooks.PostToolUse=…`, `-c hooks.Stop=…`, plus `--dangerously-bypass-hook-trust` (`providers/codex.zig`).
  - Antigravity: `.agents/hooks.json` in the generated agent's temp root with `PreInvocation` and `Stop`, and `inheritCustomizations` set to true for mailbox turns (`providers/agy.zig`).
- `--mailbox` is refused on codex-app-server and Pi.
- Not done: README feature grid, changelog, help text beyond one `--mailbox` entry.

## What was seen live (real models, through this binary)

- **Mid-task, all three:** a writer documented four source files one at a time; a librarian on another harness held two house rules and told the writer with `agent tell`. Each writer's `NOTES.md` ended with the required line and carried the 64 KiB number with its source line. Pairs: Claude writer (Haiku) with Codex librarian (Sol); Codex writer with Claude librarian; Antigravity writer (Neon) with Claude librarian.
- **Usage:** every librarian ran bare `agent tell`, read the usage line with its teammate list, and got the real call right first time.
- **End of turn, all three:** a no-tool seat writing five sentences was told to add two more as it finished, and did. On Antigravity it is not certain which hook delivered.
- **Before the wrapper change, Antigravity failed:** the hook loaded and never ran while `inheritCustomizations` was false.

## What Tyler has decided or said

- Steering is not needed for teams. "you need to think about what steering really really needs to do. Yeah there is the super odd case where you need to interrupt a seven-years-long build process. But we don't even really have any agents doing that right now." `--interrupt` stays as it is.
- Idle seats: "okay so yeah so we need our host to know whether the agent is active. ✅"
- Scope: "I think we're mainly concerned with owned claude sessions."
- Codex trust: installing our hook once as a plugin and approving it once is fine. "if it's a one-and-done, per host, that's entirely acceptable." So the bypass flag should go.
- Delivery must stay simple: "rather than creating super complex synchronization logic and mutexes and shit, you should be able to do something really simple, that gives some milliseconds towards determining that the session is truly idle and is not going to passively collect the message. Another easy primitive could be that the same loop used to restart sessions for other reasons (ended early, etc) could check for outstanding messages. … you don't need complicated synchronization logic, if you design the message delivery logic in concert with the session startup logic, so that they just don't have room to race with one another."
- Plans describe the finished feature, not how to build it (said about the sprint plan; applies here too).

## Research Tyler asked for and has not got yet

1. **Antigravity inheritance.** "Try again. Gather more information. This smells like incomplete intelligence gathering." Find out:
   - exactly what `inheritCustomizations: true` loads, and what was loaded in a real run on Bob;
   - why our launcher seals the generated agent (the only comment in the code is about not bringing in the user's MCP servers);
   - whether the hook can run without inheritance. Leads: the binary's agent-definition fields include `hooks`, `plugins`, `skills`, `rules`, `mcpServers`, `inheritScopes`, `inheritMcp`; one guess at an inline `hooks:` value made agy reject the whole definition ("unknown agent … no custom agents are available"); `--settings` with inline hooks is untried; `agent plugin install agy` already installs a hooks plugin.
2. **What our CLI reports when a stop hook holds a turn open.** "This smells like incomplete research, and also it smells like something that should be labeled as 'implementation quirks' not as an obstacle per se. I think you just need to map out this behavior properly so that we can design additional checks at the end of development to help validate for correctness." Known so far: in the Codex end-of-turn run `answer:` held only the two sentences written after the hook, and the first five were only in the event stream; Fable reported the same on Claude, though in one Claude run the model rewrote everything. Map it per harness: `answer:`, the events, the saved session, `--output-schema` turns.
3. **Codex without the bypass.** Design the one-time install and review, and confirm a reviewed hook runs for a headless seat.
4. **The simple delivery and start-up design** in Tyler's words above: when a message is dropped, how the host tells "working, will pick it up" from "idle, start a turn", with no room to race.

## Corrections to keep

- **Withdrawn:** "hook messages carry less authority". It came from one Haiku run whose prompt said "That is the whole job" and never mentioned teammates; the rerun changed two things at once. Tyler: "This feels like a false experiment." What holds: the message was delivered and read in every run, and seats whose prompt said teammates may write acted on it.
- Costs are implementation quirks to map and check, not obstacles.

## Not tried

Resumed sessions with `--mailbox`; read-only access; interactive or native sessions; text injected while a Claude subagent runs (Fable saw it go to the subagent only); two hooks draining at once; long messages.

## How this meets the sprint plan

The sprint 0025 plan (other worktree) still says a `tell` interrupts a running turn where the provider allows and is otherwise the next prompt, limits seats to Claude and Codex exec, and has an unconfirmed "nobody is left asleep" wake rule. The mailbox changes all three: one delivery for every seat, Antigravity seats become possible, and the stop hook removes the "just missed its turn" case. The plan has not been updated, and Tyler has not approved it.

The last question put to Tyler, unanswered: finish the prototype for a pull request, commit it as is, or rework the plan around it.
