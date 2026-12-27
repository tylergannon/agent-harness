# Sprint 0026: Claude's critique of the Codex draft

Of [SPRINT-0026-CODEX-DRAFT.md](SPRINT-0026-CODEX-DRAFT.md), against [the intent](SPRINT-0026-INTENT.md). Where the two drafts agree I say so briefly; the author can take those as settled.

## Where the drafts agree

- The whole board surface goes and nothing is added to collab to make up for it.
- An old invocation exits 2 and calls no model. Bare `agent board` is refused too, and `agent -- board` is still a prompt.
- Old board files and worktrees stay on disk, unread and unmigrated.
- A worktree per author is the one loss with a real user, and it is not rebuilt in this sprint.
- `agent-orchestrator` is rewritten for the starting session. `swarm-seats` keeps its two responsibilities.
- Proof is the built binary on Bob with real models on all three apps, written up in the one pull request.

## Keep from the Codex draft

1. **The worktree answer.** It names the old skill's isolated author checkout as a real use and gives the caller something to do today: make a Git worktree and start the playbook there, or use separate plain turns. My draft only said "let go". Codex's is better because the user of `--worktree` is told what to do instead, which the intent asks for.
2. **"Use your previous Zig build."** Someone with an unfinished board is told to finish it, or inspect it, with the build that made it, and to finish before upgrading. That is the honest answer to state the new build will not open, and it costs nothing to build.
3. **One run that proves several things.** A starting session launches a playbook from the rewritten guidance; two workers and a watcher on three apps; the watcher's finding reaches a worker; the session is woken for its gate and at the end. My draft split this across three proofs and asked for a cold run in each app. Codex's shape is the smaller one and I would build the proof on it, with the gaps below closed.
4. **Naming which notification is being observed.** It separates the watcher's words reaching a member through the plugin from the starting session being told about its gate. `zig/README.md` lines 259 to 261 describe these as two different paths, so seeing one does not show the other.
5. **`board mcp` named among what is removed.** My draft covered it only under "every subcommand".

## What is wrong

### 1. Guidance per retired invocation keeps the board's grammar alive

The draft says old invocations fail "with a short pointer to the applicable workflow" and gives seven rows of different guidance. To pick the right row the binary must still recognise fourteen subcommands and nine flags, and tell a board `--to` from any other. That is board parsing kept only to explain that the board is gone. `zig/src/cli/options.zig` already holds this kind of text for the board flags (the block that checks `--label`, `--worktree`, `--detach` and `--auto` against `--as` and `--board`); the draft would have the builder rewrite it, not delete it.

The repository's own scope rule is against this: `.agents/skills/swarm-seats/SKILL.md`, item 1 under what `scope-cop` blocks, says to break cleanly before v1 and carry no compatibility bridges.

What to do: one answer for the word `board`, whatever follows it, pointing at `agent collab` and `agent collab start --help`. A removed flag gets the unknown-option refusal every other unknown flag gets. The draft's table is good and belongs in the changelog, where a person upgrading reads it once.

### 2. `agent-collab-peer` teaches what the host already says

The draft renames the peer skill and has it teach a member to read its task, run bare `agent`, use `agent say` and end with a report. A member's first prompt already carries all of that. The prompt I was started with in this very run held the picture, my task, and help lines naming `agent say` and when to stop, and ended "Everything you need to start is above, so you do not need to run anything to learn more." Sprint 0025 was built on that: its plan says "no manual to read first" and that a member "almost never types anything".

A skill beside the prompt is a second copy of the same words. It can drift from what the host prints, and it is installed into every session of the app, most of which are not members. The draft's last clause for it, an outside session using the starting-session controls, is the orchestrator skill's subject.

What to do: retire `agent-boards-peer` with no successor. Have `agent skill install` remove the copy an earlier install wrote, since a copy left behind teaches commands that no longer exist.

### 3. "Preserving user-edited skill files" is new machinery

Today install "leaves a current copy untouched and rewrites a stale one" (`zig/README.md`, the paragraph under the skills table). It does not know a user's edit from an old version; both are just stale. Telling them apart is a feature nobody asked for. Drop the clause.

