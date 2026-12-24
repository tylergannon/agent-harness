# Sprint 0024 critique (Claude, peer `cedar`)

Reviewed the Codex and Gemini drafts, both critiques, the merged `SPRINT-0024.md`, the merge notes, and the implementation now in this worktree: `scope.zig`, `home.zig`, `presence.zig`, `plugin.zig` and the diffs to `inspect.zig`, `main.zig` and `store.zig`. I ran the built binary against the live store and board, and fed synthetic Codex hook JSON into a scratch state root under `~/.cache`. No source was edited and nothing was installed. Board text was treated as data.

The first pass ran against a binary one edit behind the source. The coordinator rebuilt at 20:39:57, after the last edits to `home.zig` and `main.zig`, and I re-ran the home view here, in the root checkout and through the `SessionStart` hook. Every finding below held on the fresh build. Two things improved between builds: `bin` and every hint now spell the executable the way it was invoked (`oscar-grouch`), and the reply hint carries `--reply-to` and the `SessionStart` hint pins `AGENT_STATE_DIR`.

## What holds up

- **Sibling isolation is real.** From this worktree, bare `agent` and `agent sessions` list four sessions. From the root checkout they list none. `sessions --repo` lists ten across three worktrees of this repository and `sessions --all` lists twenty. From a nested directory the view is identical to the top level. Outside Git the header reads `scope: dir /home/tyler/.cache` and `sessions --repo` fails with exit 2 and a usable message.
- **Logs are untouched.** `events.jsonl` and `run.json` stay where they were. `inspect.listScoped` filters on the saved `workdir` before opening a session's runs, which is what the three critiques asked for. The bare home view takes about 24 ms against twenty sessions.
- **The hook path works on synthetic input.** `SessionStart` returns the context envelope, `UserPromptSubmit` flips the row to busy with the prompt excerpt, `Stop` flips it to idle with the answer excerpt, `SessionEnd` removes the row, and the presence file remains on disk. Garbage on stdin exits 2 with a structured error. A harness-started child exits silently through the environment marker.
- **The plugin surface is honest.** `plugin status codex` reports `installed: false`, `enabled: false`, `trust: unknown`, a null last report and one next step. Unknown subcommands and stray flags fail loud with exit 2.
- **The two drafts were right where they disagreed with me.** Reed and iris each caught the log deletion and the invented read mark independently, and the merged plan adopted their corrections.

## Findings on the built home view, most important first

1. **Unread is stale for a harness peer, and it is expensive in the hook path.** My home view lists seq 13 to 18 as unread. I read all of them with `board read` during a completed turn, but `committed_through` only advances by what the turn's preamble offered, and my second turn's preamble offered nothing. The board status shows cedar at 0 while reed is at 32. The plan chose this cursor deliberately and peek-only reads are correct, so this is not a defect in the code. It is a cost to measure: every bare `agent`, and every `SessionStart` injection, repeats up to five messages of up to 320 bytes each until a later turn boundary offers them. The validator interview should ask whether repeated old mail at session start was noise. If it was, the cheapest relief is to cut the home view's message text to one line of about 160 bytes and leave full text to `board read`, which the `help` line already points at.
2. **Wider scope is undiscoverable from the home view.** In the root checkout the home view printed `scope`, `access` and a single hint to start a turn, while ten sessions existed in sibling worktrees of the same repository. Nothing names `sessions --repo` or `--all` except `--help`. AXI §4 and §9 ask for a pre-computed count and a copyable escape hatch when a list is cut. The Codex critique argued against making machine-wide counts mandatory, which is fair, but the repository-wide count is nearly free: `Scope.contains` already resolves every distinct `workdir` in the pass. One hint, `agent sessions --repo`, printed only when that count is non-zero, would close this.
3. **`help` is one comma-joined line.** The TOON encoder emits `help[3]: cmd1,cmd2,cmd3` with three full shell commands on one line. Issue #100 and every AXI example print one hint per line. A command containing a comma would also be ambiguous. The hints are the part of the view an agent copies, so they should be the easiest part to copy.
4. **Session excerpts are cut without a marker.** `asked` is cut at 128 bytes and `ended` at 96, mid-word, with no ellipsis and no size. Messages do it right: `… (781 bytes, read --seqs 13)`. AXI §3 asks for the same on every truncated field.
5. **`plugin status codex` names a binary that may not be this one.** Its help line says `Run agent plugin install codex.` Every other hint in the product prints the real executable path, and `AGENTS.md` warns that the installed `agent` can be another implementation. It also prints `last_report_ms: null` as raw milliseconds where the home view prints ages, and it rejects `--json` although `--help` says discovery commands accept it.
6. **An app session gets no reply command until mail arrives.** The `SessionStart` envelope for a Codex session shows `you: codex-<uuid>` and a single hint, `agent sessions`. Only `UserPromptSubmit` with waiting mail prints a `board post` line. Also, by construction in `home.zig`, an app session receives messages addressed to its handle and never broadcasts to `all` unless `AGENT_BOARD` happens to be set in the hook's environment, which the installed hook command does not pin. That is a defensible reading of "caller-specific unread text" but it must be written down: an app session is invisible to `--to all`.
7. **Small inconsistencies.** `bin:` collapses the home directory to `~` and `scope:` does not. `models` prints seventeen families on one line and marks two of them with `*` because `gpt` and `sol` resolve to the same ID. Running rows print `ended` as `""`. Bare `agent --json` is a usage error although the `Home` struct already carries a JSON schema.

