# Sprint 0014: Typed data and foundational contracts for the Zig harness

Chapter: `CHAPTER-0002` - The headless Zig harness

## Pyramid Index

**L0.** Give Zig one internal typed-JSON core (schema, encoder and decoder from one declaration) and the public vocabulary every provider package will compile against. Prove it offline on Bob with one command.

**L1.**
- **Typed core.** Promote the review's 260-line probe into `zig/src/typed/` behind an Agent Harness facade. Add comptime shape validation, a diagnostic, and input and depth limits. No `std.json` type crosses the public boundary.
- **Compatibility as evidence.** Vendor the Polytype fixtures at `fd1f0ef` with provenance and compare structurally in Zig. Claims cover fixture-backed shapes only.
- **Contracts.** Sessions, requests, responses, events, usage and errors as codec-supported Zig types with documented owner, lifetime and release path. Access is carried unchanged.
- **Conventions.** Ownership, allocation and cancellation rules plus dependency and security guidelines under `zig/docs/`, linked from `zig/README.md`.
- **Gate.** Tasks 4 to 9 depend on owner answers to the twelve open decisions. Each has a recommendation.

**L2.**
- Probe: `/home/tyler/.codex/visualizations/2026/12/13/01a26ce4-873d-7920-aee5-06b4808d73b8/shapes.zig` (`schema` L63-L117, `encode` L119-L146, `read` L149-L188, `decode` L190-L194, round trips L219-L241, rejections L248-L260), `check.py`, `results.txt`, `findings.md`.
- Polytype `fd1f0eff0bdb6d7c886a51e60e2b8c207f5440e2` under `/home/tyler/src/agent-harness-token-cache/repos/18e539dc5382b213d8d7d36a/`: `typegrammar/grammar.go:L1-L32`, `optionality.go:L15-L92`, `sealed_union.go:L12-L50`, `internal/schema/generate.go:L14-L79`, `LICENSE:L1-L14`.
- Zig `be248cc1fdc3cc654f9ec8ba68514bcb93b204fe` under `repos/70ac8e94f0a9ad3faaf9edff/`: `lib/std/json/static.zig:L29-L79` and `L796-L812`, `lib/std/testing.zig:L1071-L1098` and `L1145-L1211`, `lib/std/testing/FailingAllocator.zig:L1-L43`, `lib/std/heap/ArenaAllocator.zig:L46-L112`.
- Repository: `zig/README.md` (three promises, before each feature), `docs/chapters/CHAPTER-0002-headless-zig-harness.md`, `docs/rust-index/sources/sessions.md`, `docs/rust-index/sources/workflow.md`, `README.md` feature grid, `SECURITY.md`, `AGENTS.md`.

## Overview

`zig/` holds only `README.md` and `.zigversion` today. This sprint makes it a buildable package that does two things: typed JSON, and the shared types later packages import. It is the first sprint of CHAPTER-0002. It follows the review's revised sequence, which replaces the chapter's illustrative horizon.

**Why this first.** Five provider adapters can only be written in parallel if they agree on what a request, an event, a usage report and a turn outcome are, and on who owns the bytes. Typed answers come first because the contract types themselves go through the codec.

**What the evidence supports.** The probe matched four Polytype schemas (Person, Team, Config, Batch) and passed seven round trips and eleven rejections in Debug and ReleaseSafe on Zig 0.17.1. It tested no size or depth limits. It builds a full parse tree with the testing allocator hard-wired. It did not cover enums, booleans, floats, fixed arrays or other integer widths. This sprint closes the limits and allocator gaps. It widens the shape set only where the owner agrees and a fixture exists.

**Worked-example statement.** The search fits for `std.json` ownership and number options, the allocation-failure helpers and Polytype's closed grammar. The Mission Control index holds no Zig worked example of comptime-reflected schema generation or a typed codec. flag2struct is AST tooling on Zig 0.13 and does not apply. The MIME and XML parser leaves were not opened. The design therefore reasons from the three promises and the probe. `.agents/token-cache.local.json` is absent from this worktree, so use the main checkout's pointer.

