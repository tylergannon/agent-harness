# Raw turn replay and run evidence

The archived drivers exchange raw attempts. A tape holds replay inputs, while the watchable journal records workflow decisions and outcomes.

- For offline rehearsal, pass a borrowed slice of `Step` values to `TapeDriver.init`, keep it alive through replay and check `remaining()`. Script output, usage, interruption and continuation eligibility. `src/workflow/driver.zig:L145-L160` `src/workflow/driver.zig:L179-L197`
- Match the first unused step by optional role, session and attempt. Prompt text and generation do not participate. Skipping a turn can consume an earlier answer for the same session and attempt. A miss logs a call but returns an undispatched failure. `src/workflow/driver.zig:L212-L231` `src/workflow/driver.zig:L266-L292`
- Tape emits a final text delta for completed and invalid output. An uncertain outcome prevents further turns on that session. `src/workflow/driver.zig:L212-L214` `src/workflow/driver.zig:L233-L262`
- To capture a rehearsal, wrap the source in `RecordDriver` and feed `tape()` to the next driver while the recorder lives. It copies dispatched reports, including rejected bytes, into its own arena. `src/workflow/driver.zig:L317-L347` `src/workflow/driver.zig:L363-L392`
- To change backends, follow the comptime driver contract. Typed repair stays above it. The archived live driver accepts only local Codex and requires resume capability, certainty and a native ID to continue. `src/workflow/driver.zig:L1-L15` `src/workflow/driver.zig:L69-L84` `src/workflow/driver.zig:L109-L116`
- For evidence, create a fresh `run.jsonl` exclusively. Failed initialization can discard the newly created file. Each encoded object carries UTC milliseconds and a zero-based sequence number. `src/workflow/journal.zig:L172-L194` `src/workflow/journal.zig:L204-L212` `src/workflow/journal.zig:L244-L281`
- Correlate context provenance, rejected attempts and final results by session, scope and generation. Excerpts cap at 16 KiB. Typed results use a separate raw JSON field. `src/workflow/journal.zig:L19-L28` `src/workflow/journal.zig:L87-L126` `src/workflow/journal.zig:L263-L273`
- Required writes block the announced action on error. Best-effort failures increment `dropped`. Cancellation is blocked during append and failed truncation after a partial write permanently faults the journal. `src/workflow/journal.zig:L214-L242`
