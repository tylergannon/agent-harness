# Sprint 0023: Claude critique of the Codex draft

Reviews [SPRINT-0023-CODEX-DRAFT.md](SPRINT-0023-CODEX-DRAFT.md) against [the intent](SPRINT-0023-INTENT.md) and the Zig sources it cites.

## Verdict

The turn-output half is sound and mostly ready to merge into the final plan. The stopping half is over-built and was designed before anyone measured how long a stop takes today. Around both, the draft changes several contracts that no locked decision asks it to change.

Take from it: the header written at admission, the resume line kept outside the TOON encoder, the byte-for-byte proof, and the column tables. Cut or send to the owner: the items under [Departures](#departures-from-the-locked-decisions) and [Machinery](#machinery-nobody-is-known-to-need).

## What I checked

- **Sources.** I opened about fifty of the draft's line references across `main.zig`, `process.zig`, `store.zig`, `control.zig`, `inspect.zig`, `board.zig`, `root.zig`, `selection.zig`, `secret.zig`, `claude.zig`, `codex_app_server.zig`, `pi.zig` and the pinned `toon.zig`. Every one points at the code the draft says it does. Three descriptions of that code are wrong or overstated; see [Claims that do not hold](#claims-that-do-not-hold).
- **Baseline runs.** I re-ran the draft's four baseline commands on the built binary against an empty state root. All four reproduce: empty stdout and exit 1 for `--json --unknown` and `--json --model nosuch hi`, a zero cursor for `board read --json`, empty stdout and exit 3 for `board wait --timeout 1s --json`.
- **Not checked.** The test-block line references in the regression table, `ws.zig`, `pi_http.zig`, `pi_tools.zig`, the Mission Control worked-example path, and the `std/process` references. I ran no model turns and measured no stop times.

## Strongest ideas worth keeping

1. **Header at `announce`.** The run and its pending ID are saved before `Output.announce` (`main.zig:2112-2134`), so the three header lines can flush there, before the provider starts. This satisfies "print as soon as they are known" with no new state.
2. **The resume line bypasses TOON.** The encoder quotes any string containing a backslash or a colon (`toon.zig:722-737`), and `shellQuote` emits `'\''` for an apostrophe in a path. Sending the command through TOON would wrap it in double quotes and break copy and paste. Two fixed framing tokens (`resume: ` and `answer:\n`) plus the encoder for everything else is the right answer to the intent's open question 3.
3. **Proof of verbatim output.** `cmp` between `tail -n +5 out` and `jq -j .output run.json` tests the lock directly and cannot pass by accident.
4. **One closed output mode.** A `default | json | schema` choice owned by the invocation, with `Sink` borrowing it in place of the copy at `main.zig:2122`, fits the repository's preference for closed unions and removes the `reported` flag.
5. **Board cursor bug.** `scanRead` advances `head` past records it drops for `--limit` (`board.zig:488-505`), and `writeRecords` prints that head as the cursor (`main.zig:1560-1561`). A reader that follows the cursor after a limited page skips messages. The draft is right. Label it as a bug fix in the plan; it is a behaviour change, not a reformat.
6. **No caller branch.** The draft declines to vary anything by detected caller because nothing needs it yet. That is the correct reading of locked decision 11.

## Departures from the locked decisions

| Lock | What the draft does | Why it matters |
| --- | --- | --- |
| 2, turn output | Keeps the quoted absolute executable and `--state-dir` in every `resume:` line (`handoff`, `main.zig:312-317`). The lock shows `agent --resume ID --access full 'PROMPT'`. | The draft's own example hides this as "shortened for the page". There is a real argument for the absolute path, since the installed `agent` can be another implementation. It is still a change to the locked line and roughly doubles its length on every turn. The owner should choose the exact line. |
| 4, stop on a signal | Three delivery classes (`.not_started`, `.refused`, `.unknown`) chosen per route, a session left resumable after a confirmed app-server or Pi stop, and a finished result thrown away if the signal "wins". | The intent says a cancelled turn needs no bookkeeping beyond "interrupted". Today a signal ends with the `.unknown` outcome on every route (`main.zig:2290`). Making some stopped sessions resumable is a new feature. |
| 5 and 6, `--json` and `--output-schema` | Makes the two flags together a usage error. | No lock asks for this. The combination works today and is documented (`main.zig:94-95`, `zig/README.md:231`) with its own test (`main.zig:232`). Letting `--json` win, as now, costs nothing. |
| 8, lists | Reshapes `board read --json` and `board wait --json` from JSON lines into one `{"records":[],"cursor":{}}` object. | The lock says `--json` keeps every field, and criterion 7 expects `--json` output unchanged. `zig/docs/boards.md:65,76` tells readers to parse the current lines. This breaks them for tidiness. |
| 9, `agent status ID` | Adds `state`, `outcome`, `resumable`, advice text, `prompt_bytes`, `answer_bytes`, a 512-byte cut and eight new JSON fields. | The lock asks for a minimal version: running or idle, the prompt, the answer. Only `outcome` is needed, because criterion 6 requires the session to show as interrupted. |
| 3, status words | Grows the list from nine to eleven. | Allowed, with reasons. The reasons are uneven; see below. |

**Status words.** A word earns its place when the caller does something different on reading it. The draft splits `interrupted` from `cancelled` where the caller's next step is the same, and needs a second signal-handler flag to tell them apart, because `--interrupt` on exec and agy triggers the same cancel pipe as a signal (`control.zig:340-345`). It then merges two cases with different next steps under `timeout`: a board wait that expired (wait again) and a provider that went silent (the session must be closed). Suggest one word for any stopped turn, no `cancelled`, and a separate word or clear wording for the provider's silence.

## Machinery nobody is known to need

1. **Format flags found past a bad flag.** The draft pre-scans argv so `--unknown --json` still fails in JSON, with rules for `--`, attached values and prompt text. Options parsed before the failure are already kept (`main.zig:1900-1902`). A usage mistake is read by an agent as text and exits 2. Drop the pre-scan and its proof step.
2. **`--json` on `--close` and `board leave`, TOON receipts for `--create-config` and `secret set` or `delete`.** None is on locked decision 8's list. `secret set` is an interactive command. Moving "Closed" to stdout answers the intent's open question 1; the new flags do not.
3. **Signals installed before admission, checked twice, result discarded.** Before the provider starts there is nothing spending tokens, so the default action of a signal is already correct. A turn that finishes as the signal arrives can print its answer harmlessly.
4. **Lifetime fix for a failed final save.** The bug is real: `errdefer result.deinit` (`main.zig:2294-2295`) frees usage rows that `Attempt.finish` has already lent to `attempt.run` (`store.zig:494-496`), and `output.finished` reads them at `main.zig:2166`. It only fires when the last write to disk fails. That is the territory of Full disk loses a completed answer [P2-37], which the intent does not list. Record it on issue 98 and keep it out of PR 1.
5. **Pi `settle` failure propagation** and **a JSON check on schema answers.** Both are error-path refinements with no named reader.

## Stopping a turn

This section needs the most rework.

**Measure before designing.** On a signal, the Claude loop returns at once (`claude.zig:482`) and the exec and agy loop notices within its 20 ms poll (`process.zig:9`). Both reach `Posix.terminate`, which sends TERM to the group immediately. The two seconds there (`process.zig:114`) only bound a provider that ignores TERM. The stop may already fit Claude Code's one-second window on three routes. Nobody has measured it. The draft specifies a 600 ms budget and a 100 ms escalation to KILL without that number.

**The 100 ms escalation has a cost the draft does not weigh.** It gives a provider a tenth of a second to write its own session file before it is killed.

**Where real work exists.** The app-server stop spends up to three seconds waiting for the interrupt and two more reading history (`codex_app_server.zig:981-984`). That cannot fit in one second, and the shared daemon cannot be killed. The draft is right that this route needs a bounded stop.

**A smaller plan that meets locked decision 4:**

1. Register HUP beside INT and TERM. Leave an inherited ignore in place so `nohup agent` keeps working; Close on SIGHUP [V-02] in issue 98 calls this out and the draft omits it.
2. Measure TERM-to-exit on each route with a real turn.
3. Shorten the KILL escalation only as far as the measurement requires.
4. On app-server, send `turn/interrupt`, save the run, and exit without waiting for confirmation.
5. Keep today's `.unknown` outcome on every route. Map the error to the word `interrupted` in one place, used by both the failure output and `status ID`. No second flag, no store change.

## Gaps

1. **A failed `--post-answer` becomes silent.** Seat warnings go only to the event stream under the draft, and nothing may follow the answer. A default-mode caller whose post failed gets the answer, exit 0 and no sign (`Seat.warn`, `main.zig:1752-1756`). Swarm coordinators depend on that post. The owner needs to decide between a stderr exception and an exit code.
2. **Board text in table cells.** `board read` puts `text` in a TOON cell. Posted answers run to 16 KiB (`main.zig:1730`) and are multi-paragraph, so each becomes one escaped line. The intent rejected exactly that for the turn answer. The draft follows locked decision 8 here, but should have raised the conflict. It also keeps `truncated` while dropping `run_path`, the only pointer to the full text.
3. **Two meanings of "running".** `board status` derives it from the checkpoint and file times without a lock (`main.zig:1605-1612`). `status ID` would probe `owner.lock`. The two can disagree about one session. The probe also holds a shared lock while a concurrent `--resume` calls `tryLock(.exclusive)` (`store.zig:373`), so a status check can make a real turn fail as busy. Use one derivation for both.
4. **`status` now names three things.** A failure word, a control receipt and a session state share the key. `status: interrupted` exits 0 for a receipt and 1 for a turn. `status: idle` exits 0 in the detail view and 1 for a steer. State the rule that `error:` is present exactly when the exit is not 0, and prove it.
5. **`sessions` has no time or prompt hint.** Five sessions in one directory on one model are indistinguishable. Today's text shows the creation time. This may belong to issue #100, but the plan should say so.

## Claims that do not hold

| Draft says | Source says |
| --- | --- |
| On Claude, "bypass the three-second control grace and EOF wait" on the signal path | The grace applies only to a control interrupt (`claude.zig:22,435`). A signal already returns at `claude.zig:482`. There is nothing to bypass. |
| Control dispatch "also triggers that pipe" | Only on transports without steering, which are exec and agy (`control.zig:337-345`). |
| A busy session's error explains "who holds it" | Nothing records the holder. `Owner.open` only fails a `tryLock` (`store.zig:373`). |

## Phasing

The three-PR order is right: turn, then discovery, then stopping. Each is demonstrable alone.

- **PR 1 is too large.** It holds the header, verbatim answer, failure document, JSON failure, schema mode, result file, parse errors, exit mapping, control and close receipts, the board timeout, close JSON and the lifetime fix. Reduce it to the turn on success and failure in the three modes, plus exit codes. That still covers criteria 1 to 5 and 9.
- **PR 3 can shrink to a small first step.** HUP, the measurement and the `interrupted` word serve Claude as the caller without touching the app-server. The bounded app-server stop can follow as its own change.
- The draft updates help text in each PR, which keeps `dev` honest between merges. Keep that.

## Definition of done

The draft insists on direct observation, real models and no proof script, and says unit tests only support the live evidence. That matches `AGENTS.md`. Four problems remain.

1. **"Record any unavailable route as unverified."** Check 6 allows a route's stop code to merge without a run. `AGENTS.md` forbids proposing unproven work. Change only the routes that will be demonstrated. Five routes need the shared daemon, agy and a Pi router; the plan should confirm each is available before promising it.
2. **Check 6 does not say how Claude Code is made to stop the command.** The stop the intent measured happens when the model deliberately stops a command. The plan needs the prompt that makes the outer Claude start the turn and then stop it, and should record the Claude Code version, since the timing was measured on 2.1.355.
3. **"See the three lines before completion"** is not observable from Claude Code's foreground tool call, which returns output at exit. Name the observer: a second terminal, or a read of a backgrounded command.
4. **Size.** The nine checks hold roughly sixty separate hand observations. Mark the nine intent criteria as the required set and the remainder as supporting, so the required proof is not diluted.

## Recommendations for the merge

1. Adopt the draft's turn writer, column tables and verbatim proof.
2. Replace its stop section with the smaller plan above, and require the timing measurement before any stop code is written.
3. Keep `--json` with `--output-schema`, keep board JSON as lines, and add no `--json` to commands that lack it.
4. Put the resume line, the silent `--post-answer` failure and board text in cells to the owner as decisions.
5. Trim `status ID` to status, prompt, answer and `outcome`.