**Zig-specific design choices.**
- **Ownership.** Decoding copies every retained byte into the caller's result allocator. Scratch (the parse tree) uses a separate allocator and is freed before return. The result never borrows the input.
- **Errors.** A small closed error set, plus an optional caller-owned `Diagnostic` with a fixed-capacity JSON path and reason. The diagnostic allocates nothing, so reporting cannot fail or leak.
- **Compile-time rejection.** One comptime `validate(T)` walks the type once and raises `@compileError` naming the type and field. Schema, encode and decode all call it, so they can never disagree on what is supported.
- **Open provider names.** Provider and transport are caller-owned strings, not a closed enum. Sprint 2 can then add a provider package without editing the core.
- **Concurrency.** None is introduced. Schema generation and codecs are synchronous and hold no shared state.

**Out of scope.** The provider interface, the fake provider, configuration and access resolution, subprocess work, persistence, any real route, the CLI, workflows, running cancellation, full Polytype parity, a standalone package, release tags, and any Go or Rust change.

## Use Cases

- **Sprint 2 author declares a result type.** They write a Zig struct with `doc` and `descriptions`, call `typed.writeSchema(T, writer)`, `typed.encode` and `typed.decode`, and never open the reflection code.
- **Provider author retains an event.** They decode an event from a reused read buffer into the receiver's arena. The buffer is overwritten and the event stays readable.
- **Workflow author gets a useful failure.** A model answer with a quoted integer fails with `error.WrongType` and a diagnostic such as `$.members[1].age: expected integer`. The raw answer remains available to report as a completed but invalid answer.
- **Author uses an unsupported shape.** A `std.StringHashMap` field or a `?T = 5` default fails the build with a message naming the type and field.
- **Reviewer audits a public type.** Each type's doc comment states the owner, the lifetime and the release call. `zig/docs/ownership.md` holds the general rule.
- **Owner checks a compatibility claim.** From `zig/`, one command reruns every fixture comparison offline with no external checkout.
- **Access is carried, not inferred.** A `Selection` holding `read_only` round-trips unchanged. No function in this sprint reads structured output to adjust it.

## Architecture

**Layout (proposed, decision 10).**

| Path | Role |
| --- | --- |
| `zig/build.zig`, `zig/build.zig.zon` | One module `agent_harness`, zero dependencies. A `check` step runs tests in Debug and ReleaseSafe. |
| `zig/src/root.zig` | Public surface. Re-exports `typed` and the contract types. |
| `zig/src/typed.zig` | Facade: `writeSchema`, `encode`, `decode`, `Owned(T)`, `Limits`, `Diagnostic`, `DecodeError`. |
| `zig/src/typed/{shape,schema,encode,decode}.zig` | Internal. The only files that import `std.json` or use `@typeInfo`. |
| `zig/src/contract/{session,request,response,event,usage,errors}.zig` | Public vocabulary. Plain declarations the codec supports. |
| `zig/testdata/polytype/` | Vendored schemas with `PROVENANCE.md` (revision, source paths, BSD Zero Clause notice). |
| `zig/tests/` | Fixture comparison, round trips, rejections, limits, survival demo, allocation sweep, compile-fail cases. |
| `zig/docs/{typed-json,ownership,dependencies}.md` | Compatibility, conventions and guidelines. |
| `zig/providers/` | Reserved by name in the README only. Nothing is created this sprint. |

**Facade shape.** Signatures use only `std.mem.Allocator`, `*std.Io.Writer`, slices and Agent Harness types.
- `writeSchema(comptime T, w)` and `encode(comptime T, value, w)` write to a caller's writer and allocate nothing themselves.
- `decode(comptime T, result: Allocator, scratch: Allocator, bytes, options) DecodeError!T`. The result allocator should be an arena so a failed decode is reclaimed in bulk.
- `Owned(T)` wraps a value with its arena and a `deinit`. It is the convenience form for callers without an arena (decision 9).
- `options` holds `Limits{ max_input_bytes, max_depth }` and `?*Diagnostic`.

