# Sprint 0025: Run a playbook with `agent collab`

Chapter: `CHAPTER-0002` - [The headless Zig harness](../chapters/CHAPTER-0002-headless-zig-harness.md)

## Pyramid Index

- **L0** — A session starts a collab from a playbook and a team of real models finishes it. It is lightweight, legible, observable, manageable and simple, and a member almost never types anything.
- **L1**
  - [Who needs to hear what](#who-needs-to-hear-what): the walk the design comes from.
  - [What the finished feature looks like](#what-the-finished-feature-looks-like): the playbook, a step, a member, the user, how every command answers.
  - [What to prove](#what-to-prove): real runs, in order.
- **L2** — [Whose choices these are](#whose-choices-these-are) · [Not in this sprint](#not-in-this-sprint) · [what was found about each harness](drafts/SPRINT-0025-MAILBOX-RESEARCH.md) · [how each app wakes an idle session](drafts/SPRINT-0025-DECISIONS.md)

## Why

`agent board` works, but it has 14 commands and coordinators fumble its flags. It goes away once this has run live. Tyler's goal for the replacement: "being able to run a playbook, in a lightweight and highly legible, observable, manageable, and simple, way." The members are collaborating, so the feature is `collab`; the playbook is the shape of the collaboration.

Nothing from the earlier board, plan or prototype is a requirement. This plan says what the finished feature looks like and what must be seen working. How to build it is the builder's call.

The callers are agents. Every command here is held to the [AXI standard](https://axi.md): compact structured output, small defaults, plain empty states, errors an agent can act on in one step, and no manual to read first.

## Who needs to hear what

The host starts every member's turn. So without anyone typing, it knows who each member is, its role and step, who is working and who has stopped, what each one is running and writing, and whether the gate is deciding. When a member calls in, the host knows which member it is. The one thing it cannot know is why a turn ended: done, stuck and gave up look the same, and the gate sorts that out.

The host handles these alone:

| What happens | Who hears |
|---|---|
| A step starts | Every member in it, as its first prompt |
| A worker does something | The picture, and so its watchers |
| A worker's turn ends | Its watchers; once every worker has stopped, the watchers once more and then the gate |
| A watcher's turn ends | Nobody; it goes to the stream |
| The gate says done | The next step's members, and the user |
| The gate says not yet | That step's workers, then their watchers |
| A message arrives as its reader is stopping | The reader; nothing is lost or a step late |
| A turn crashes or goes silent | The user; the run stops |
| The gate is the user, or the run ends | The user |

A result is never sent by command. It is the turn's last message, and the role decides where it goes: a worker's to the gate, a watcher's to the stream, a gate's are the verdict.

Only a member can report these, and the host picks the audience from the speaker's role:

| What happens | Who hears |
|---|---|
| A worker changed something others depend on | The rest of the step |
| A watcher has an objection or something useful | The workers while any is still working; the gate, always |
| A worker answers a watcher back | The step, the watcher included |
| The user drops in | The step |

A speaker can narrow any of these to one member. It is never required.

## What the finished feature looks like

### The playbook

A JSON file with a goal, roles and ordered steps. No loops and no conditions.

```json
{
  "goal": "Write the quickstart for agent collab.",
  "roles": [
    { "name": "writer", "model": "fable", "charter": "Write what a newcomer needs and no more." },
    { "name": "tester", "model": "sol", "charter": "Run every command you are shown before you believe it." },
    { "name": "scope-cop", "model": "neon", "charter": "Speak up when the work takes on anything the definition of done does not need." }
  ],
  "steps": [
    {
      "name": "draft",
      "workers": [
        { "role": "writer", "task": "Write docs/quickstart.md." },
        { "role": "tester", "task": "Run each command in the draft and say what fails." }
      ],
      "watchers": ["scope-cop"],
      "gate": { "judge": "opus", "done": "Every command in the quickstart was run and its output matches." }
    },
    {
      "name": "accept",
      "gate": { "judge": "user", "done": "The person who asked has read the quickstart and accepts it." }
    }
  ]
}
```

- A role has a name, a model and a short plain charter.
- A step has exactly one gate, and usually workers and sometimes watchers. Each worker has a one-line task for the step. A watcher watches the step's workers.
- A gate's `done` is the step's definition of done. Its judge is a model, or the user.
- A role keeps its session from step to step. A model gate starts fresh each step.
- Members run on Claude Code, Codex and Antigravity.
- A playbook with mistakes in it is refused before any model is called. The refusal names every mistake at once, each with the field and what would be accepted. The help for `start` carries a whole small playbook and the model names, so an agent can write one without reading anything else.

### A step

- Workers and watchers start together. Each one's first prompt is the picture below plus its task, so nobody runs a command to learn its job.
- A member with nothing to do stops. It is woken when there is something for it. That is the whole rule, for workers and watchers alike.
- A watcher is woken when a worker stops, when someone speaks to it, and while the work is still going: often enough to object before the work is finished, and not so often that it is woken to say nothing. A few minutes of work since it last looked is the starting point, to be tuned in the live runs.
- When every worker has stopped, the round closes. Each watcher gets one last look at what it has not seen, and what it says then goes to the gate and wakes nobody. Then the gate looks at the work, each worker's report in full, and the messages sent in the step. It answers done, or not yet with a reason. Not yet goes back to the same workers in the same sessions and starts the next round. Done starts the next step.
- The gate rules once in every round, whatever the watchers say.
- Only a message sent on purpose wakes a stopped member. A turn's last message wakes nobody but the watchers and the gate, so two members cannot keep waking each other.
- If a message wakes a member while the gate is deciding, the ruling is set aside and the gate looks again when that member stops. No step passes while a member woken with a message is still working.
- The picture says which round a step is in. A step whose model gate has said not yet three rounds running waits on the user, which can say what the workers are missing, answer for the gate, or stop the run.

### A member

A member's `agent` knows it is inside a collab and who is calling. There are no flags or folders for identity, team or step, and the commands a member is offered are the ones that fit its role.

Plain `agent` shows the picture:

```
collab: proof3
goal: "calc.py, a command-line calculator that this team would ship: it works, it is tested, and it follows the house rules."
step: build (1 of 2)
round: 1
done_means: "python3 test_calc.py exits 0, and no objection from the reviewer is left unanswered in the code."
you: reviewer
role: watcher
charter: "You hold the house rules, which the workers have not been told: no eval and no exec; a bad expression exits with status 2 and prints one line to stderr, never a traceback. Object, naming the line, when the work breaks one. Say nothing about style."
team[4]{name,role,state,doing}:
  coder,worker,working 0s,starting
  tester,worker,working 0s,starting
  reviewer,watcher,working 0s,starting
  gate,gate,waiting for coder and tester,""
events: 2 of 2
latest[2]{at,who,what}:
  "17:29",collab,proof3 started in ~/work/calc
  "17:29",collab,step build (1 of 2) started
help[4]:
  agent say MESSAGE tells coder and tester while any of them is working, and the gate always
  Stop when you have nothing to add. You are woken when any of coder and tester stops or has done more
  agent say --to NAME MESSAGE reaches only that member
  Everything so far is in ~/.agent/zig/collabs/proof3/stream.log
```

`agent say MESSAGE` is the one thing a member types on purpose. The host sends the message to whoever the speaker's role says should get it, and answers with what it did:

```
heard[2]{name,state,gets_it}:
  builder,working,after its current command
  tester,stopped,woken now
```

In a watcher's last look the answer names the gate instead, since that is who will read the message, and a `--to` there wakes nobody:

```
heard[1]{name,state,gets_it}:
  user,waiting,reads it before it rules
help[1]:
  Every worker has stopped, so writer was not woken. The gate decides whether the workers go again
```

`agent say --to NAME MESSAGE` reaches only that member. The flag works before or after the message. Plain text needs no quotes, so `agent say the build is broken` works. Anything the shell would read needs quotes, and a long message can be piped in.

A working member receives the message without asking, after its current command, and a turn does not end with a message unread. A worker can finish a step without typing anything.

A member's first prompt opens by telling it to expect these messages: to let a teammate put it back on task, tell it something is broken, point out an idea it is missing or remind it of an outcome that is not met, and not to be talked into work its task does not need. A teammate's message reads `Your teammate @tester says: …`. The user's reads `The user says: …` and changes the member's instructions.

A member can still start an agent of its own with `agent 'PROMPT'`. That agent is not the member. Limiting this by role is for later.

### The user

`agent collab` belongs to the session that starts the work. The run calls that session the user: it is who the team works for.

- `agent collab start FILE` starts the run in the background and returns at once with the picture, where the stream is, and how this session is told when it is needed. An open Claude Code or Antigravity session leaves `agent collab wait` running in the background and is woken when it returns. An open Codex session is sent a message. A shell, or a session that ends with its turn, stays in `agent collab wait`.
- `agent collab` shows the same picture a member sees, plus anything waiting on this session. With no run in this directory it says so and shows how to start one.
- `agent collab wait` returns when a step is waiting on this session or the run has ended, with the picture and the commands that answer.
- `agent collab say MESSAGE` drops in on the current step.
- `agent collab done ['TEXT']` and `agent collab not-yet 'REASON'` answer a step that is waiting on this session: one whose gate it is, or one handed to it after three rounds of not yet. The session reads the work and asks its human in its own app first if it needs to.
- `agent collab stop` ends the run. When a run ends, nothing is left running.

The session never polls. It is woken when a step is waiting on it and when the run ends, and what wakes it carries the picture and the commands that answer. A session that missed its wake-up is told at its next prompt. Plain `agent` in a directory with a run going shows the run in one line.

Everything that happens goes to one stream of plain lines a person can follow with `tail -f`. The picture is made from it.

### How every command answers

- Everything is on stdout in the same compact form as the rest of the CLI, errors included. Exit status is 0 for success, 1 for a failure and 2 for a mistake in the command.
- A mistake is fixed in one step. The error says what was wrong and prints the forms that are valid for whoever is asking, a member or the user. An unknown flag is refused, never ignored or sent as part of a message. `--help` on any command prints that command's help and does nothing else.
- Asking for what is already so is not an error. Stopping a run that has ended, or answering a step that is not waiting, says so and exits 0.
- Nothing is said plainly: no run here, nothing said yet, nobody else in the step.
- Lists are short and say how many there are in all. Long text is cut, with its full length and where the whole of it is.
- Where the next step is not obvious, an answer ends with the commands that make sense from there, with real names filled in.

### The plugin

Each native app gets one plugin, named Agent Harness, that covers everything this project plugs in: session presence today, and delivering a teammate's message to a member while it works. There is no second plugin and no hook beside it. A member whose app cannot run it yet is refused before the run starts, with the exact fix.

## What to prove

Run the built `zig/zig-out/bin/agent` on Bob with real models. Follow the stream and read the results directly. Tests passing is not proof. Do these in order and get each working live before the next.

1. **One step, two workers on different apps, a model gate.** See both finish without typing a collab command, the gate wait for both, the gate say not yet with a reason, the same sessions fix it, and the gate say done.
2. **Messages.** See a worker's `agent say` reach a co-worker that is mid-task, and wake one that has stopped before the gate decides. See `--to` reach only that member. See the speaker told what happened.
3. **A watcher,** on the third app. See it woken when the workers move, object with `agent say`, a worker act on it, and the gate shown the objection.
4. **Two steps.** See a role in both still know what it did in the first.
5. **The user as a gate,** from Claude Code, Codex and Antigravity. See the idle session woken, answer, and woken again when the run ends.
6. **A cold start.** A model that has never seen `collab` is told only to run a small team with `agent collab`. See it write a playbook from the help, get through a refused playbook and a mistyped command without outside help, and finish the run.
7. **Plan sprint 0026 with it.** Sprint 0026 removes the board and rewrites its three skills. Use a playbook the size of [the one this sprint was first planned with](drafts/SPRINT-0025-PLAYBOOK.yaml), started from a Claude Code session in Claude Desktop, and finish with a plan Tyler accepts.

Checks from the harness research, for the end:

- A worker's report, as shown to the gate, holds everything it wrote in that turn on every app, including when a message arrived as it was stopping.
- A message that arrives as a gate is giving its verdict is neither swallowed nor lost.
- A member on Antigravity still receives messages on its second and later turns.
- A member on Codex is refused, with the fix, when the plugin's hooks are unapproved or changed.

Then put a quickstart and a feature-grid row in the README, replace the examples in this plan with what the build really prints, and open one pull request into `main`, with what was run and what was seen in its description.

## Whose choices these are

Tyler's, in his words:

- The goal: "being able to run a playbook, in a lightweight and highly legible, observable, manageable, and simple, way."
- The name: "I would suggest `collab` not playbook. What they are DOING is collaborating. The playbook is the shape of the collaboration."
- Members use plain `agent`: "just plain `agent` should detect that you're a member of a collab, and scope the available options based on that." "`agent collab` gets called by the external session who initiates the work."
- Addressing is optional: "you're blindly assuming that agents all have to address a specific agent. There are probably times for that, but it's not ALL THE TIME."
- One plugin: "it should just be the 'Agent Harness' plugin and it should cover all of the behavior that we plug in."
- No folders to type: "I'm not really sure why we have to pass in a mailbox dir. Why does the host not just figure that out?"
- A person's gate goes through the session that started the run, and starting a run does not block it: "Blocking process makes it harder for the calling agent to coordinate with it."
- Idle members: "What if one of them goes idle? Something needs to wait it back up, right?"
- Delivery stays simple: "you don't need complicated synchronization logic, if you design the message delivery logic in concert with the session startup logic, so that they just don't have room to race with one another."
- The CLI is checked against the AXI skill.
- What a member is told about messages: "our collab agents should be getting specific instructions at the very top of their task, that's like 'Watch out for steering messages from your team; don't let them bully you into scope creep but do allow them to help by putting you back on task, notifying you of broken stuff or of relevant ideas you seem to be missing, and reminding you of expected outcomes that have not been met'." And how a message reads: "Your teammate @researcher says: ..."
- What one member sends another is a message, never "words": "let's call it 'steering message' or 'advice' or honestly anything that actually talks about what words. that is a badly generic term." A worker's last message of a turn is its report.
- The session that starts a run is the user, everywhere: "Why are we calling it 'Whoever started this run' why not just call it Tyler or 'the user'". The playbook's gate setting is `"judge": "user"`.

The planning agents', which Tyler has seen and let pass: a role keeps its session and a gate starts fresh; a failed turn stops the run; the host picks the audience from the speaker's role; `agent say`; a watcher is woken instead of sitting in a blocking watch command; only a message sent on purpose wakes a stopped member. JSON on disk is here too, with his words: "JSON is a horrible language for communicating with humans." He then cut the playbook viewer and let JSON stand.

The planning agents', which Tyler questioned: a worker's turn ending is only its opinion, and the gate's verdict is the one completion signal. Tyler: "I'm not sold. What do we say about all of the supporting characters? What if one of them goes idle?" The rule that a stopped member is woken when there is something for it was the answer, and he let the design that keeps the gate's verdict pass. He has not said he is sold.

New in this rewrite, and not yet seen by Tyler:

- **`--to NAME` instead of `@name` in the message.** A flag can be checked: a wrong name is refused with the team's names. A name inside the message cannot be told from ordinary text such as `@import`.
- **A last look for watchers before the gate,** once per round, with what they say going to the gate. Otherwise a gate can say done while a watcher's objection is still being written. It replaces "watchers never hold a step up", which was an earlier agent's rule and not Tyler's.
- **A cold start is one of the proofs.** It is the direct test that the commands teach themselves.

Added while building, from what the live runs showed, and not yet seen by Tyler:

- **A step is handed to the user after three rounds of not yet.** The agreed plan had the round number in the picture "in place of a cap on rounds". In the first two-step live run a model gate and a worker went 46 rounds on a step neither could finish: the worker had deleted the one thing the gate was asking for. Nothing stops the run at three. The session that started it is asked, and one sentence from it ended the same case in one more round.
- **An open Codex session is told by message.** A background command's exit wakes an idle Claude Code or Antigravity session. It does not wake an idle Codex session, so the host queues it a message with `codex queue`.
- **A model has to be one this machine lists,** in the catalog or pinned in the user's config. Before that, a gate with a mistyped model was only found out when it came to rule, after the work was done.
- **A gate is shown everything a worker wrote in the round,** not only its last turn. A worker woken with a message writes a short follow-up, and the gate was judging the follow-up alone.
- **A watcher woken with a message at the gate gets another last look,** and the step is not passed, by a model or by the user, while it is still looking.

## Not in this sprint

- Removing the board and its three skills. That is sprint 0026.
- A message sent on purpose to every role in the playbook at once, or to the person watching. Tyler: open to it, deferred until there is a use. A member's message already reaches the rest of its own step; that is the audience its role gives it, not a broadcast.
- A lead or orchestrator member, and limits by role on starting other agents.
- Anything for viewing a playbook. The app a person is already in can draw it.
- Members on Pi or the Codex app-server. Neither runs the plugin.
- Recovering a run whose host stopped, a worktree per member, retries, and time limits beyond the existing idle timeout.
- Go and Rust.
