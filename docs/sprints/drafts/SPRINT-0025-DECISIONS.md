# Sprint 0025: decisions step

Tyler was the gate for this step. The host put four questions to him. His answers are quoted in full; the readings under them are the host's and are marked as such.

## 1. Playbook file format

Asked: JSON (both planners' choice, because the Zig build has no YAML reader) or YAML.

> uhhhhhh lol how hard is it to get a yaml reader? Doesn't even have to be a sophisticated one. Plenty of options. JSON is a horrible language for communicating with humans. you could sell me on toml probably, too. should we add a yaml encoder to our codec just to keep things nice and clean? That could be cool. actually fuck. I mean. Maybe I'm thinking of this wrongly. maybe the files themselves go in JSON as long as there's a nice visualization tool that makes the plan super easy for a bio-brain to use.

Host's reading: not a firm decision. His last thought is the one to plan on: the file on disk is JSON, and the tool can show a playbook in a form a person reads easily. A YAML or TOML reader in the codec stays an open idea for later and is not part of this sprint. Say so in the plan's open questions.

## 2. A person as a gate

Asked: is a person gate in the first slice?

> To me I think it's smarter to begin with making it so that an interactive session inside of ChatGPT.app, Antigravity, or Claude Desktop, can mediate step gates. That allows the agent to contact the human and acquire whatever information is wanted. Normally, that will be the same as the agent that initiated the collab.

Host's reading: yes, and the shape is specific. The gate that is not a model seat is the interactive agent session that started the run. The host asks that session for the verdict; that agent talks to its human in its own app and answers. The plan needs to say how that session learns, without polling, that a step is waiting on it, and how it answers.

This is what happened in this planning run: the session that acted as host was the gate for this step and asked Tyler through its own question dialog.

## 3. The live proof

Asked: the quickstart playbook, planning sprint 0026, or both.

> Both, in order (Recommended)

A small two-step playbook writes the command's own quickstart while building. Planning sprint 0026 (the board removal) with a playbook the size of the planning one is the final proof.

## 4. The bar for done

Asked: is "you write a playbook about the size of the planning one, run it, and it finishes with real models, each seat using only bare `agent`, `tell` and `watch`" his bar?

> Yes, that bar

## Settled without asking Tyler

Both planners ended up agreeing on these, or this run gave evidence. The author may still argue with them.

- A model gate gives its verdict as a typed answer at the end of its turn. It runs no command.
- A gate has one charter per step and a fresh session per step.
- Each worker has a one-line task per step.
- The team stream is held in memory and printed by the host as the run goes.
- Board removal is the next sprint.
- `agent watch` returns after about a minute with "nothing new". Claude Code's shell tool stops a command after two minutes by default; the stand-in used here returned within 85 seconds and watchers called it repeatedly without trouble.
- `fable-5.2` and `sol-6.2` do resolve (`agent --explain` was run); `fable` and `sol` are the shorter names.

## What the hand-run showed

The planning was run by hand in the playbook shape, with a stand-in for the seat commands. These are observations, not requirements.

- A `tell` reached a Claude turn and a codex-app-server turn while each was running.
- The librarian sent one note to the Claude planner just after that planner's turn ended. Steering was refused with status `idle`. The host woke the planner with the note as its next prompt, and the planner revised its plan before the gate ran. Had the note waited for the planner's next scheduled prompt, it would have arrived in the critique step, too late.
- In a smoke test, a Claude seat that was steered during a long shell command answered the note and ended its turn, leaving the command running.
- The watcher called `watch` six times and `tell` three times. No seat made a usage error with the seat commands.
- Workers never needed to run the bare view themselves, because each turn's prompt was that view.
- A worker that took two turns in one step reported twice. The gate was shown only the second report.
- Both gates said "done" on their first look, so "not yet" was not exercised.

## Second round: Tyler said "not yet" to the first plan

Tyler was the last gate on the plan. He sent it back with four replies, quoted in full. The readings are the host's.

### On "JSON on disk, with `--show` printing it readably"

> no. this is not a good feature. I already said JSON is terrible for humans. A proper visualization surface would be like a html or something like that.

Host's reading: `--show` comes out. JSON on disk is acceptable only with a proper visual surface, and a plain-text print is not one. This sprint builds no visual surface. Until one exists, the session that starts the run shows the playbook to its human in its own app, the same way it mediates the gate. An HTML view is its own later piece. (The host put this reading to Tyler; he has not answered it yet.)

### On "bare `agent`, `tell` and `watch`; a model gate answers with a typed verdict"

> There's no "I'm done" option? I guess that could be the output from the agent. Like the agent would finish its turn when it thinks it's done? But are you pretty sure you solved out how to signal completion?

Host's reading: the plan must say this plainly. A worker's turn ending is its "I think I'm done", and it is only an opinion: a worker can also stop to ask something, or because a message interrupted it. The gate's verdict is the one completion signal. Say what has been seen live and what has not: a typed verdict worked once, on Opus; a typed verdict on Codex, a "not yet" round, and a worker that stops early have not been seen.

### On "one foreground process that starts every seat"

> disagree. Blocking process makes it harder for the calling agent to coordinate with it, right? if you're worried about cleanup then we can do something with harness hooks that would signal the process to quit

Host's reading: the host detaches itself. `agent orchestrate PLAYBOOK` starts it and returns at once; everything after is short commands. This is not the save-and-relaunch design the scope-cop argued out: the host stays one live process. Cleanup starts simple (the host exits when the run ends, and there is a stop command); hooks that tell it to quit are available on two of the three apps (see below) and can come when a stray host actually bites.

### On "the session that started the run waits on a blocking `--next` and is woken"

> okay... I like where you're going with this, but this feels half baked. How you gonna wake these guys? I guess integrate directly with the harnesses, there are only three of them so that's not a ton of software to write. but how were you expecting this to work?

Host's reading: the plan must answer this for all three apps, from facts. The host asked each app's own model how an idle session of that app can be woken. Each said what it ran, what it read in installed files or fetched documentation, and what it could not determine.

| | Claude Code 2.1.358 | Codex CLI 0.180.0 | Antigravity (`agy` 1.6.4) |
|---|---|---|---|
| A background command the agent started exits | Wakes the idle session. A background command lasts two hours at most. (Installed tool text; seen mid-turn; relied on throughout this planning run.) | Does **not** wake it. Clients get a completion event and the model stays idle. (Ran.) | Wakes the idle session. (Read in the harness's system prompt.) |
| An outside process starts a turn in the session | No supported way. Channels are a research preview set up at launch. | `codex queue --thread ID --message 'text'` starts an idle thread or waits behind a busy turn. (Ran.) The app-server `turn/start` and `turn/steer` do the same. | `agy -p --resume ID 'text'` runs a turn on a saved conversation. Whether an open window shows it is unknown. |
| A hook when a turn ends | `Stop` can force the turn to continue. | `Stop` can request a continuation. | `Stop` can force continuation. Hooks default to 30 seconds. |
| A hook when the session ends | `SessionEnd`, side effects only, about 1.5 seconds. | `SessionEnd`, one second by default, three at most. | None. |
| What `agent plugin install` does there today | Session-start, prompt-submit and stop hooks: presence and board mail. Never wakes an idle session. | The same. | The same, on session start, each user prompt and stop. |

So there are two ways a caller is woken, and the plan needs both:

- **The caller waits.** It runs a waiting command in the background and is woken when the command exits. This works on Claude Code and Antigravity with no setup. It does not work on Codex.
- **The host pushes.** On Codex the host starts a turn in the caller's thread with `codex queue`. The host needs the caller's thread id.

Not determined: whether `codex queue` reaches a session open in the ChatGPT desktop app; whether Antigravity's wake holds in its desktop app (not installed on Bob); how a Codex caller learns its own thread id.

## Third round: Tyler said "not yet" again

The gate sent the second version back once (a Codex caller was never told the run ended; a missing verdict was not caught on Codex) and then passed it. Meanwhile Tyler answered the host's notes with three more replies, quoted in full. The readings are the host's.

### On the playbook view

> let's cut this out. I don't think you have an intuition for it and would prefer not to hold up the rest of our progress. We can just have the main harness GUI tools build visualizations for now.

Host's reading: settled. The playbook is JSON. This sprint builds nothing for viewing one, and the plan does not discuss it beyond one line. A person who wants to see a playbook asks the app they are already in (Claude Desktop, ChatGPT.app, Antigravity) to draw it. The open question about it is closed.

### On completion

> I'm not sold. What do we say about all of the supporting characters? What if one of them goes idle? Something needs to wait it back up, right?

Host's reading: he is right, and the planning run showed it. Both plans so far only say what wakes a worker (the gate's "not yet", or a `tell` that just missed its turn). They say nothing about a watcher whose turn has ended while the step is still open. It happened here: when the gate said "not yet" in the second round, the host sent the author back and did not wake the scope-cop, so that round of work went unwatched.

The rule the host proposes, which Tyler has not confirmed: **while a step is open, no seat is left asleep with something waiting for it. The host wakes it.**

- A worker is woken by the gate's "not yet", or by a `tell` addressed to it.
- A watcher is woken by a `tell` addressed to it, or when the seats it watches have done something since its turn ended. That includes workers starting again after a "not yet". What it is shown is what `watch` would have shown it.
- So a watcher has two ways to wait and both work: stay in its turn with `watch`, or end its turn and be woken.
- When the step is done, nobody in it is woken any more. A role starts again with the next step it is in.
- The seat view tells each seat what will wake it.

### On how much detail the plan carries

> Okay cool I do not want detailed requirements in terms of *how to do* this and that. We're here to prove you *can*, and then our plan should provide what the completed feature looks like, not super detailed stuff on precise integration details. that's the kind of thing that makes coding agents fail.

Host's reading: the plan describes the finished feature as it looks from outside: what a person writes, what the session that starts a run sees and does, what a seat sees and does, how a step moves, and what must be seen working live. It does not tell the builder how. Out of the plan: file and line references, provider commands and variable names, sockets, schemas, locks and tasks, and which source files to touch. The table above about waking each app is evidence that it can be done. It is not a requirement to do it that way. Things the planning run actually tripped on may stay as short warnings stated as outcomes (for example: a seat's `agent` must be the same build as the host).

What is proven about waking an idle session, as of this round:

- **Claude Code:** seen. This whole planning run was driven that way.
- **Codex:** seen by the fact-finding run, which started an idle thread from an outside process.
- **Antigravity:** read in its harness's instructions, not run.