**Decoding flow.**
1. Reject input over `max_input_bytes` before parsing.
2. Enforce `max_depth`. First check whether pinned `std.json` exposes a depth bound. If not, run a single token pre-scan that counts nesting before any tree is built.
3. Parse to a scratch tree with `parse_numbers = false` and duplicate keys as an error, as in the probe (L191).
4. Walk the tree by type. Copy strings into `result`. Parse integers from their tokens with range checks. Count keys to reject unknown fields.
5. Free scratch. Return the value.

Token-level decoding without a tree is the alternative (decision 8). The facade does not change either way.

**Shape rules carried from the probe.**
- Closed objects with `additionalProperties: false`.
- `[]const u8` is a string. Slices are arrays. `union(enum)` of structs is a flat tagged object.
- Presence follows the probe convention pending decision 2. Any other default value is a compile error.
- A union payload field that collides with the discriminator is a compile error.
- Recursive types are rejected at compile time, matching Polytype's schema projection (`internal/schema/generate.go:L14-L79`).

**Fixture comparison.** A Zig test replaces `check.py`. It parses the expected and generated schemas with duplicate keys as an error, then compares structurally. Object key order and whitespace are ignored. Array order and descriptions are significant. This keeps the check inside `zig build` and removes the Python and external-checkout dependency.

**Contract types (behavior read from `docs/rust-index/sources/sessions.md`, designed for Zig).**
- **Identity.** `SessionId`, `RunId`, and native references as byte slices.
- **Selection.** Provider, transport, model, effort, `Access` and tool filter. It is stored and returned unchanged.
- **Request.** Prompt, optional response schema bytes, optional deadline.
- **Response.** `TurnResult` with answer text, optional structured answer bytes, native identity and optional `Usage`.
- **Usage.** Per-model `Tokens` (uncached input, output, reasoning) and `CacheTokens` (reads, writes), plus cost when reported.
- **Events.** A tagged union for text, reasoning, tool progress and lifecycle. Each event owns its bytes.
- **Errors and outcomes.** `SessionErrorKind` (busy, closed, pending, conflict, invalid, unsupported, io). `TurnOutcome` separates completed, invalid output (keeps the completed result), failed, and delivery uncertain (request id, acceptance, reason). Invalid schema is a preparation error raised before dispatch.
- **Release.** Aggregates either live in a caller arena or expose `deinit(allocator)`. The doc comment on each type says which.

**Cancellation.** This sprint writes the convention only: who may request it, that it is idempotent, that the starter joins before returning, and which outcome a cancelled turn reports. Whether an explicit token type lands now is part of decision 7's neighbor in open questions (see item 13).

## Implementation Plan

