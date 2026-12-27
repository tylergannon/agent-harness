# Sprint 0025: Claude's critique of the Codex draft

The two drafts agree on the frame: JSON playbook, one foreground host that spawns ordinary `agent` turns with `--events` and `--resume`, a private Unix socket for seat commands, seat identity in the provider's environment, the host as the only one that steers, Claude and Codex exec seats only, no change to `--detach` or to the hosted-steering rule, and board removal next sprint. The synthesis can take all of that as settled between the planners.

The Codex draft is the smaller plan, and in most places where we differ it is smaller for a good reason. Below: what to keep from it over mine, then what is wrong with it.

## Keep

1. **The model gate answers with a typed verdict, not a command.** The draft uses `--output-schema` so the gate's final answer is `done` or `not_yet` with a reason. This is better than my `agent done` / `agent not-yet`. A gate that must run a command can end its turn without running it, and my draft needed a rule for that ("ask once more, then stop"). A typed answer cannot be missing: `zig/README.md:381` says both Claude and Codex return it natively and "Missing structured output fails the turn". It also means a model gate has no command to get wrong.

2. **A `task` on each worker in each step.** My draft gave a worker only its role charter and a `writes` path. That is not enough, and this planning run shows it: the host had to add "In this step: write your own plan, and do not read the other planner's plan" to my charter by hand. A per-step task line is that sentence. `writes` can go; the path belongs in the task.

3. **The stream stays in memory and is printed.** I planned a JSONL file in a team directory. Nothing in the slice reads that file. The person running the host can redirect its output, and that is the record for the evidence too. The draft's version is less code and meets "one stream per team".

4. **The proof task.** Writing the command's own quickstart is real work the sprint owes anyway, it is cheap enough to rerun while building, and it needs each thing the run must show. My proof (plan sprint 0026 with five roles) costs far more per run. Use the Codex playbook for the proof.

5. **Seat shells must find the same executable as the host.** I missed this. On this machine `which agent` gives `~/.local/bin/agent`, and `AGENTS.md` warns that the installed `agent` "can be a different implementation". A seat that types bare `agent` would reach the wrong binary. The draft names the need but not the means; the plainest is for the host to put its own executable's directory first on `PATH` in each seat's environment.

6. **Validate role names and model selectors before any turn starts**, and reap a role's earlier turn before resuming it. Both are needed for the working path: a watcher in one step can be a worker in the next.

## Wrong, or missing

1. **The person gate is left out.** The intent lists "A gate can be a person" under what has been decided, and the success criterion is a playbook "of about the size of the planning one", which has a step gated by Tyler. The first real use of this tool is sprint planning, which cannot run without that step. The cost is small once the socket exists: the host prints that it is waiting and the one command line for each answer, and the person's `done` or `not-yet 'reason'` arrives like any seat request. So the two gate kinds differ only in how the verdict arrives: typed answer for a model, command for a person. If the author still wants it out, that is a change to a decided point and belongs in the questions for Tyler, not in a "later" list.

2. **`agent watch` has no upper bound on how long it blocks.** The draft says it "waits for worker activity" and that the worker phase ending releases it. While workers are busy it returns quickly. But a watcher that calls `watch` again while the gate is thinking is then blocked for the whole gate turn, and Claude Code's shell tool stops a command after two minutes by default. The watcher would see a timeout error, not a reply. `watch` should return after about a minute with "nothing new" so the watcher can call it again.

3. **The gate is a role with two charters.** In the sample the editor has a role charter ("Accept only instructions that agree with the actual CLI") and each step adds a gate charter. The decided shape is one gate per step with one charter, and "everyone in a step is shown the gate's charter, because that is the definition of done". With two, it is unclear which one the workers are shown. Keep the gate as the planning playbook has it: a model and a charter on the step. Whether a gate keeps its session from step to step then needs no rule; it does not.

4. **The sample's model names are unchecked.** It uses `fable-5.2` and `sol-6.2`. The planning playbook uses `fable` and `sol`, and the selection tests in `zig/src/cli/selection.zig` use `sol` and `fable` as selectors. I could not run `--explain` (no built binary in this worktree), so I do not know that the dotted forms resolve. The plan should use the names already known to work, or the builder should check first.

5. **The sample playbook is in the plan as if it were the format.** As the proof's playbook it is useful. But it quietly settles two things that differ from the decided shape (item 3 above, and `task` replacing `writes`). The final plan should state those as choices in words and keep the sample as the proof input only.

6. **A watcher's first prompt and the workers' first prompt are not stated.** My draft says the prompt is the seat view itself (charter, task, definition of done, roster, commands). The Codex draft describes the view only as what bare `agent` prints. If a seat must run a command before it knows its job, that is one wasted call per turn and one more thing to get wrong. Start every turn with the view.

## Where I would not move

- **Board removal next sprint.** Both drafts say so; nothing to settle.
- **No restart of a stopped host.** Both drafts say so.

## What this leaves for Tyler

1. JSON for the playbook. Both planners chose it for the same reason: the build has no YAML reader. The planning playbook was YAML.
2. Whether the person gate is in this slice. I say yes, for the reasons in item 1 above.
3. Whether a person's `done` may carry text that the next step's seats see, as the way his answers reach them.
