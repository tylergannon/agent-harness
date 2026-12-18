# Sprint 0014: Typed data and foundational contracts

Chapter: `CHAPTER-0002` - The headless Zig harness

## Pyramid Index

**L0** Give Zig callers one declaration for a result’s schema, encoding, and validation, and give future provider packages a shared vocabulary for turns and sessions.

- **L1 · Typed results.** Prove the supported JSON shapes against checked-in fixtures. **L2** Implementation steps 2–4 and `zig/COMPATIBILITY.md`.
- **L1 · Public contracts.** Carry resolved access, native identity, usage, and turn outcomes in values with explicit lifetimes. **L2** Implementation step 5 and `zig/src/contracts.zig`.
- **L1 · Safe handoff.** Prove retained bytes survive scratch cleanup and document allocation, cancellation, and dependency rules. **L2** Implementation steps 4 and 6 and the checks in Definition of done.

## Overview

SPRINT-0014 is the first sprint of CHAPTER-0002. The dependency review supersedes the chapter’s illustrative sprint horizon. Deliver a Zig development library for local typed JSON and foundational contracts. Sprint 2 will use those contracts to establish provider infrastructure and independent packages for Codex CLI, Codex app-server, Claude Code, Antigravity, and embedded Pi.

This sprint excludes the provider interface, capabilities, fake provider and conformance suite, real routes, CLI, configuration and selection logic, subprocesses, streaming, timeouts, persistence and recovery, workers and cancellation implementation, workflows, fan-out, and the planner. It also excludes full Polytype parity, arbitrary-schema validation, comment extraction, TypeScript and devalue output, standalone package extraction, releases, and Go or Rust changes.

The Bob compiler pin was verified. The experiment results below come from the recorded run. This draft made no file changes.

## Use Cases

- A caller declares a review result, emits its response schema, and decodes sample answer bytes into a typed value. The caller can read every field after scratch storage is released and the input is overwritten.
- A future adapter can construct a request with the caller’s resolved selection unchanged, surface native identity and events, and report usage and cost when the provider supplies them. Structured output leaves the access selection intact.
- A caller can distinguish invalid schema, a completed turn with an invalid answer, definite failure, and uncertain delivery or outcome. The invalid answer remains retrievable byte for byte, and an uncertain outcome never implies permission to retry.

## Architecture

- Expose one `agent_harness` module under `zig/` with allocator-explicit `schema`, `encode`, and `decode` operations, an owned result, and contract types. A shared comptime traversal defines field presence, names, tags, supported shapes, and type-and-field diagnostics for all three operations. Emit schema bytes at runtime. Keep reflection, parsing, and stringification private.
- Proposed decode path uses a bounded token preflight, then a temporary JSON tree and a deep copy into a result arena. Checking byte length first and depth while scanning prevents over-limit input from reaching tree construction. The tree simplifies tag-last objects and closed-field validation. The extra scan and overlapping tree and result allocations are the cost of that simplicity. Parse integer tokens directly using JSON integer spelling and range checks. Report allocation failures as `OutOfMemory`.
- Proposed contracts cover session and native identity, turn requests and responses, normalized events, per-model usage and cost, and session and turn errors. Use immutable slice views for caller-built values and a single-owner `Owned(T)` for decoded values. Preserve the resolved selection, including route, access, tool filters, provenance, routing settings, and native arguments. Represent usage with a list of model entries. Preserve absent reporting distinctly from zero. Carry the completed result in the invalid-answer variant and native correlation and acknowledgement state in the uncertain variant. Use a byte-safe encoding for original answer bytes in JSON records.
- Document the boundary between serializable data and future runtime controls. The operation borrows its cancellation context, owns any work it starts, and joins on every exit before releasing state. A receiver gets its own retained bytes or an explicit ownership transfer. This sprint establishes the lifetime rules for both in-process and subprocess providers.

## Implementation Plan