1. **Record owner decisions.** Put the answers to the open questions in the sprint document with rationale. Tasks 2 and 3 can start before answers arrive. Tasks 4 to 9 take the recommended defaults only where the owner has confirmed them.
2. **Scaffold the build.** Add `zig/build.zig` and `zig/build.zig.zon` with no dependencies. Define `zig build check` to compile and run all tests in Debug and ReleaseSafe. Have the step fail if `zig version` differs from `.zigversion`. Confirm it runs with the network disabled and an empty global cache.
3. **Vendor fixtures.** Copy `Person.json`, `Team.json`, `Config.json` and `Batch.json` from Polytype `fd1f0ef` into `zig/testdata/polytype/`. Write `PROVENANCE.md` with the revision, each source path and the licence text. Add the Go round-trip inputs from `examples/sealed_interface_slices/schema_test.go:L56-L86` as fixture files.
4. **Write the structural comparer.** Implement it as a Zig test helper with the four rules from acceptance 2. Add self-tests: a reordered array must fail, a changed description must fail, a duplicate key in either side must fail, reordered keys must pass.
5. **Build comptime shape validation.** Implement `shape.validate(T)` with errors of the form `agent_harness.typed: unsupported <reason> at <Type>.<field>`. Cover maps, non-null defaults, bare pointers, untagged unions, discriminator collisions and recursion. Add compile-fail cases to the build. Verify the pinned build API for expected compile errors first (earlier releases used `Compile.expect_errors`). If it is missing, run `zig build-obj` through a run step and match stderr.
6. **Port schema, encode and decode.** Move the probe logic into `zig/src/typed/` behind the facade. Replace the hard-wired testing allocator with the `scratch` parameter. Add `Limits`, the depth check and `Diagnostic`. Apply the decisions on presence, discriminator and descriptions.
7. **Port the probe's tests.** The four schema matches run against vendored fixtures. The seven round trips and eleven rejections run through the facade, each asserting the error and, where a diagnostic is supplied, the path.
8. **Add safety and ownership tests.**
   - Oversized input and over-deep nesting return distinct errors before a tree is built.
   - Duplicate keys, unknown fields, quoted integers, fractional and exponent integer spellings, and out-of-range values are rejected. `9223372036854775807` survives.
   - Survival demo: decode, free scratch, overwrite the input with `!`, then read every retained field. Run it under `std.testing.allocator`.
   - Allocation sweep with `std.testing.checkAllAllocationFailures` over `Owned(T).decode` for Config and Batch. Every failure index must return `error.OutOfMemory` and leak nothing.
9. **Add any agreed extra shapes.** For each shape from decision 5, vendor the matching Polytype fixture first, then implement and test. A shape with no fixture is listed as Agent Harness only and makes no compatibility claim.
10. **Define the contract types.** Write `zig/src/contract/*.zig` with owner, lifetime and release documented on each type. Add a round-trip test per type, including a `Selection` with each access level and an invalid-output outcome that keeps its raw answer. Add a test that scans public declarations and fails if a signature mentions a `std.json` type.
11. **Write the documents.**
    - `zig/docs/typed-json.md`: supported shapes with their fixture, unsupported shapes with their compile error, limits and defaults, and deliberate departures from Go decoder behavior (the nil-list case, explicit null for omittable fields).
    - `zig/docs/ownership.md`: allocator parameters and their order, arena versus `deinit`, borrowing during a call, copy on retain, the cancellation convention, and the worked-example statement.
    - `zig/docs/dependencies.md`: acceptance test for a third-party Zig package (need, licence, pinned hash, maintenance, audit of build scripts, vendoring rule), the default of standard library only, and how to report issues. Add a short Zig paragraph to `SECURITY.md` stating current scanners do not cover Zig.
    - Link all three from `zig/README.md` and replace the "once there's a `build.zig`" wording with the real commands.
12. **Update the README.** Change the Zig version cell and the Zig section to say foundations are in development with a typed-data library and no provider route. Leave every capability row as a dash.
13. **Verify and land.** Run `zig build check` from a clean cache on Bob and record the output in the PR. Open the PR against `dev`. After merge, run `just install-dev` and remove the task worktree as `AGENTS.md` requires.

## Files Summary

**New**
- `zig/build.zig`, `zig/build.zig.zon`: build, `check` step, compiler pin guard.
- `zig/src/root.zig`, `zig/src/typed.zig`: public surface and facade.
- `zig/src/typed/shape.zig`, `schema.zig`, `encode.zig`, `decode.zig`: internal reflection and `std.json` use.
- `zig/src/contract/session.zig`, `request.zig`, `response.zig`, `event.zig`, `usage.zig`, `errors.zig`: public vocabulary.
- `zig/testdata/polytype/{Person,Team,Config,Batch}.json`, `PROVENANCE.md`, round-trip input fixtures.
- `zig/tests/`: comparer, schema, round-trip, rejection, limits, survival, allocation sweep, compile-fail and public-signature tests.
- `zig/docs/typed-json.md`, `zig/docs/ownership.md`, `zig/docs/dependencies.md`.
- `docs/sprints/SPRINT-0014.md` and its ledger entry.

