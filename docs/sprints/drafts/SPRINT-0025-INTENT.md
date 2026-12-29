# Sprint 0025 Intent: Run a playbook with `agent orchestrate`

## Seed

Replace `agent board` with a new, much smaller way for agents to work together: `agent orchestrate` (the name is provisional). A person writes a short playbook. The tool runs it as a team. This sprint plans the first slice that works live.

Tyler's words for the bar: "minimal as fuck", and agents should not need five attempts to get the CLI arguments right. He accepts a few extra tokens spent on communication in exchange for simplicity.

## Planning Lanes

Claude (Fable 5.2) and Codex (Sol 6.2). Gemini is off. This planning run is itself carried out by hand in the playbook shape described below; see [the playbook](SPRINT-0025-PLAYBOOK.yaml).

## Context

- `agent board` works (a 14-seat team ran for eight hours) but its surface sprawled: 14 commands, `wait` in four modes, seven message kinds. Coordinators fumble its flags. Tyler has decided the whole board feature goes away once the replacement has run live.
- An independent code review found the mismatch is in the board's stored records and wake rules, not only its commands, and recommended building on the core (one turn, saved sessions, resume, steer, status) rather than on the board code.
- Sprint 0024 (bare `agent` home view for a worktree) is in progress. Sprints 0022 and 0023 made model selection and the one-document stdout contract work.
- No prior sprint covers orchestration. The Go and Rust implementations have a workflow API; this is deliberately not that.

## What has been decided

These came out of a long design conversation with Tyler. Treat them as the design, and say so plainly in your draft if you think one is wrong.

**The playbook.** A small file. It names roles, each with a model and a charter: a short paragraph in plain words describing the job, the way a person would describe their own role. It lists steps in order. Each step has workers, optional watchers and exactly one gate. There are no loops and no conditions in the file.

**How a step runs.**

- Workers do the work. When every worker's turn has ended, the gate gets a turn.
- The gate says "done" or "not yet". "Not yet" and its reason become each worker's next prompt, in the same sessions. "Done" starts the next step. That is the only synchronization.
- Watchers look on while workers work and speak when they choose to. A watcher's end-of-turn answer is delivered to nobody.
- A gate can be a person.
- A named role keeps its session from step to step.
- Everyone in a step is shown the gate's charter, because that is the definition of done.

**The host.** `agent orchestrate` is one running process. It holds the roster and the current step, starts every turn, and keeps one stream per team of everything that happens: what each seat ran and said, messages, gate verdicts. It delivers messages itself.

**What a seat sees.** The commands available depend on who is calling; identity, team and step come from the environment, never from flags.

- Bare `agent` shows the seat its charter, the definition of done, who else is in the step and what they are doing, what happened since it last looked, and the one or two things it can do.
- `agent tell [NAME] 'text'` posts to the team. With a name it also interrupts that seat's running turn where the provider allows, or becomes its next prompt.
- `agent watch` blocks until a seat it watches has done something, then prints it.
- A gate signals done or not yet.

**What is out, on purpose.** Mailboxes, cursors, acknowledgements, message kinds, `--to`/`--cc`, claims, reply barriers, a menu of synchronization kinds, and a workflow language.

## Facts from the code

- Steering into a running turn works on Claude, codex-app-server and Pi. Codex exec and Antigravity cannot take it mid-turn.
- `--events` gives the process that starts a turn that seat's text, tool calls and steps as JSONL.
- `--detach` today refuses to run without a board seat (`zig/src/cli/options.zig:691`).
- A hosted agent is today forbidden from steering another session (`zig/src/cli/turn.zig:505`).
- The board feature is about 8,500 lines under `zig/src/agent/board/` and `zig/src/cli/board/`, plus wiring in `turn.zig`, `options.zig`, `home.zig` and `skill.zig`. Three skills depend on it: `agent-orchestrator`, `agent-boards-peer`, `swarm-seats`.

## Pyramid Index

- L0: Plan the smallest slice of `agent orchestrate` that runs a real playbook with real models.
- L1:
  - The playbook file and how the host runs a step.
  - What a seat sees and can do, chosen by context.
  - What is built on in the core, and what the core needs changed.
  - The live proof.
  - When the board feature and its skills are removed.
- L2: [What has been decided](#what-has-been-decided) · [Facts from the code](#facts-from-the-code) · [Open questions](#open-questions)

## Semantic Index

**Available.** Token cache: `/home/tyler/src/agent-harness-token-cache`. Entrypoint: `/home/tyler/src/agent-harness-token-cache/indexes/069030eaf33bed3f1a02b1d61d0debca9ef51c19b55604d8071e2aaed8bb549c/README.md`, then `registers/coordination/README.md`. Read the entrypoint and follow its routes; do not scan the cache.

Prior art already compared: Claude Code agent teams, Antigravity `/swarm`, Concord MCP, MCP Agent Mail, agent-sync and Gas Town. The simple ones put delivery in the host and leave a participant one move. For the archived Zig prototype use `inspiration/index/README.md`.

## Chapter Context

`CHAPTER-0002`, The headless Zig harness (`docs/chapters/CHAPTER-0002-headless-zig-harness.md`). It is the active chapter and covers composing agents from the Zig CLI. Its Workflow API section describes a different approach (workflows written as Zig code); this sprint does not build that and does not need to settle the difference.

## Recent Sprint Context

- 0022: choose the agent by model, role or caller.
- 0023: a turn prints one document on stdout.
- 0024 (in progress): bare `agent` shows who is working in this worktree, including unread board messages.

## Relevant Codebase Areas

- Core turn, sessions and control: `zig/src/cli/turn.zig`, `dispatch.zig`, `store.zig`, `inspect.zig`, `presence.zig`, `options.zig`, `home.zig`; `zig/src/agent/control.zig`, `process.zig`, `providers/`.
- The board feature, to be removed: `zig/src/agent/board/`, `zig/src/cli/board/`, `zig/src/agent/seat_worktree.zig`.

## Constraints

- Follow `AGENTS.md`. In particular: done means the real binary is seen working against real models on a real task, observed directly and not by an automated check. Build the working path before edge cases. Zig 0.17.1, `std.Io` first, closed tagged unions, no defensive machinery.
- Only features with a user. If the slice does not need it to run its proof, leave it out and say so.
- Charters and prompts stay short and plain. No pedantic instructions.

## Success Criteria

A person writes a playbook of about the size of the planning one linked above, runs it, and it finishes with real models doing real work, with each seat using nothing beyond bare `agent`, `tell` and `watch`. (The orchestrator wrote this wording; Tyler confirmed it in the decisions step.)

## Open Questions

1. What is the smallest slice worth building first, and what does it leave for later?
2. What exact live run proves it?
3. What does the playbook file look like, concretely?
4. How does a seat's `agent` call learn who it is and reach the host?
5. Where does the team stream live while the host runs, and does anything need to survive the host stopping in this slice?
6. Which changes to the core does the slice need?
7. When is the board feature deleted: in this sprint, or the next?
