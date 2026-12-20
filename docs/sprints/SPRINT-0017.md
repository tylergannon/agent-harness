# Sprint 0017: What should the generated Zig JSON reader remember?

Chapter: `CHAPTER-0002` - The headless Zig harness

Status: **done** (historical record — codec extracted to [`tylergannon/json.zig`](https://github.com/tylergannon/json.zig))

## Summary

Sprint 0017 investigated storage planning, workspace reuse, and comptime reader design for the Zig 0.17.1 typed JSON codec following [SPRINT-0016](SPRINT-0016.md):

- **Planned** in commit `a532777` (#41) and **documented** with standalone proofs, experiments, and benchmarks in commit `57bcbd8` (#49).
- **Superseded** in-tree by the clean-sheet [SPRINT-0018](SPRINT-0018.md) codec implementation merged in commit `2d91815` (which removed the draft sprint plan and proposed architecture once the clean-sheet design landed).
- **Extracted** together with the Zig JSON codec, benchmarks, and experiments into the standalone [`tylergannon/json.zig`](https://github.com/tylergannon/json.zig) package in commit `dfebe26` (#57).

## Current pointers

- Codec overview and usage in this repository: [zig/README.md](../../inspiration/zig/README.md#typed-json-answers) and [zig/src/root.zig](../../inspiration/zig/src/root.zig) (`agent.codec`)
- Chapter context: [CHAPTER-0002](../chapters/CHAPTER-0002-headless-zig-harness.md)
- Standalone codec repository: [`tylergannon/json.zig`](https://github.com/tylergannon/json.zig)