**Changed**
- `zig/README.md`: build and watch commands, links to the three documents.
- `README.md`: Zig version cell and Zig section.
- `SECURITY.md`: one paragraph on Zig coverage.
- `.gitignore`: `zig/.zig-cache/` and `zig/zig-out/` if not already ignored.
- `Justfile` and `.github/workflows/`: only if decision 11 chooses a recipe or CI job.

**Untouched**
- `crates/`, `Cargo.*`, `third_party/`, and all Go material.

## Definition of Done

Each check runs from `zig/` on Bob unless stated.

1. `test "$(zig version)" = "$(cat .zigversion)"` passes. `zig build check` passes in Debug and ReleaseSafe with the network disabled and a fresh cache. `build.zig.zon` lists no dependencies.
2. The four schema comparisons pass against `zig/testdata/polytype/`. `PROVENANCE.md` names revision `fd1f0eff0bdb6d7c886a51e60e2b8c207f5440e2` and each source path. The comparer's four self-tests pass.
3. Seven round trips and eleven rejections pass through the facade with the errors the probe recorded.
4. The survival demo passes under `std.testing.allocator` with scratch freed and input overwritten before any field is read.
5. The allocation sweep reports no leak and returns `error.OutOfMemory` at every induced failure.
6. `zig/docs/typed-json.md` has a table where every supported shape names a fixture file. Every unsupported shape listed has a compile-fail case in the build. The Go decoder departures are stated.
7. Limit tests pass for input size, depth, duplicate keys, unknown fields, integer spelling and integer range. Defaults are written in the document.
8. Every contract type round-trips. Each carries owner, lifetime and release documentation. The public-signature test finds no `std.json` type. `grep -rn 'std.json' zig/src` matches only files under `zig/src/typed/`.
9. A compile-fail case shows a message containing both the type name and the field name.
10. `zig/README.md` links the three documents. `README.md` describes Zig as foundations in development with no usable route, and all Zig capability rows remain dashes.
11. `git diff --stat dev` shows no change under `crates/`, `Cargo.toml`, `Cargo.lock` or `third_party/`.
12. The PR is merged into `dev`, `just install-dev` has run, and the task worktree is removed.

## Risks & Mitigations

- **Reflection API drift.** The probe relies on 0.17.1 type-info fields (`field_names`, `field_types`, `field_attrs`, `defaultValue`). Mitigation: the pin guard in the build, and all reflection confined to `zig/src/typed/`.
- **Depth bound may not exist in `std.json`.** A deeply nested input could exhaust the stack while building the tree. Mitigation: confirm in pinned source during task 6. Fall back to a token pre-scan. Test with nesting far past the cap.
- **Peak memory.** Tree plus result roughly doubles the input footprint. Mitigation: the input cap bounds it this sprint. Record a measured peak for the largest fixture in the PR. Token decoding stays available behind the same facade.
- **Contracts frozen too early.** Types written before any provider exists may not fit. Mitigation: mark them unstable in the README, keep provider names open strings, and expect Sprint 2's fake provider and thin Codex CLI route to revise them.
- **Fixtures for extra shapes may not match.** Polytype's enum or numeric schemas may differ from the obvious Zig mapping. Mitigation: vendor and compare before claiming. Otherwise list the shape as Agent Harness only.
- **Compile-fail testing support.** The build API for expected errors may have changed. Mitigation: the run-step fallback in task 5.
- **Overclaiming.** A passing check can read as Polytype parity or a usable harness. Mitigation: the compatibility table, the grid wording, and no version tag.
- **Cargo-culting Rust.** Copying Rust record names and error enums wholesale would import Rust's ownership model. Mitigation: decision 12 is explicit, and each type documents its Zig owner and release path.
- **Stray shared-file edits.** `Justfile`, CI and `SECURITY.md` are shared. Mitigation: touch them only as listed, and scope any CI job to `zig/**` paths.