1. **Confirm the contract choices before freezing signatures.** Resolve the choices below with the owner. Record the worked-example citations and why each applies. On Bob, use `zig/build.zig` to expose one offline `check` target covering Debug and ReleaseSafe, including expected compile failures. Build consumers against the public module import.
2. **Vendor the four reference schemas and build the comparator.** Copy the upstream files unchanged with their pinned revision, original paths, and BSD Zero Clause license. Compare parsed structures with order-independent object keys, order-sensitive arrays, and full description comparison. Reject duplicate keys on either side. Exercise the comparator with reordered keys, changed array order, changed descriptions, and duplicates.
3. **Implement schema and encoding from the same declarations.** Start with the four fixtures. Add only primitives needed by the agreed contracts and attach a named fixture to each. Keep object and union ordering deterministic. Check bad defaults, invalid metadata, discriminator collisions, recursive declarations, and out-of-scope shapes at compile time. Exercise the diagnostic through each public entry point.
4. **Implement strict decoding and the offline demonstration.** Check byte and container-depth limits before building the tree. Require a single complete JSON value. Enforce presence, duplicates, unknown fields, tags, and integer spelling and range. Port the seven round trips and eleven rejections as behavioral cases, then add limit, empty-list, and numeric boundary checks. Demonstrate that a nested typed result survives scratch release and input overwrite. Inject allocation failures through both scratch and retained-result paths.
5. **Define the public values and exercise them as a downstream caller.** Round-trip each contract family, including every turn error variant, missing versus zero usage, native identity, and full/workspace/read-only selections with tool filters and native arguments. For invalid answers, verify recovery of the original bytes after producer storage is gone, including malformed JSON and non-UTF-8. Document who owns each slice in caller-constructed, borrowed, decoded, and transferred values.
6. **Publish the contracts and qualification evidence.** Link compatibility, ownership and cancellation, and dependency and security notes from `zig/README.md`. Cover dependency alternatives, exact revisions and content hashes, licenses and transitive review, advisory and upgrade ownership, offline verification, and credential-safe diagnostics. Update the root README to show typed JSON and contracts in development, with no provider route or usable harness entry. Record the tested revision, compiler, and results for both modes.

## Files Summary

- `zig/build.zig`, `zig/src/agent_harness.zig`, `zig/src/contracts.zig`, and private `zig/src/typed_json/` implement the public module and local checks. Add `zig/build.zig.zon` if required for module packaging, with an empty dependency set.
- `zig/tests/` contains downstream contract tests, negative compile fixtures, the comparator, and vendored fixtures with provenance. `zig/examples/retained_result.zig` supplies the offline demonstration, exercised by the test target.
- `zig/COMPATIBILITY.md`, `zig/OWNERSHIP.md`, and `zig/DEPENDENCIES.md` document the supported shapes, lifetime and cancellation rules, and dependency policy. `zig/README.md` links these and gives the check command. Root `README.md` records capability status. A Zig-only CI workflow is conditional on the owner’s decision.

## Definition of Done

- From `zig/` on Bob, `test "$(zig version)" = "$(cat .zigversion)" && zig build check` passes in Debug and ReleaseSafe from a checkout with networking disabled and fresh caches. It needs the pinned Zig toolchain and repository files, with zero third-party Zig dependencies.
- Person, Team, Config, and Batch match the vendored schemas in both modes. The comparator checks ordering, descriptions, and duplicate rejection independently. The compatibility table ties each supported shape to a fixture, identifies unsupported shapes and intentional Go-decoder differences, and limits Polytype compatibility claims to verified fixtures.
- All seven recorded round trips and eleven rejections pass. Added tests cover a required empty list, limits exactly at and over both boundaries, duplicate escaped-equivalent names, unknown fields, missing and late tags, trailing JSON, signed integer extrema and overflow, and rejection of quoted, fractional, and exponent forms for integer fields. Negative compile tests assert the diagnostic names the offending type and field.
- The testing allocator sees no leaks when the demonstration releases scratch storage, overwrites the input, and checks every retained field. The decode allocation-failure sweep reports every injected failure as `OutOfMemory` and releases partial allocations.
- A downstream test compiles against the public import and round-trips the contract families. It verifies the resolved selection survives unchanged, all four turn errors remain distinguishable, and the original invalid answer survives source cleanup. Public signatures expose no `std.json` types. Each contract documents its owner, lifetime, and release path. The linked docs and feature grid describe the delivered development library accurately.

## Risks & Mitigations

- The probe did not measure peak memory or adversarial input. Enforce limits before tree construction and cover cheap-to-encode, allocation-heavy inputs in boundary tests. Decide whether to switch to token decoding using Bob measurements if the bounded tree path proves too costly.
- The emitted schemas match specific Polytype fixtures. Codec rules for integer spelling, numeric range, and resource limits are additional constraints and must be documented explicitly. Route-specific schema acceptance will need evidence in later sprints.
- Zig permits copying a value that owns allocations. Use a pointer receiver for `deinit`, document explicit ownership transfer, and test the normal caller and handoff paths. An arena reset invalidates all views of its previous contents.

## Dependencies

