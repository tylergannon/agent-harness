# Sprint 0025: Run a playbook with `agent orchestrate`

Chapter: `CHAPTER-0002` - [The headless Zig harness](../chapters/CHAPTER-0002-headless-zig-harness.md)

## Pyramid Index

- **L0** — A person writes a short playbook, an agent session starts it with `agent orchestrate`, and a team of real models finishes it. Each seat uses only bare `agent`, `tell` and `watch`.
- **L1**
  - [What the finished feature looks like](#what-the-finished-feature-looks-like): the playbook, a run, a step, a seat, the caller.
  - [What to prove](#what-to-prove): three real runs, in order.
- **L2** — [Warnings from the planning run](#warnings-from-the-planning-run) · [Not in this sprint](#not-in-this-sprint) · [Open questions](#open-questions) · [the goal](drafts/SPRINT-0025-INTENT.md) · [Tyler's answers](drafts/SPRINT-0025-DECISIONS.md) · [how the plan was reached](drafts/SPRINT-0025-MERGE-NOTES.md)

## Why

`agent board` works, but it has 14 commands and coordinators fumble its flags. Tyler has decided it goes away once a much smaller replacement has run live. This sprint proves the replacement can work. The name `orchestrate` is provisional.

This plan says what the finished feature looks like from outside and what must be seen working. How to build it is the builder's call.

## What the finished feature looks like

### The playbook

A JSON file with a goal, roles and ordered steps. There are no loops and no conditions.

```json
{
  "goal": "Write the orchestration quickstart for zig/README.md.",
  "roles": [
    {"name": "writer", "model": "fable", "charter": "Write the runnable example and how to launch it."},
    {"name": "reader", "model": "sol", "charter": "Check what a seat can do and what each provider supports."},
    {"name": "librarian", "model": "sol", "charter": "Watch the drafts and tell a worker when you have a source reference that helps. Stay quiet otherwise."}
  ],
  "steps": [
    {
      "name": "draft",
      "workers": [
        {"role": "writer", "task": "Draft the example and launch instructions in quickstart-draft.md."},
        {"role": "reader", "task": "Write the seat commands and provider limits in quickstart-notes.md."}
      ],
      "watchers": ["librarian"],
      "gate": {"by": "model", "model": "opus", "charter": "Both files exist and agree with what the built CLI does."}
    },
    {
      "name": "assemble",
      "workers": [{"role": "writer", "task": "Combine both files into a short quickstart in zig/README.md."}],
      "gate": {"by": "caller", "charter": "The quickstart is one you would follow yourself."}
    }
  ]
}
```

- A role has a name, a model and a charter. A model name means what it means everywhere else in the CLI.
- A step has workers, optional watchers and exactly one gate. Each worker has a one-line task for that step.
- A gate has one charter per step. It is a model, or it is the caller: the agent session that started the run. A step whose gate is the caller may have no workers.
- A playbook with a mistake in it is refused before any model is called.

This sprint builds nothing for viewing a playbook.

### A run

`agent orchestrate PLAYBOOK` starts the run in the background and returns at once.

```
$ agent orchestrate quickstart.json
run: 8c1f
stream: /home/t/.agent/zig/runs/8c1f/stream.log
wait for a step that needs you: agent orchestrate 8c1f --wait   (run it in the background)
stop the run: agent orchestrate 8c1f --stop
```

One host process lives for the whole run. It starts every turn and delivers every message. Everything that happens goes to one stream of plain lines that a person can follow:

```
18:41:02 writer ran: zig build
18:41:40 librarian to writer: the quickstart should name the stream file
18:43:41 gate to team: not yet: quickstart-notes.md does not say how a tell reaches Codex
```

A role keeps its session from step to step. A gate starts fresh each step. If a turn fails, the run stops and the stream names the seat and its session. When the run ends, nothing is left running. `--stop` ends it early.

### A step

- Workers and watchers start together. Each turn's prompt is the seat view below, so no seat has to run a command to learn its job.
- When every worker's turn has ended, the gate gets a turn. It is shown its charter and each worker's last report.
- The gate says "done" or "not yet". "Not yet" and its reason become each worker's next prompt, in the same sessions, and then the gate looks again. "Done" starts the next step.
- A watcher's end-of-turn answer goes to the stream and to nobody else. Watchers never hold a step up.

**Completion.** There is no "I'm done" command. A worker's turn ending means "I think I'm done", and that is only an opinion: a worker also stops to ask something, or because a message interrupted it. The gate's verdict is the one completion signal. A model gate gives it as the answer that ends its turn and runs no command. If a gate's answer is not a verdict, the run stops.

**Nobody is left asleep.** While a step is open, a seat whose turn has ended is woken when something is waiting for it.

- A worker is woken by the gate's "not yet", or by a `tell` addressed to it. If that happens while the gate is deciding, the gate looks again once the worker stops.
- A watcher is woken by a `tell` addressed to it, or when a worker in its step has done something since its turn ended. A watcher is never woken by another watcher's activity, so two watchers cannot keep waking each other. That includes workers starting again after a "not yet". It is shown what `watch` would have shown it.
- So a watcher can wait either way: stay in its turn with `watch`, or end its turn and be woken.
- When the step is done, nobody in it is woken any more. A role starts again with the next step it is in.

### A seat

A seat's commands know who is calling. There are no flags for identity, team or step.

- Bare `agent` shows the seat view: who you are and which step, the goal, your charter and task, the gate's charter as "done means", who is with you and what each is doing, what happened since you last looked, what will wake you, and the commands you can run. The stand-in used to plan this sprint printed this view; copy its shape.
- `agent tell 'text'` posts to the team. `agent tell NAME 'text'` also reaches that seat: it interrupts the seat's running turn where the provider allows, and otherwise is its next prompt.
- `agent watch` blocks until a worker in the step has done something and prints it. After about a minute with nothing, it prints "nothing new" and returns.

Outside a run these three say there is no team here, and bare `agent` shows the home view as before.

### The caller

The caller is the agent session that started the run. When a step's gate is the caller, that session is woken with this:

```
waiting on you: step 2 of 2 "assemble"
done means: The quickstart is one you would follow yourself.
writer: Wrote the quickstart under "Running a team" in zig/README.md.
answer with one of:
  agent orchestrate 8c1f --done 'text'
  agent orchestrate 8c1f --not-yet 'reason'
```

It reads the work, asks its human in its own app if it needs to, and runs one of the two lines. Both return at once.

- The text given with `--done` goes to the stream, so the next step's seats see it.
- "Not yet" on a step with no workers leaves the step waiting on the caller, with the reason in the stream.
- When the run ends, the caller is woken once more and told `finished`, or `stopped` with the seat and session that failed.

The caller never polls. How it is woken depends on the app, and the start command prints the instruction that fits. Claude Code and Antigravity wake an idle session when a background command of its own exits, so there the caller runs `--wait` in the background. Codex does not, so there the host starts a turn in the caller's session. [The decisions](drafts/SPRINT-0025-DECISIONS.md) hold what was found for each app. It shows that waking can be done; it does not say how to do it.

## What to prove

Run the built `zig/zig-out/bin/agent` on Bob in a disposable worktree, with real Claude and Codex exec seats. Follow the stream and read the results directly. Tests passing is not proof.

Seen live so far, in the planning run: a `tell` interrupting a Claude turn and a Codex turn, one verdict from an Opus gate, and Claude Code and Codex each woken from idle. Everything below is still to be seen.

1. **The quickstart playbook, with a model gate on both steps.** See:
   - both workers finish using only the seat commands, and the gate wait for both;
   - a blocked `watch` return with something a worker did;
   - a `tell` from the librarian reach the Claude worker while its turn is running, and the worker act on it;
   - a `tell` to the Codex exec worker, whose running turn cannot be interrupted, arrive as its next prompt;
   - a `tell` to a worker whose turn has ended wake it, before the gate decides;
   - a gate say "not yet" and the same sessions fix what it named. If the first drafts pass, run again with a gate that has a real reason to refuse;
   - a watcher whose turn has ended be woken when the workers start again after that "not yet";
   - a worker end its turn early, with a question or after an interruption, and the gate send it back;
   - a verdict from a Codex gate;
   - the writer in the second step still know what it wrote in the first;
   - the quickstart in `zig/README.md` match what the CLI does.
2. **The caller gate from each app.** Start the quickstart playbook, as written above, from a session of Claude Code, of the Codex CLI and of `agy`. In each, see the idle session woken at the second step, read the work and answer, and woken again when the run ends.
3. **Plan sprint 0026 with it.** Sprint 0026 removes the board feature and rewrites its three skills. Write a playbook the size of [the one this sprint was planned with](drafts/SPRINT-0025-PLAYBOOK.yaml): two planners, a librarian, model gates on drafting and critique, the caller as the gate on decisions, an author and a scope-cop for synthesis. Start it from a Claude Code session in Claude Desktop. A run typed at a terminal does not count. See the session woken at the decisions step, ask Tyler through the app's question dialog and answer, the run continue, and a finished `docs/sprints/SPRINT-0026.md` that Tyler accepts as a plan.

Do them in this order, and get each one working live before starting the next. Then put the quickstart and a feature-grid row in the README, and open one pull request into `main` with what was run and what was seen in its description.

## Warnings from the planning run

- **A seat's `agent` must be the same build as the host.** On Bob the installed `agent` can be a different implementation.
- **A `tell` that just misses a turn must not arrive a step late.** It happened here, and the wake rule above is the answer.
- **A message is never delivered twice.** When it is unclear whether a running turn took a `tell`, say so in the stream and do not send it again.
- **A watcher in one step can be a worker in the next.** Its session has to survive the step ending.
- **An agent that a seat starts on its own is not that seat.**
- **A role whose provider cannot be a seat is refused at the start,** with the reason.

## Not in this sprint

- Removing the board feature and its three skills. That is sprint 0026. Until then the board is left as it is.
- Anything for viewing a playbook. A person asks the app they are already in to draw it.
- Recovering a run whose host stopped. The seats' sessions stay saved and can be picked up by hand.
- Hooks that tell a stray host to quit. Add them when a stray host actually bites.
- A skill for seats. The seat view is the instruction.
- A worktree per seat, checks on what a worker wrote, steps side by side, retries, and time limits beyond the existing idle timeout.
- Seats on anything but Claude and Codex exec.
- Go and Rust.

## Open questions

- **The wake rule.** "Nobody is left asleep" is the host's proposal after Tyler asked what wakes a supporting seat that goes idle. Tyler has not confirmed it.
- **The desktop apps.** It is not known whether a session open in the ChatGPT desktop app or the Antigravity desktop app can be woken the way their command-line versions can. Antigravity's wake has been read about and not yet run. Try each where it is installed and record what happens.
