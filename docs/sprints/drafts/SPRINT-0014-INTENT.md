# SPRINT-0014 Intent

Chapter: `CHAPTER-0002` - The headless Zig harness

## Orientation

Agent Harness is a headless library and `agent` CLI for running and composing coding-agent sessions across providers, shipped in Rust today with an independent Zig 0.17.1 implementation now starting from typed JSON results and foundational public contracts.

## Seed

Plan the first Zig sprint: **typed data and foundational contracts**. The owner wants to reach a point where the Codex CLI, Codex app-server, Claude Code, Antigravity and embedded Pi adapters can be written in parallel. That requires solving typed answers first and fixing the shared vocabulary every later package compiles against. The review that produced this sequence supersedes the chapter's illustrative sprint horizon.

Sprint 1 covers four things:

- Zig-native JSON Schema generation and codecs from one set of Zig declarations, compatible with Polytype on a stated set of shapes.
- Public types for sessions, requests, responses, events, usage and errors.
- Written ownership, allocation and cancellation conventions.
- Dependency acceptance and security guidelines for Zig.

## Constraints

- **Zig only.** `AGENTS.md` forbids automatic ports and cargo-culting. Rust is behavioral evidence. No Rust or Go change is authorized, and nothing here blocks their releases.
- **Bob with the pinned compiler.** `zig/.zigversion` is `0.17.1`; `/usr/bin/zig` on Bob reports 0.17.1. Check with `test "$(zig version)" = "$(cat .zigversion)"` from `zig/`.
- **Worked example before design.** `zig/README.md#before-each-feature` requires a cited example by revision, file and lines, or a statement of where the search came up empty.
- **Three promises.** Allocate by lifetime, communicate by value, join before returning (`zig/README.md#three-promises`).
- **Reflection and `std.json` stay internal.** Callers see Agent Harness types and functions. No `std.json.Value`, `Parsed(T)` or `Stringify` in public signatures, and no extraction into a standalone package this sprint.
- **Four examples are evidence, not parity.** Compatibility claims are limited to shapes with a checked fixture.
- **Access.** Types that carry access must be able to hold the caller's resolved selection unchanged. Nothing infers restrictions from structured output.
- Keep the README feature grid accurate. Zig is currently "in design"; a typed-data library with no provider route is still not a usable harness.

## Recent work

- SPRINT-0011 shipped the Rust compiled planner with `Scope`; SPRINT-0013 added `fan_out` with caller-defined stopping and join-before-return. Both are done and outside CHAPTER-0002.
- Commits `92598f2`, `c5827c7`, `8bbae0d` and `36b7081` defined the three implementations, the three promises, the compiler pin, CHAPTER-0002 and the Rust feature index. Repository HEAD is `36b7081`.
- CHAPTER-0002 has no sprints yet. SPRINT-0014 is its first.

## Prior art

**The review's isolated experiment** (`/home/tyler/.codex/visualizations/2026/12/13/01a26ce4-873d-7920-aee5-06b4808d73b8/`):

- `shapes.zig` (260 lines, no dependencies) derives schema, encoder and decoder from the same declarations by comptime traversal: `schema` L63-L117, `encode` L119-L146, `read` L149-L188, `decode` L190-L194.
- `results.txt` records 3 of 3 tests passing and four schema matches (Person, Team, Config, Batch) in both Debug and ReleaseSafe.
- Seven round trips (L219-L241) run after the parse tree is freed and the input buffer is overwritten with `!` (L196-L208). Eleven rejections (L248-L260) cover missing fields, explicit null, missing, unknown and repeated tags, extra keys, quoted integers and overflow.
- Integers are read from unparsed number tokens (`parse_numbers = false`, L152 and L191), so the maximum signed 64-bit value survives.
- `check.py` compares structurally against Polytype `fd1f0eff0bdb6d7c886a51e60e2b8c207f5440e2`. It needs an external checkout, so it is not yet a repository-local check.
- `findings.md` states the limits: no peak-memory or adversarial-size test, a full input tree plus a separate result, and untested enums, fixed arrays, shared references, other numeric types, dates and other tag choices. Comment extraction and comptime schema bytes were not tried.

