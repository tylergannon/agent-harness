# Sprint 0023 Merge Notes

## Planning Lanes

- Claude (Fable 5.2) and Codex (Astra 6.3), both called through `zig/zig-out/bin/agent`. Gemini off.
- Drafts ran as plain turns. The critique round ran as two named peers on a `sprint-0023` board, each posting a ten-line summary. Each critic reviewed the other model's draft only.

## Claude Draft Strengths

- One table that sends every line printed today to its new place.
- One closed `Status` enum, one `statusOf(err)` function, exit code derived from the status.
- Signal handling kept small: handle `SIGHUP`, shorten the kill grace, leave the session as a cancel leaves it today.
- `agent status ID` as the turn's own document plus two lines, so a lost answer is recovered with one command.
- Measured the encoder on the proposed shapes before designing around it.

## Codex Draft Strengths

- The header flushed at `announce`, before the provider starts, in the locked order.
- The `resume:` line and `answer:` marker written outside the TOON encoder, because the encoder would quote a shell command and break copy and paste.
- Exact answer bytes with no added newline, proven by `cmp` against the saved run.
- One invocation-owned output value with a closed mode, borrowed by `Sink`, which removes the `reported` flag.
- Found a real bug: `board read --limit` prints a cursor that skips messages.
- Baseline runs of the current binary for the failure cases.

## Consensus Themes (independently proposed in both drafts)

- Rendering stays in CLI code. No library API change.
- Small typed row structs encoded with `absent_as_null`; hand-written formatters deleted.
- `inspect` is replaced by `status`, with no alias.
- A nonblocking shared probe of `owner.lock` tells a running turn from a stopped one.
- No code reads the detected caller in this sprint.
- Proof is by hand, with real models, in scratch projects with their own state directory.

## Valid Critiques Accepted

- Keep every answer byte. The Claude draft added a final newline (Codex critique).
- Keep `sessions --json` unchanged. The status column lives in the table only (Codex critique).
- `status ID` has to ship before the signal work, which needs it for its proof (Codex critique).
- Do not delete a user's `--result-file` while resolving its path (Codex critique).
- Measure how long a stop takes today before writing any stop code (Claude critique).
- Drop the second signal flag, the three delivery classes, discarded results and resumable-after-signal sessions (Claude critique).
- Keep `--json` with `--output-schema` working; drop the argv pre-scan for format flags (Claude critique).
- State and prove the rule that `error:` is present exactly when the exit code is not 0 (Claude critique).
- Name who observes the early header, since Claude Code's foreground call returns output only at exit (Claude critique).
- "Record any unavailable route as unverified" is not allowed. Only routes that are demonstrated get stop changes (Claude critique).
- The first pull request in the Codex draft was too large (Claude critique).

## Critiques Rejected (with reasoning)

- Encode the `status ID` answer as a TOON string (Codex critique). An escaped one-line answer is what the sprint rejects for the turn; the same reasoning applies to reading it back.
- Budget the whole app-server signal path with confirmed and unconfirmed outcomes (Codex critique). The owner's rule is that a cancelled turn is one nobody wants. Send the interrupt, save, exit.
- Separate status words for `cancelled`, `unsupported` and `uncertain` as failure words (Codex draft). Control receipts keep their own words; the failure list stays short.

## Interview Refinements Applied

- **Resume line.** Short form: `agent --resume ID --access LEVEL 'PROMPT'`. The owner does not accept "a different implementation on PATH" as a real concern. A Debug build may print its own path.
- **`status ID`.** Prints the whole answer. The orchestrator decides agent-facing output choices as the agent that uses them.
- **`--result-file`.** No known user. It keeps holding the answer and gets no new design.
- **Board commands.** Out of scope. Their output is untouched.
- **Scope.** The owner restated that this sprint is the normal session output. Secret, config and board receipts are out.

## Final Decisions

- One pull request, built in three steps: the turn and its failure; `status ID` with the three list tables; stopping on a signal. The owner rejected three pull requests.
- Header (`session`, `access`, `resume`) prints before the provider starts. `posted` and `warning` lines, when present, print just before `answer:`.
- Eight failure words: `usage`, `not_found`, `busy`, `closed`, `idle`, `timeout`, `interrupted`, `failed`. The status view adds `running`.
- `agent inspect ID` becomes a usage error that names `agent status ID`, so the old spelling cannot be read as a prompt and spend tokens.
- The signal work starts with a measurement and changes only routes that are demonstrated.
- Two findings go to issue 98 and stay out of this sprint: the `board read --limit` cursor bug, and the use-after-free when the final save fails.