## Dependencies

- **Machine and compiler.** Bob, native `x86_64-linux`, `/usr/bin/zig` at 0.17.1 (confirmed during drafting).
- **Third-party code.** None. Zig standard library only.
- **Read-only sources.** The probe directory, Polytype at `fd1f0ef` and Zig at `be248cc` in `/home/tyler/src/agent-harness-token-cache`. They are needed once for vendoring and citations. The finished checks need none of them.
- **Token-cache pointer.** `.agents/token-cache.local.json` from the main checkout.
- **Owner input.** Answers to the open questions before tasks 4 to 9 take a non-default path.
- **Prior work.** Commits `92598f2`, `c5827c7`, `8bbae0d` and `36b7081`. No dependency on SPRINT-0011 or SPRINT-0013 code.
- **Downstream.** Sprint 2 (provider interface, fake provider, per-provider packages) builds on this. No Go or Rust release waits on it.

## Open Questions

Each item is the owner's call. The recommendation is the default this draft assumes.

1. **Empty or null lists.** Reject both `{}` and `{"events":null}` for a required list, following the generated schema. Recommended: yes, and record it as a departure from the Go decoder.
2. **Presence convention.** `?T = null` for omittable and bare `?T` for required-nullable, or explicit `Optional(T)` and `Nullable(T)` wrappers. Recommended: the default-value convention. It is proven and reads as ordinary Zig. The cost is that the meaning hangs on a default a reader can miss.
3. **Descriptions.** `pub const doc` and `pub const descriptions` on the type. Recommended: keep them, and make a `descriptions` entry naming a non-existent field a compile error.
4. **Discriminator.** Recommended: default `type` to match Polytype, overridable per union with a declaration, with `!kind` used for the Batch fixture. This needs a small fixture to back the `type` default.
5. **Shape set.** The contract types want booleans and string enums (access, error kinds). Cost needs a float or a decimal string. Recommended: add booleans and string enums with fixtures from `examples/basictypes` and `examples/enums_stringmode`. Represent cost without floats unless you want floats now. Defer other integer widths and fixed arrays.
6. **Unknown fields.** Recommended: structured answers and Zig-owned records stay closed. Provider wire events are parsed by provider packages in Sprint 2 and are not bound by this rule. Do you want a per-type tolerant mode now?
7. **Error reporting.** Recommended: error set plus optional caller-owned `Diagnostic` with a fixed-capacity path. The invalid-output outcome keeps the raw answer bytes.
8. **Decoding strategy and caps.** Recommended: keep tree-then-copy this sprint with defaults of 4 MiB input and depth 64, both overridable per call. Are those caps acceptable?
9. **Result ownership.** Recommended: both. The primitive takes a caller arena, and `Owned(T)` with `deinit` is the convenience form.
10. **Package layout.** Recommended: one `agent_harness` module with `typed` and `contract` namespaces now, and `zig/providers/<name>/` reserved for Sprint 2. Alternative: separate `typed` and `contract` modules from the start.
11. **CI.** Recommended: Bob only this sprint, with a `just zig-check` recipe. Add a pinned CI job scoped to `zig/**` once a provider exists. Do you want the CI job now?
12. **Record compatibility with Rust.** Recommended: do not promise it. Reuse Rust's JSON field names where there is no Zig reason to differ, and make no on-disk compatibility claim without a shared fixture.
13. **Cancellation handle.** Not in the intent's list. Should an explicit cancel token type land now, or only the written convention and the outcome vocabulary? Recommended: convention only, and decide the handle in Sprint 2 after checking `std.Io` cancellation in the pinned source.
