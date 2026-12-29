# Sprint 0025: how the plan was reached

The plan is [SPRINT-0025.md](../SPRINT-0025.md). Both drafts agreed on the frame: a JSON playbook, one host that starts ordinary `agent` turns as child processes, a Unix socket for seat commands, identity in the seat's environment, the host as the only one that steers, Claude and Codex exec seats, and board removal next sprint. That frame is the plan.

## From the Codex draft

- **A model gate gives a typed answer and runs no command.** A gate that must run a command can forget to. A typed answer is checked by the host, which treats one that does not parse as a failed turn, and it keeps the seat commands at three.
- **A one-line task per worker per step.** The planning run had to add one by hand.
- **The stream in memory, printed as the run goes.** In the first round that meant stdout. See the second round for where it is printed now.
- **The quickstart playbook as the first proof.** It is cheap to rerun and the sprint owes the quickstart anyway.
- **Seats must reach the host's binary**, and names and models are checked before any turn starts.
- **An `uncertain` steering receipt is not a refusal** (from the Codex critique).
- **No evidence document.** The pull request description holds what was seen.

## From the Claude draft

- **Every turn's prompt is the seat view.** The planning run showed workers never needed to ask for it.
- **The gate is a model and a charter on the step**, not a role with a second charter. Everyone in the step is shown one definition of done.
- **`watch` returns after about a minute.** The Codex critique wanted this dropped for lack of evidence. The planning run then gave the evidence, so it stays.
- **Planning sprint 0026 as a proof.** Tyler chose both proofs, in order.
- **A step with no workers**, for the decisions step.

## From Tyler's answers

- **The caller gate is new; neither draft had it.** Claude planned a person typing `done`. Codex left a person out. Tyler said the gate that is not a model is the interactive session that started the run. The first plan gave that session a blocking wait on the host's socket, run in the background, so its ending is the wake-up. The second round kept that for two apps and added a push for Codex.
- **JSON on disk.**

## Mine, from what the hand-run showed

- **A named `tell` that arrives just after a worker's turn ends starts that worker again before the gate runs.** The Codex draft said a tell never starts a turn. In the planning run that would have delivered a correction one step too late.
- **Watchers are not stopped at a step boundary.** A stopped turn's session is not continued (sprint 0023), and a watcher in one step can be a worker in the next.

## From the scope-cop, during synthesis

- **The host stays running at a caller gate.** My first version had the host save a run file and exit, then start again on the answer. The scope-cop pointed out that this broke "one running process", and that the file lost pending tells and each seat's place in the stream. Taken. The cost was that the host had to live as long as the caller's app allows a background command. The second round removed that cost.
- **Watchers are not a second barrier.** My first version made the host wait for every watcher before the next step. Now it waits only before giving that same role a new turn.

## Left out

- A person's `done` typed at a terminal, and `agent done` / `agent not-yet` as seat commands. The caller gate replaces both.
- A run file, `writes` paths and a retry when a gate gives no verdict.
- Cutting watchers if the sprint has to shrink. `watch` is in Tyler's bar.

## Second round: Tyler said "not yet"

His four replies are in [the decisions](SPRINT-0025-DECISIONS.md). What changed:

- **`--show` is gone.** I had read "a nice visualization tool" as a plain-text print. He meant a real visual surface. The sprint builds none, and says so.
- **Completion has its own item.** The design was already there but spread over three bullets. Item 4 now says it in one place: a worker's turn ending is an opinion, the gate's verdict is the signal. It also says what has been seen live and what has not, and proof 1 has to show the rest.
- **The host starts in the background.** `agent orchestrate PLAYBOOK` returns at once and everything after is a short command. It is still one live process, so nothing the scope-cop argued for is undone. This also removes my open question about how long an app keeps a background command: only the short `--wait` is subject to that now, and it can be run again.
- **The stream goes to a file.** A background host has no terminal. This brings back the stream file I had dropped, now as the only place the stream is printed.
- **Waking is answered for all three apps.** Claude Code and Antigravity wake when a background `--wait` exits. Codex does not, so the host pushes with `codex queue`. The scope-cop pointed at `CODEX_THREAD_ID` and the hook lifecycle envelope as the two places to find the thread ID, and the plan names both as things to check live.
- **Cleanup stays small.** Tyler offered hooks. The plan has the host exit at the end and a `--stop`, and leaves hooks until a stray host is a real problem.
- **A proof per app.** The caller gate is now shown from Claude Code, `agy` and the Codex CLI before the sprint 0026 run. The desktop apps of Codex and Antigravity are an open question.

## Third round: the model gate said "not yet"

- **A Codex caller is told when the run ends.** The push was described only for a waiting step. The host now pushes at the end too, and both ways of waking say `finished` or `stopped`.
- **The host checks every verdict.** I had written that a typed answer cannot be missing. That holds for Claude and not for Codex exec, which returns the last message unchecked.
- **The example stream path is under `~/.agent/zig/`.** `~/.agent/runs/` belongs to the Go version.
- **The caller's "not yet" on a step with no workers is settled:** the reason goes to the stream and the step keeps waiting.

## Fourth round: Tyler said "not yet" again

His three replies are under "Third round" in [the decisions](SPRINT-0025-DECISIONS.md). What changed:

- **The playbook view is cut.** One line in the plan says the sprint builds nothing for it. The open question is closed.
- **Nobody is left asleep.** Tyler asked what wakes a supporting seat that goes idle. The plans only said what wakes a worker. The plan now has the host's rule: while a step is open, a seat whose turn has ended is woken when something is waiting for it. A watcher is woken by what `watch` would have shown it, as the scope-cop asked, so there is no second kind of subscription. I added one consequence the rule needs: if a worker is woken while the gate is deciding, the gate looks again. The rule is marked as unconfirmed by Tyler.
- **The plan is rewritten as what the feature looks like.** Tyler does not want instructions on how to build it. Out: file and line references, provider commands, variable names, the socket, the verdict schema, the locking note, the list of source files and the build order by component. The earlier sections of these notes still mention some of those; they are the history, not the plan. "Things to get right" became six short warnings stated as outcomes, each one something the planning run tripped on.
- **What is seen and what is not is stated once,** at the top of the proofs.