**Mission Control routes followed** (from `semantic-index/README.md`; citations are relative to `/home/tyler/src/agent-harness-token-cache`):

- `routes/project-types/topics.md` → `sources/polytype/type-model-and-schema.md`. Polytype's grammar is closed ordered objects, explicit field presence and resolved union tags, with no map, any or general anyOf: `repos/18e539dc5382b213d8d7d36a/fd1f0eff0bdb6d7c886a51e60e2b8c207f5440e2/typegrammar/grammar.go:L1-L32`. `Optional[T]` rejects JSON null and `Nullable[T]` is a required key: `.../optionality.go:L15-L92` (L15-L46 opened and confirmed). The default discriminator is `type`: `.../sealed_union.go:L12-L50`. Schema projection rejects recursion and bounds named nesting at 100: `.../internal/schema/generate.go:L14-L79`. The license is BSD Zero Clause (`.../LICENSE:L1-L14`), so fixtures can be vendored with provenance.
- `routes/zig-design/topics.md` and `routes/zig-allocation/topics.md` → `sources/core/70ac8e94f0a9ad3faaf9edff.md`. `Parsed(T)` owns an arena and slice parsing may borrow the input: `repos/70ac8e94f0a9ad3faaf9edff/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/static.zig:L29-L79` (confirmed). Missing fields fall back to defaults, which alone cannot separate omittable from required-nullable: `.../lib/std/json/static.zig:L796-L812` (confirmed). Allocation-failure sweeps: `.../lib/std/testing.zig:L1071-L1098` and `L1145-L1211`; `FailingAllocator` at `.../lib/std/testing/FailingAllocator.zig:L1-L43`. Arena reset and deinit are not thread-safe: `.../lib/std/heap/ArenaAllocator.zig:L46-L112`.

**What fits and what was missing:**

- Fits: the `std.json` ownership and number options, the allocation-failure test helpers, and Polytype's closed grammar as the compatibility target.
- Missing: the index holds no Zig worked example of comptime-reflected schema generation or a typed codec. The nearest reflection leaf, flag2struct (`sources/applications/0043aa1c9d6cc53733c6d118.md`), is AST tooling on Zig 0.13 and does not apply. The MIME and XML parser leaves were not opened. The index itself says it establishes no complete Zig provider client.
- `.agents/token-cache.local.json` is absent from this worktree. `zig/README.md` says to use the main checkout's pointer. Nothing was synced.
- The 14 Polytype example directories include enums, refs, union types and basic types beyond the four proven.

## Relevant code

- `zig/` holds only `README.md` and `.zigversion`. There is no `build.zig`, `build.zig.zon`, source, test or Zig CI. `Justfile` and the GitHub workflows have no Zig entries.
- Rust contracts to read for behavior, not to translate:
  - `docs/rust-index/sources/sessions.md` covers `SessionRecord`, `RunRecord`, `TurnResult`, `Usage`, `Tokens`, `CacheTokens`, `Event`, `Progress`, `CancelToken`, `SessionErrorKind` (Busy, Closed, Pending, Conflict, Invalid, Unsupported, Io) and `TurnError` (InvalidSchema, InvalidOutput, Failed, DeliveryUncertain), citing `crates/agent-harness/src/session.rs` and `turn.rs`.
  - `docs/rust-index/sources/workflow.md` covers `run_structured::<T>`, which derives a schema, validates and decodes.
- `SECURITY.md` describes Rust-only scanning. It has no Zig dependency policy.

## Chapter goals served

- **Typed turns:** derive the response schema from a supported Zig result type, validate the answer and decode it.
- **Session API:** distinguish an invalid schema, a completed but invalid answer, a definite failure and an uncertain outcome. Report usage and cost when available.
- **Ownership and concurrency:** a retained event or review owns its bytes after the producer reuses its buffer.

## Acceptance

