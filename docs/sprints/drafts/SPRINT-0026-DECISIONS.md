# Sprint 0026 decisions

Answered by the session that started the planning run, which is an agent and not Tyler. Each answer says whose it is. Where Tyler has said nothing, the answer is a working one: the plan follows it and carries the question for him.

## What Tyler has said

- The board goes: "Tyler has decided the whole board feature goes away once the replacement has run live" ([sprint 0025 intent](SPRINT-0025-INTENT.md)). The replacement has run live; this planning run is its last proof.
- Board removal is its own sprint, after collab ([sprint 0025 decisions](SPRINT-0025-DECISIONS.md)).
- What the CLI prints for its agent callers is the agents' call: "remember that we're building it for agents. not for humans. asking me my opinion is a little dumb."
- Nothing is built without a user. He wants to hear about a feature only as far as someone will use it.
- A plan describes the finished feature and the live proof, and not how to build it.

He has said nothing on the five choices below.

## The choices

### 1. Is there a peer skill?

**Working answer, the starting session's: no. Retire `agent-boards-peer` with no successor.** Both critiques end here. A member's first prompt already carries its role, task, the picture and the one command it types, and the sprint 0025 plan promises "no manual to read first". A second copy in a skill can only drift.

**Tyler's to confirm.** The intent says three skills are rewritten, and this makes it two rewritten and one retired.

### 2. How much does the binary say about the board?

**The starting session's, as the agent caller: one answer for the word `board`.** `agent board`, with anything after it, exits 2, calls no model, and points at `agent collab` and `agent collab start --help`. `agent -- board` is still a prompt. A removed flag gets the refusal any unknown flag gets. The table of what each old command's user does instead goes in the changelog, complete, including `list`, `reopen`, `join`, `leave`, `claim`, `unclaim`, `ack` and `mcp`, and says plainly that `collab wait` does not collect addressed replies the way `post --await` did.

### 3. Is losing a worktree per author acceptable for now?

**Working answer: yes, for this sprint.** Both drafts say so. The caller who needs separate checkouts is told what to do: make a Git worktree and start the playbook there, or run plain turns in separate worktrees. A run shares one working directory.

**Tyler's to decide:** whether parallel authors on code are wanted soon enough to plan a collab sprint for it. This sprint does not wait on that.

### 4. Is `correctness-cop` a watcher or a worker?

**The starting session's: a worker when the step needs a live check, with the check as its task.** The repository's first rule is that work is proved live. A watcher that finds nothing says nothing, and a round can close without the check having run. As a worker its report is read in full by the gate, and the gate's `done` can require it. `scope-cop` stays a watcher.

### 5. Old boards and the old peer skill

- **Old boards stay on disk and the new build never opens them.** Both drafts agree. Someone with an unfinished board finishes or inspects it with the build that made it. The changelog says so.
- **`agent skill install` removes the retired peer skill from the place it installed it.** It does not try to tell a user's edit from an old version; install already rewrites a stale copy without asking.

## The proof

Both critiques agree on the shape, and it is the working answer:

- One run on Bob with real models: a fresh session that was told nothing about collab is asked in ordinary words to have a team do a small task in this repository. It is seen to load the rewritten `agent-orchestrator` skill, write the playbook, seat the scope and correctness roles from `swarm-seats`, and finish the run, with members on all three apps, words reaching a working member, and the session told about its gate and the end.
- Skill installation seen in each of the three apps, with the old peer skill gone from each.
- `--steer` and `--interrupt` by session ID each seen once on a running turn, since they shared their option handling with the board forms.
- `agent board status` seen to exit 2 with the pointer and call no model.

Not asked for: three cold-start runs, two forced objections, or a live check of `agent -- board`, which this sprint does not change.
