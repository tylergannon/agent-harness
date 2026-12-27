# Sprint 0025: Run a playbook with `agent collab`

Chapter: `CHAPTER-0002` - [The headless Zig harness](../chapters/CHAPTER-0002-headless-zig-harness.md)

## Pyramid Index

- **L0** — A session starts a collab from a playbook and a team of real models finishes it. It is lightweight, legible, observable, manageable and simple, and a member almost never types anything.
- **L1**
  - [Who needs to hear what](#who-needs-to-hear-what): the walk the design comes from.
  - [What the finished feature looks like](#what-the-finished-feature-looks-like): the playbook, a member, the starting session.
  - [What to prove](#what-to-prove): real runs, in order.
- **L2** — [Not in this sprint](#not-in-this-sprint) · [what was found about each harness](../../HANDOFF-mailbox.md) · [the earlier plan's drafts](drafts/SPRINT-0025-DECISIONS.md)

## Why

`agent board` works, but it has 14 commands and coordinators fumble its flags. It goes away once this has run live. Tyler's goal for the replacement: "being able to run a playbook, in a lightweight and highly legible, observable, manageable, and simple, way." The members are collaborating, so the feature is `collab`; the playbook is the shape of the collaboration.

Nothing from the earlier board, plan or prototype is a requirement. This plan says what the finished feature looks like and what must be seen working. How to build it is the builder's call.

## Who needs to hear what

The host starts every member's turn. So without anyone typing, it knows who each member is, its role and step, who it watches, who is working and who has stopped, what each one is running and writing, and whether the gate is deciding. When a member calls in, the host knows which member it is. The one thing it cannot know is why a turn ended: done, stuck and gave up look the same, and the gate sorts that out.

The host handles these alone:

| What happens | Who hears |
|---|---|
| A step starts | Every member in it, as its first prompt |
| A worker does something | Its watchers, and the picture |
| A worker's turn ends | The gate, once every worker has stopped |
| A watcher's turn ends | Nobody; it goes to the stream |
| The gate says done | The next step's members, and the starting session |
| The gate says not yet | That step's workers, then their watchers |
| Words arrive as their reader is stopping | The reader; nothing is lost or a step late |
| A turn crashes or goes silent | The starting session; the run stops |
| The gate is the starting session, or the run ends | The starting session |

A result is never sent by command. It is the turn's last words, and the role decides where they go: a worker's to the gate, a watcher's to the stream, a gate's are the verdict.

Only a member can report these, and the host picks the audience from the speaker's role:

| What happens | Who hears |
|---|---|
| A worker changed something others depend on | The rest of the step |
| A watcher has an objection or something useful | The workers it watches; the gate sees it when judging |
| A worker answers a watcher back | The step, the watcher included |
| The starting session drops in | The step |

A name narrows any of these to one member. It is never required.

## What the finished feature looks like

### The playbook

A JSON file with a goal, roles and ordered steps. No loops and no conditions.

- A role has a name, a model and a short plain charter.
- A step has workers, optional watchers and exactly one gate. Each worker has a one-line task for the step.
- A gate has a charter, which is the step's definition of done. It is a model, or it is the starting session.
- A role keeps its session from step to step. A gate starts fresh each step.
- A playbook with a mistake in it is refused before any model is called.

### A step

- Workers and watchers start together. Each one's first prompt is the picture below, so nobody runs a command to learn its job.
- A member with nothing to do stops. It is woken when there is something for it. That is the whole rule, for workers and watchers alike.
- When every worker has stopped, the gate looks at the work, each worker's last words, and what was said in the step. It answers done, or not yet with a reason. Not yet goes back to the same workers in the same sessions. Done starts the next step.
- A watcher is woken when the workers it watches have done more since it last looked. Watchers never hold a step up.
- Only words said on purpose wake a stopped member. A turn's last words wake nobody but the gate, so two members cannot keep waking each other.
- If words wake a worker while the gate is deciding, the gate looks again when that worker stops.

### A member

A member's `agent` knows it is inside a collab and who is calling. There are no flags or folders for identity, team or step, and the options a member sees are the ones that fit its role.

Plain `agent` shows the picture:

```
you: scope-cop, watching builder
step: 2 of 3 "build"
goal: docs/sprints/drafts/SPRINT-0026-INTENT.md
charter: Speak up when the work takes on anything the definition of done does not need.
done means: The feature runs live against a real model.
team[2]{name,role,state,doing}:
  builder,worker,working 4m,editing collab.zig
  gate,gate,waiting for builder,""
latest[3]{at,who,what}:
  14:02,builder,ran `zig build` (failed)
  14:03,builder,"said: the fold stays, the picture needs it"
  14:05,gate,"not yet: no live run shown"
help[2]:
  agent say 'words'    your team hears it; put @builder in the words to reach only builder
  Stop when you have nothing to add. You are woken when builder has done more.
```

`agent say 'words'` is the one thing a member types on purpose. The host sends the words to whoever the speaker's role says should hear them, and answers with what it did:

```
heard by: builder (working; sees it after its current command)
          caller-2 (had stopped; woken)
gate: will look again when caller-2 stops
```

A working member receives the words without asking, after its current command, and a turn does not end with words unread. A worker can finish a step without typing anything.

A member can still start an agent of its own with `agent`. That agent is not the member. Limiting this by role is for later.

### The starting session

`agent collab` belongs to the session that starts the work.

- `agent collab start FILE` starts the run in the background and returns at once, saying where the stream is.
- `agent collab` shows the same picture a member sees, plus anything waiting on this session.
- `agent collab say 'words'` drops in on the current step.
- `agent collab done 'text'` and `agent collab not-yet 'reason'` answer a step whose gate is this session. The session reads the work and asks its human in its own app first if it needs to.
- `agent collab stop` ends the run. When a run ends, nothing is left running.

The session never polls. It is woken when a step is waiting on it and when the run ends, in whatever way its app allows.

Everything that happens goes to one stream of plain lines a person can follow. The picture is made from it.

### The plugin

Each native app gets one plugin, named Agent Harness, that covers everything this project plugs in: session presence today, and delivering a team's words into a working turn. There is no second plugin and no hook beside it. A member whose app cannot run it yet is refused before the run starts, with the exact fix.

## What to prove

Run the built `zig/zig-out/bin/agent` on Bob with real models. Follow the stream and read the results directly. Tests passing is not proof. Do these in order and get each working live before the next.

1. **One step, two workers on different apps, a model gate.** See both finish without typing a collab command, the gate wait for both, the gate say not yet with a reason, the same sessions fix it, and the gate say done.
2. **Words.** See a worker's `agent say` reach a co-worker that is mid-task, and wake one that has stopped before the gate decides. See `@name` reach only that member. See the speaker told what happened.
3. **A watcher,** on the third app. See it woken when the workers move, object with `agent say`, a worker act on it, and the gate shown the objection.
4. **Two steps.** See a role in both still know what it did in the first.
5. **The starting session as a gate,** from Claude Code, Codex and Antigravity. See the idle session woken, answer, and woken again when the run ends.
6. **Plan sprint 0026 with it.** Sprint 0026 removes the board and rewrites its three skills. Use a playbook the size of [the one this sprint was first planned with](drafts/SPRINT-0025-PLAYBOOK.yaml), started from a Claude Code session in Claude Desktop, and finish with a plan Tyler accepts.

Checks from the harness research, for the end:

- A worker's last words, as shown to the gate, hold everything it wrote in that turn on every app, including when words arrived as it was stopping.
- Words that arrive as a gate is giving its verdict are neither swallowed nor lost.
- A member on Antigravity still receives words on its second and later turns.
- A member on Codex is refused, with the fix, when the plugin's hooks are unapproved or changed.

Then put a quickstart and a feature-grid row in the README and open one pull request into `main`, with what was run and what was seen in its description.

## Not in this sprint

- Removing the board and its three skills. That is sprint 0026.
- Words to the whole team at once, or to the person watching. Tyler: open to it, deferred until there is a use.
- A lead or orchestrator member, and limits by role on starting other agents.
- Anything for viewing a playbook. The app a person is already in can draw it.
- Recovering a run whose host stopped, a worktree per member, retries, and time limits beyond the existing idle timeout.
- Go and Rust.