### 4. The skill proof does not say who reads the skill

"Use the installed skills for this run" can be satisfied by the builder, who wrote the skills, running a playbook they also wrote. That shows the CLI works and shows nothing about the skill. The skill is proved when a fresh session that was told nothing about collab is asked in ordinary words to have a team do a small task, and is seen to load the skill, write the playbook and finish the run. One such session is enough; my draft's three were more than needed. Installation, and the old peer skill being gone, should be seen in each of the three apps, because each app has its own skills directory.

The same run can prove `swarm-seats` if the task is in this repository and the fresh session is seen to seat the scope and correctness roles from that skill. The draft should say that this is what is being looked for, or the run can pass without either seat doing anything.

### 5. Steering and interrupting by session ID are promised but not seen

The draft's table says ordinary session-ID `--steer` and `--interrupt` "retain their existing behavior". These share their option handling with the board-addressed forms being cut (`zig/README.md` line 106: a running turn is targeted "by session ID or by peer name"). The proof lists a resume and nothing for these. Each should be seen once on a running turn. This is the one place I would add to Codex's proof for the plain turn path; the collab run already puts a real turn through each of the three apps.

### 6. What happens to the written material is left vague

"Current help and docs teach collab, and the README feature grid records the Zig removal" does not settle these, each of which a caller sees:

- `zig/docs/` has five board documents, and `boards.md` and `board-resources.md` are linked from the README. They should go; history is in Git and in the sprint records.
- The grid's "Swarm boards" row (`README.md` line 34) already has a dash for Go and Rust. With Zig removed it is a row of three dashes. The grid describes what is available, so the row is deleted, not kept to record a removal. The home-view, presence and skills rows next to it each mention boards and need rewording.
- `zig/README.md` lines 294 and 295 teach addressing board mail to an open app by its handle. The draft retires that mail but does not say the handle stops being shown for that purpose.
- Where the "finish your boards first" advice is said. Zig 0.6.0 shipped with boards (`zig/CHANGELOG.md`), so there are people upgrading. The changelog is the place.

### 7. Small things

- "Document the existing collab provider limits": the quickstart already does (`zig/README.md` lines 261 and 265). Nothing to do.
- "Confirm that `agent -- board` sends the literal prompt to a real provider": this behaviour is not changed by the sprint. It is cheap, but it is proof of something nobody touched.
- "Once the sprint 0025 collab has run live" reads as a condition still to be met. Sprint 0025's last proof is planning this sprint with collab, which is what this run is. The plan can state it as done.
- The draft has no list of what is outside the sprint and no list of choices. The plan needs both, and the second follows.

## Where my own draft was wrong

For the author's use. Besides asking for three cold runs, my draft made `correctness-cop` a watcher without arguing it; see the choice below. And it said nothing about how a caller who needs separate checkouts copes, which Codex's does.

## Choices only Tyler can make

1. **Is there a peer skill?** Codex: rename it to `agent-collab-peer`. Claude: retire it, because the member's first prompt already says everything it would. This decides whether `agent skill install` writes one skill or two.
2. **How much does the binary say about the board?** Codex: guidance chosen by which old command or flag was typed. Claude: one answer on the word `board`, the ordinary refusal for the flags, and the table in the changelog. A third option is to say nothing special and let `agent board status` become a prompt; both drafts reject it because it spends tokens.
3. **Is losing a worktree per author acceptable for now?** Both drafts say yes, with Codex's workaround. If parallel authors on code are wanted soon, that is a collab sprint of its own. Only Tyler knows how soon.
4. **Is `correctness-cop` a watcher or a worker?** As a watcher it verifies while builders work and objects with `agent say`, which matches the skill's "never halt the swarm"; but a round can close without it having said anything. As a worker the round cannot close until it stops, and the gate reads its report in full; but it holds every round open until its checks finish. Codex's draft puts verification "in the correctness role's task and the gate's completion criteria", which leans to worker. Both drafts make `scope-cop` a watcher.
5. **Two things both drafts agree on, for a nod:** old boards stay on disk and the new build never opens them; and `agent skill install` removes or replaces the old peer skill in each app without being asked.