- Bob and Zig 0.17.1, pinned by `36b7081:zig/.zigversion` and verified on Bob. Repository guardrails are in `36b7081:zig/README.md:5–29` and chapter intent in `36b7081:docs/chapters/CHAPTER-0002-headless-zig-harness.md:19–24,42–46,66–70`.
- The review probe at `01a26ce4-873d-7920-aee5-06b4808d73b8` provides `shapes.zig:63–194,196–260`, `results.txt:1–24`, and `check.py:8–37`. Its external checkout is a source for fixture provenance, separate from the offline test path.
- Polytype `fd1f0eff0bdb6d7c886a51e60e2b8c207f5440e2` provides `examples/test_options/jsonschema/Person.json:1–6` and `Team.json:1–10`, `examples/optionality/jsonschema/Config.json:1–113`, and `examples/sealed_interface_slices/jsonschema/Batch.json:1–53`. Closed grammar, presence, and tags are supported by `typegrammar/grammar.go:1–32`, `optionality.go:15–92`, and `sealed_union.go:12–50`. The Batch decoder exception is in `examples/sealed_interface_slices/schema_test.go:89–106` and `jsonschema_gen.go:46–48` in the same directory. License is at `LICENSE:1–14`.
- Mission Control’s `semantic-index/README.md:3–26` led to the project-types, Zig design, and allocation routes. Zig `be248cc1fdc3cc654f9ec8ba68514bcb93b204fe` supplies borrow and number behavior in `lib/std/json/static.zig:19–83`, duplicate handling in `lib/std/json/dynamic.zig:133–159`, and allocation-failure testing in `lib/std/testing.zig:1145–1211`. No complete reflected Zig codec surfaced on those routes. `flag2struct` at `faf33af71cf2f7b87597b3c29792c20c27e752e7:src/main.zig:39–60,73–110` walks source ASTs. For ownership, `async-io-examples` at `3b2e8ec165172e9115ee23383481df7d3caf0ff5:example7.zig:6–23` supplies the late-result cleanup example used in the cancellation convention.
- Rust behavioral references at `36b7081` include `crates/agent-harness/src/selection.rs:65–94`, `crates/agent-harness/src/session.rs:154–245`, `crates/agent-harness/src/turn.rs:88–176`, and `crates/agent-harness/src/workflow.rs:145–169`. Use them to check preserved selection, outcome distinctions, and typed answers. The Zig types follow Zig allocation and error conventions.

## Open Questions

The plan is executable against the recommendations below. These choices remain open for owner confirmation before signatures and fixture expectations are frozen.

1. **Required lists.** Recommend accepting `[]` and rejecting both missing and `null` values, matching the Batch schema. Permissive handling would diverge from that schema and change two recorded rejection checks.
2. **Presence.** Recommend `?T = null` for omission and bare `?T` for required-nullable fields. Reject other defaults. Explicit wrappers would make wire intent visible independently of a Zig default.
3. **Descriptions.** Recommend explicit type-level `doc` and by-field `descriptions`, with compile-time checks for invalid metadata. Confirm the declaration names.
4. **Discriminator.** Recommend default `type`, a per-union override for `!kind`, and exact Zig tag names. Check the default with a local fixture and reject payload field collisions.
5. **Shape set.** Recommend the four proven shapes plus only contract-driven primitives. String enums cover access and error kinds, `bool` covers acknowledgement, and finite `f64` can carry provider-reported cost. Keep `i64` for counts and defer other widths and fixed arrays unless a contract demonstrates a need. Attach fixtures to each addition and claim Polytype compatibility only for matched upstream examples.
6. **Unknown keys.** Structured answers are closed. Recommend closed Sprint 1 contract JSON too, with translation of provider payloads at the future adapter boundary. Forward-compatible stored-record reading remains a later design choice.
7. **Diagnostics.** Recommend a Zig error set plus an optional caller-owned diagnostic with a reason and JSON path where available. A bare error set is simpler. Both choices must preserve the completed invalid answer separately from the validation detail.
8. **Limits and parser.** Recommend bounded tree-and-copy with provisional defaults of 1 MiB input and 64 open object or array containers, counting the root container as one. Token-direct decoding may reduce memory and adds complexity for tag-last objects. Confirm the limits against expected answer sizes.
9. **Result ownership.** Recommend `Owned(T).deinit()` backed by the caller’s allocator. A caller-managed arena supports batching, with more responsibility for lifetime and cleanup on errors.
10. **Layout.** Recommend a single public module named `agent_harness` with private codec files and a contracts file. Confirm the import name before Sprint 2 adds provider packages that depend on it.
11. **CI.** Recommend Bob qualification for this sprint. A Zig-path-scoped CI job is an option if the team wants to provision an exact pinned toolchain now.
12. **Record names.** Recommend Zig-native JSON names for foundational contracts. Confirm whether any specific shared fixture warrants matching an existing Rust or Go record field. Store migration is excluded.