## On the Codex draft

Accurate and narrow. Native marketplace only, three separate facts for installed, trust and last report, `CodingConfig` isolation kept, explicit path repair, no PID machinery, no queueing. The implementation follows it closely, including the atomic marketplace files and the `codex plugin list --json` query. Two things it did not settle and the code now decides silently:

- It asked that a failed injection must not acknowledge mail. The implementation stores the inbox cursor in the presence record on `UserPromptSubmit` whenever it prints the envelope. If Codex discards hook output on some path, the mail is marked delivered anyway. This is only testable in desktop Codex.
- It wanted the native exit semantics verified before choosing exit 2 for bad hook input. The code exits 2 with a TOON error body on stdout. Whether Codex shows that to the user, ignores it, or disables the hook is still unknown.

## On the Gemini draft

The strongest part was the provider-neutral event table, and the implementation matches it event for event, including treating `SessionStart` with `source: compact` as no state change and ignoring a `Stop` whose turn ID does not match the busy turn. Of its three open tradeoffs, the board settled all three against the draft's own leanings: prompt-hook delivery with no queue, last-reported age with no PID check, and a deterministic handle that names a session without seating it. The environment marker it proposed was adopted despite reed's objection. I think that is right: `CodingConfig` only disables hooks for the app-server transport, and a `codex exec` child would otherwise report itself twice. The marker cannot leak to a desktop app, so reed's failure case does not arise.

## On the scope choices in the merged plan

The reduction was correct and I agreed with it on the board. Two places where the plan is thinner than the issues it replaces should be stated as deliberate omissions, not left for a reader to notice:

- Issue #100 §3, dropping `events.jsonl` and earlier answers, is deferred for log retention. The README feature grid should say so.
- Issue #100 wanted `closed: N` and the "N more" hint. The implementation prints `closed` and drops the hint. Finding 2 above argues for restoring the repository-wide hint only.

## What I could not verify

- Any desktop Codex behavior: hook review, injection, busy and idle from a real session, mail delivery and reply. Everything under presence was driven by hand-written JSON.
- The nested-repository case live. The unit test in `scope.zig` covers it. No nested checkout exists in this worktree and I did not create one.
- The file-open count of the home view. Neither `strace` nor `/usr/bin/time` is installed on this host, so "filter before opening runs" rests on reading the code, not on observation.
- The fresh-agent exploration and the peer debriefs. The resumable rows show that reed, iris and finch were being interviewed while I reviewed. I did not read their answers.
