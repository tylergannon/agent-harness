# Sprint 0025 (Claude draft): Run a playbook with `agent orchestrate`

Chapter: `CHAPTER-0002` - [The headless Zig harness](../../chapters/CHAPTER-0002-headless-zig-harness.md)

Intent: [SPRINT-0025-INTENT.md](SPRINT-0025-INTENT.md)

## Pyramid index

- L0: `agent orchestrate PLAYBOOK` runs a playbook of the size of [the planning one](SPRINT-0025-PLAYBOOK.yaml) to the end, with real models, and each seat uses only bare `agent`, `tell`, `watch` and the gate's signal.
- L1: One host process starts every turn as a child `agent` turn, owns the team's state in memory, answers seats over one socket and appends one stream file. The board code is not touched and is deleted next sprint.
- L2: [The slice](#the-slice) · [Design](#design) · [Core changes](#core-changes) · [Work order](#work-order) · [Live proof](#live-proof) · [Left out](#left-out) · [For Tyler](#for-tyler)

## The slice

Everything in "What has been decided" is in, at its plainest:

- A playbook with roles, ordered steps, workers, watchers and one gate per step. The gate is a model or a person.
- The gate loop: workers finish, the gate gets a turn, "not yet" plus its reason goes back to the same worker sessions, "done" starts the next step.
- A named role keeps its session across steps.
- Four things a seat can run: bare `agent`, `agent tell [NAME] 'text'`, `agent watch`, and for a gate `agent done ['text']` or `agent not-yet 'reason'`.
- One stream per team.

If the sprint has to shrink, cut watchers and `watch` and keep the rest. Nothing else in the list can go without the gate loop no longer running.

## Design

**The playbook file.** The same shape as the planning playbook: `goal`, `roles` (name, model, charter), `steps` (name, gate, optional watchers, workers with an optional `writes` path). A gate is either a model with a charter or a person's name. The model field goes through the selection the CLI already has, so `fable` and `sol` mean what they mean everywhere else. `writes` is only shown to the seat as "your output"; the host does not check it.

The file format is a question for Tyler (see below). My plan is JSON, read into a typed struct with `Json(T)`, because the Zig build has no YAML reader and the codec's TOON side only writes.

**The host.** `agent orchestrate PLAYBOOK` stays in the foreground until the last step is done.

- It starts each seat's turn as a child process of its own executable, a normal turn with `--events`, and resumes the same session for that seat's later turns. This uses the stdout document and the event stream as they already are, lets the core keep owning sessions and locks, and makes cancelling a seat the same as stopping a child.
- All team state (roster, current step, what each seat is doing, what each seat has already been shown) lives in one struct in the host, behind one mutex. Child event readers and seat requests are concurrent `std.Io` tasks that take that mutex. Nothing about the team is stored except the stream.
- The stream is one JSONL file in a team directory under the state root, appended only by the host: what each seat ran and said (from its events), every `tell`, every verdict, every step change. The host also prints it as plain lines on its own stdout, which is how the person running it follows along.
- Nothing survives the host stopping in this slice. The stream file stays to be read and the seats' sessions stay saved in the core, so a person can pick one up by hand. Stopping the host stops the running turns.
- If a seat's turn fails, the host stops the run and names the seat and its session. No retry.

**How a seat reaches the host.** The host sets two variables in each turn's environment: the team directory and the seat's name. A seat's `agent` call that finds them connects to a Unix socket in the team directory, sends one request, prints the reply as plain text and exits. The seat's name in the request is the whole of its identity. With the variables set, bare `agent` shows the seat view in place of the home view; without them, `tell`, `watch`, `done` and `not-yet` say there is no team here.

Claude and Codex exec both pass a turn's environment to the tools they run (`providers/claude.zig:77`, `providers/codex.zig:85`), and `sol` resolves to Codex exec, so the proof's seats need nothing more. On `codex-app-server` tools run in a shared daemon and do not see a turn's environment (`zig/README.md`, the paragraph on `AGENT_CALLER`); seats on that provider are left out of this slice.

**What the seat sees.** The text the stand-in prints today (`.team/<seat>/team`) is the model: who you are and which step, the goal, your charter, your output, the gate's charter as "done means", who is with you and what each is doing, what happened since you last looked, and the commands you can run. "Since you last looked" is a position per seat in the host's memory.

**Turns in a step.**

- Each worker's prompt is that view. On "not yet" its next prompt is the gate's reason.
- Each watcher gets a turn at the start of the step, prompted with its view. `agent watch` blocks until a worker in the step has done something and prints it, or returns after about a minute with "nothing new", so it fits inside a provider's shell-tool limit. Once the step is done it says so, and the watcher ends its turn. What a watcher says at the end of a turn goes to the stream and nowhere else.
- When every worker's turn has ended, the gate's turn starts with its charter, each worker's final answer and output path. A model gate keeps one session for the step and signals by running `agent done` or `agent not-yet 'reason'`. If its turn ends with no signal, the host asks once more, then stops the run.
- A person gate: the host prints that it is waiting for that person and the exact command line for each answer. Text given with `done` goes to the stream, so the next step's seats see it under "since you last looked". A step may have a person gate and no workers.

**`tell`.** The host writes it to the stream. With a name, the host steers that seat's running turn through the control client the core already has. If the provider refuses, or the seat has no turn running, the text is put at the front of that seat's next prompt. Seats never steer anyone themselves.

## Core changes

- `options.zig`, `main.zig`, `turn.zig`: the `orchestrate` command, and the seat commands when the two variables are present.
- `turn.zig`, `agent/ws.zig`: carry the two variables into a seat's provider environment, and strip them from turns a seat starts on its own, the way the board variables are handled now.
- Not needed: `--detach` stays as it is, because the host is the parent of every turn. The rule that a hosted agent cannot steer (`turn.zig:505`) stays, because only the host steers.
- New code sits beside the board code, not on it. No board file changes.
- README: one short section and the feature-grid row.

## Work order

1. Playbook type and reader. Host runs one step with one Claude worker and a person gate, stream on stdout. Run it live before going on.
2. Seat side: the socket, the seat view, `tell` with steering and the next-prompt fallback.
3. Model gate, `done` and `not-yet`, the "not yet" round in the same sessions, several workers, several steps with sessions kept.
4. Watchers and `watch`.
5. A Codex exec seat: bare `agent` from its shell, and a `tell` arriving as its next prompt.
6. The live proof, then the README.

Each item is run by hand against real models when it is built; later items build on what was seen working.

## Live proof

Run the real next job with it: plan sprint 0026, the removal of the board feature and the rewrite of its three skills. The playbook is the planning playbook with the goal changed: a Claude planner and a Codex planner, the librarian watching, a model gate on drafting and critique, Tyler as the gate on decisions, an author and a scope-cop for synthesis.

Watching the host's output and the stream, the person running it must see:

- both planners write their drafts, using only the seat commands;
- the librarian `tell` the Claude planner while its turn is running, and the planner act on it; a `tell` to the Codex planner arrive as its next prompt;
- a gate say "not yet" and the same worker sessions take the reason and fix it;
- the planners in the critique step still knowing what they wrote in drafting;
- the run wait for Tyler and continue on his `done`;
- a finished `docs/sprints/SPRINT-0026.md`.

If no gate happens to say "not yet" in that run, run a second, short playbook whose gate has a real reason to. Evidence is the stream file and the playbook, linked from `SPRINT-0025-EVIDENCE.md`.

## Left out

- Deleting the board feature and its skills. That is sprint 0026, after Tyler has seen this run. Until then both exist and do not know about each other.
- Restarting a stopped run.
- A skill for seats. The seat view is the instruction.
- Worktrees per seat, checks on `writes`, running steps side by side, retries, time limits beyond the existing idle timeout.
- Antigravity and `codex-app-server` seats. A seat on Codex exec works but takes a `tell` only as its next prompt.
- Any link to the 0024 home view outside a team.
- JSON output from seat commands. They print plain text for the agent that ran them.

## For Tyler

1. **Playbook format.** JSON costs nothing to read and validate but charters become long one-line strings. YAML reads the way the planning playbook does but needs a YAML reader written or brought in. I plan JSON; say if the file must be YAML.
2. **The gate's signal.** I plan two commands, the same for a model and a person. The other way is for a model gate to answer with a typed verdict at the end of its turn, which needs no command but makes the person's path a separate one.
3. **A person's `done` carrying text** as the way Tyler's answers reach the next step. The other way is for him to write a file and name it.
4. **Board removal next sprint, not this one**, and planned by the proof run.
5. The success criterion's "nothing beyond bare `agent`, `tell` and `watch`" leaves out the gate's two commands. I have read it as including them.