1. From `zig/` on Bob, one documented command builds and runs all tests offline with 0.17.1, in Debug and ReleaseSafe, with no third-party Zig dependency.
2. Schemas for Person, Team, Config and Batch match vendored Polytype fixtures under a repository-local check. Fixtures record the source revision and paths. The comparison ignores whitespace and key order, preserves array order, rejects duplicate keys and compares descriptions.
3. The seven round trips and eleven rejections from the experiment pass as repository tests against the internal implementation.
4. An offline demonstration decodes a typed result, then frees scratch storage and overwrites the input bytes before reading every retained field. It runs under the testing allocator with no leak.
5. An allocation-failure sweep over decoding shows no leak and no swallowed out-of-memory error.
6. A compatibility document lists supported shapes, each tied to a fixture, and lists unsupported shapes that fail at compile time. It states where Agent Harness deliberately departs from Go decoder behavior.
7. Safety limits are explicit and tested: maximum input size and nesting depth, duplicate keys, unknown fields, integer spelling and range.
8. Public types for sessions, requests, responses, events, usage and errors compile and round-trip through the codec. Each documents who owns its bytes and how it is released. No public signature exposes `std.json` types.
9. Ownership, allocation and cancellation conventions and the dependency and security guidelines are written under `zig/` and linked from `zig/README.md`.
10. The README feature grid and Zig section reflect the new state without implying a usable route.

## Exclusions

- Provider interface, capability declarations, fake provider and conformance tests (Sprint 2).
- Configuration, role resolution and access selection logic.
- Subprocess supervision, streaming, timeouts, persistence and recovery.
- Any real route, the CLI, workflow scopes, fan-out and the planner.
- Running workers or implementing cancellation. This sprint only writes the convention and shapes the types to carry it.
- Full Polytype parity, TypeScript or devalue output, a general schema validator for caller-supplied schemas, and comment extraction.
- A standalone typed-JSON package, release tags or Zig artifacts.
- Any Go or Rust change.

## Success criteria

- A Sprint 2 author can declare a result or event type and get schema, encoding and decoding without reading the reflection code.
- Every compatibility claim is reproducible from the repository alone with one command.
- A reviewer can find, for each public type, its owner, its lifetime and its release path.
- An unsupported shape fails the build with a message naming the type and field.

## Unresolved decisions

1. **Empty or null lists.** Polytype's Go decoder accepts `{}` and `{"events":null}` for a required list and its encoder then rejects the nil slice (`examples/sealed_interface_slices/schema_test.go:L89-L106`, `jsonschema_gen.go:L46-L48`). The review recommends following the generated schema and rejecting both. Confirm.
2. **Presence convention.** The experiment uses `?T = null` for omittable and bare `?T` for required-nullable. The alternative is explicit wrapper types mirroring Polytype's `Optional` and `Nullable`. Any other default is a compile error either way.
3. **Descriptions.** Explicit `doc` and `descriptions` declarations on the type, as in the experiment, or another metadata form.
4. **Discriminator.** Polytype defaults to `type`; the proven example uses `!kind`. Choose the default and whether it is configurable per union.
5. **Shape set for this sprint.** Whether to add booleans, floats, enums, other integer widths and fixed arrays now because the public types need them, each with its own fixture, or to keep exactly the four proven shapes plus whatever the public types strictly require.
6. **Unknown fields.** Structured answers are closed. Decide whether stored records and provider-facing events are also closed or tolerate unknown keys for forward compatibility.
7. **Error reporting.** A bare Zig error set, or an error plus a caller-owned diagnostic carrying the JSON path and reason. The four-way turn outcome distinction needs the completed but invalid answer to stay retrievable.
8. **Decoding strategy and limits.** Keep the full-tree-then-copy approach with a size and depth cap, or decode from tokens. Pick the default caps.
9. **Result ownership handle.** Return a value plus a caller-supplied arena, or an owning wrapper with `deinit`.
10. **Package layout.** Module names and directory structure under `zig/`, chosen so Sprint 2 can add one package per provider without editing the core.
11. **Zig checks in CI.** Bob-only for now, or a pinned 0.17.1 job scoped to `zig/` changes.
12. **Record compatibility.** Whether Zig usage, event and session shapes should match the Rust on-disk JSON names. The chapter excludes migrating stores, but shared fixtures may still be wanted.
