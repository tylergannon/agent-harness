# Sprint 0021 Draft — Native event fidelity and accounting

## Overview

Give the Zig 0.17.1 headless CLI and blocking library a faithful view of Claude Code print mode `stream-json` and Codex `exec` JSONL. Match upstream Go and Rust behavior wherever these routes expose it. Add no providers, steering features or process changes.

## Use cases

- A terminal shows text and reasoning as they arrive, marks step boundaries, and explains retry delays or permission denials.
- A library client displays a tool’s parsed arguments, follows nested work, and attaches a delayed failure to the original call.
- A billing client distinguishes model subtotals, run totals and resumed session usage without charging twice.

## Architecture

Use one synchronous decoder per route and a shared Zig tagged union. Each event carries a stable sequence number, provider, available native IDs and a typed payload. Distinguish deltas, snapshots and final values so clients know whether to append or replace.

Preserve every native frame verbatim in private run files before decoding. Emit only allowlisted progress fields on stderr, one JSON object per line. Reserve stdout for the final answer. Keep full native items available to library callers without copying arbitrary provider JSON into public logs.

Invoke callbacks inline with borrowed slices valid until return. Copy retained state before releasing frame storage. The result owns its answer, accounting and retained file paths. Calling `deinit` frees memory and leaves run files intact.

## Phased implementation

1. **Define the contract.** In `events.zig`, define step, text, reasoning, tool, diagnostic and usage payloads. Include parent IDs, tool status, progress, output and error details. Preserve reported retry attempts, delays and permission decisions. Leave absent fields null.

2. **Reconcile Claude blocks.** In `claude.zig`, key blocks by parent scope, message ID and block index. Accumulate partial input JSON until complete. Emit text and reasoning fragments once. Treat completed assistant blocks as authoritative snapshots, filling gaps and replacing disagreements without replaying prefixes. Support completed blocks alone. Track calls by `tool_use_id` across steps, link nested events through `parent_tool_use_id`, and match later tool results even when interleaved. Correlate progress by ID. Keep unresolved calls pending.

3. **Forward Codex items.** In `codex.zig`, retain each complete native item on start, update and completion, including unfamiliar variants. Project known fields by item ID. Treat repeated snapshots as replacements. Emit incremental content and step boundaries only when supported by native evidence.

4. **Reconcile accounting.** In `usage.zig`, preserve reported input, output, cache read, cache write and reasoning counts with provider semantics. Keep Claude `modelUsage` by model alongside authoritative aggregate totals. Never add both. Preserve reported USD separately at each scope. Never infer prices. For Codex resume, replace cumulative snapshots and subtract a verified prior baseline for the same session. Mark run usage unknown if counters regress or the baseline is missing.

5. **Wire both surfaces.** In `run.zig`, connect capture, decoding, callbacks and result ownership. In `cli.zig`, serialize public progress. In `events_test.zig`, replay synthetic traces through both surfaces.

## Files summary

Seven proposed files cover one contract, two decoders, accounting, library integration, CLI output and replay tests. Reuse existing equivalents where available.

## Definition of done

- Replay tests cover fragmented arguments, duplicate completions, nested calls, late errors, unknown items, retries, denials, multiple models and resume. Check allocator cleanup and result validity after decoder teardown.
- Manually run Claude print with streaming, tool use and nested work. Compare callback order, reconstructed answer, model counts and USD against retained frames.
- Manually run Codex exec with a tool, then resume. Verify full items and reconcile cumulative and incremental counts against both runs.
- On both routes, parse every stderr line, compare stdout with the owned answer and verify private fields stay private. Record redacted evidence.

## Risks and mitigations

Schema drift can hide data. Preserve unknown frames and test missing fields. Release completed block buffers promptly to limit memory.

## Dependencies

Existing runners, run storage, Zig standard library and authenticated CLIs for live proof.

## Open questions

- Which tool fields may appear publicly?
- Where is the trusted resume baseline stored?
