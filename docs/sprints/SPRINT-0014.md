# Sprint 0014 · Typed JSON for the Zig harness

Chapter: `CHAPTER-0002` - The headless Zig harness

## Pyramid Index

**L0.** Study what the five routes actually send and receive. Then build a Zig codec that derives JSON Schema, encoding and decoding from one declaration. The caller supplies result and scratch allocators and gets a plain `T`.

**L1.**
- **Evidence first.** Trace real payloads through all five adapters before choosing the parsing strategy and schema writer details. Record any evidence for a route-specific exception.
- **Schema baseline.** Use the [OpenAI Structured Outputs subset](https://developers.openai.com/api/docs/guides/structured-outputs#supported-schemas) for model answers. Zig types determine nullability. Compile-time `json_schema` metadata determines key presence.
- **Codec and storage.** `Codec(T)` shares compile-time shape rules across `writeSchema`, `encode` and `decode`. The caller controls the two allocation lifetimes.
- **Prove it offline.** Replay representative cases, compare Polytype fixtures and show that a caller can keep one finding after releasing a decoded review.

**L2.** [Study the routes](#1-study-provider-payloads) · [Apply the schema rules](#presence-and-nullability) · [Design the parser and writer](#2-design-the-parser-and-writer) · [Build and test](#3-build-and-test-the-typed-core) · [Definition of done](#definition-of-done) · [References](#references)

## Overview

The first sprint of [the Zig chapter](https://github.com/tylergannon/agent-harness/blob/36b70811d745b620a95e5e6a8a8fe2dba994c0bb/docs/chapters/CHAPTER-0002-headless-zig-harness.md) delivers the typed JSON foundation inside Agent Harness. The central use case is a caller who declares a `Review`, supplies its schema to a model and decodes an answer from a saved turn. Use small examples to exercise that path.

**What is settled.** OpenAI’s supported JSON Schema constructs are the baseline for model answers. Implement the portion this sprint exercises. Polytype supplies worked examples. Record intentional differences and keep the reference fixtures unchanged.

**What the study decides.** The first task determines how routes deliver and compose schemas, how answers arrive and where a demonstrated exception belongs. Complete it before settling the parser strategy, writer composition and remaining interface details. Keep provider envelopes separate from the answer schema.

**Sprint 2 owns** provider interfaces and packages, configuration and selection, operational and session contracts, cancellation machinery, transport, persistence and final wire formats. This sprint adds no route, live dispatch, subprocess, worker, CLI, workflow, general schema interpreter, standalone library, release or Rust or Go change.

## Implementation and review

[Codec(T)](https://github.com/tylergannon/agent-harness/blob/779a1780be30cef753a9c29fca804c24ce4aba18/zig/src/root.zig) is the first Zig module. See the [route evidence](https://github.com/tylergannon/agent-harness/blob/779a1780be30cef753a9c29fca804c24ce4aba18/zig/docs/provider-payloads.md), [schema decisions](https://github.com/tylergannon/agent-harness/blob/779a1780be30cef753a9c29fca804c24ce4aba18/zig/docs/typed-json.md), [lifetime examples](https://github.com/tylergannon/agent-harness/blob/779a1780be30cef753a9c29fca804c24ce4aba18/zig/docs/ownership.md) and [importing test](https://github.com/tylergannon/agent-harness/blob/779a1780be30cef753a9c29fca804c24ce4aba18/zig/tests/public.zig). No provider implementation or release is included.

Both independent reviews through `agent` favored the compile-time namespace, caller-owned allocators, plain results and a JSON stream for composition. Claude Fable 5.2 and Gemini 4 Neon reproduced the same two issues in the initial implementation. Partial escape fragments exhausted the scanner token budget, and a bare error could not identify a failing list element. The final tests cover a single string with 66,000 escapes and a caller-owned path identifying `findings[1].line` after scratch teardown. The three-argument decode stays intact.

Fable also found extra digits from widening f32 on output and competing descriptions for nullable objects. The writer formats at the declared width and applies one description. Neon suggested flattening nullable union branches. Config now uses one anyOf including null. Both reviews prompted explicit tests for numeric spelling, malformed metadata and writer configuration. An unsigned field accepts -0 as zero. Integer fields still require integer tokens, and floating-point values round at the declared precision. A union tag shares its payload object and adds no container depth.

Keep `strict_shape` a structural check. Provider quotas, strict dispatch policy and more detailed repair guidance need adapter experience. The temporary tree makes late tags and cleanup simple, with potentially significant scratch use. See the measured example and hard-budget advice in the design notes.

Verified on Bob with Zig 0.17.1 at implementation commit `018de5247d8ddb1166c460721737047977a741f3` (Zig tree `e2a2af97eda215db886cb3e898f82923bb511607`). With empty caches and an isolated environment, `zig build check` passed 21 tests in each of Debug and ReleaseSafe plus six expected compile failures. Formatting and original fixture bytes were checked separately.

## Implementation plan

### 1. Study provider payloads

Start with recorded requests and responses or sanitized excerpts of real exchanges for **each** route. Follow each from the requested type or input schema through the outgoing request, incoming result envelope, extracted answer and validation outcome. Include the exact schema representation at the point it crosses the adapter boundary. Compare success with a failure or intermediate state where available.

Record the following in `zig/docs/provider-payloads.md` before choosing how to parse answers and compose schemas.

- For each route, link the source revision, adapter lines, example origin and sanitized fixture. Mark actual captures, adapter-generated output, test doubles and constructed edge cases separately. Redact secrets, identifying content and unrelated conversation data while preserving nesting, escaping, numeric spellings and duplicate keys relevant to the test.
- Annotate the bytes or JSON value at each step. Identify transformations, information loss, observed requirements, assumptions and missing evidence. A fake CLI or an adapter test establishes local behavior only. If a native sample is missing, record what is missing and how to verify it. Leave any dependent design claim open. Do not silently substitute a manufactured payload.
- Compare each route with the OpenAI baseline. For a proposed exception, cite the payload, describe the incompatibility and say whether the adapter can resolve it while preserving the requested answer. Keep unverified differences open.
- Map each demonstrated requirement to a codec operation or an adapter responsibility and an offline check. Choose the smallest representative excerpts for `zig/testdata/providers/`. Keep raw recordings out of the repository.

#### Starting points at `36b7081`

Paths in the middle column are relative to `crates/agent-harness/src/`. These are leads from the Rust implementation. Verify them against the payloads.

| Route | Adapter path and behavior to trace | Question for the study and offline case |
| --- | --- | --- |
| Codex CLI | `codex_exec.rs:199–202,299–305,597–606` passes a schema file and reads `agent_message.text` from JSONL. | Can the schema go directly to a caller’s writer, including a file? Trace an escaped answer string through one layer of unescaping. Test valid and schema-invalid content. |
| Codex app-server | `app_server/turn.rs:664–679` sets `outputSchema` on `turn/start`. Follow `app_server/thread.rs:516` and the answer path. | Embed a schema as a JSON value in a larger object. Check that it does not become a quoted JSON string. Trace a valid answer and one with the wrong field type. |
| Claude Code | `claude/completion.rs:6–93,95–145` wraps the caller schema using `state`, `message`, `value`, `$defs` and references. | Study composition, reference collisions and nesting. Compare waiting, completed, missing value and explicit null. Preserve raw nested answer bytes until validation so duplicate keys and exact numbers remain observable. Determine what the adapter can do around an ordinary schema writer. |
| Antigravity | `agy/mod.rs:197` passes schema text. `agy/run.rs:283–307` checks status and reads `structured_output`. | Trace the nested value and what parsing and re-encoding change. Test missing or null output, a valid nested answer and an extra envelope field. Keep status interpretation in the adapter. |
| Embedded Pi | `pi/mod.rs:75` and `pi/events.rs:206–230,244–275` put readable schema text in the prompt and extract JSON from final assistant text for local validation. | Inspect the actual prompt, model response and resulting answer. Check descriptions and escaping, how fences or surrounding prose are handled and which bytes enter strict decoding. |

Useful comparisons include `crates/agent-cli/tests/sessions.rs:326–369`, the scripts under `crates/agent-cli/tests/fixtures/{codex,claude,agy}`, `app_server/tests.rs:208–247`, `claude/completion.rs:185–220`, `claude/go_completion_schemas.jsonl` and `agy/project.rs:496`. The JSONL file contains Go adapter schema output. It does not establish what Claude accepts. Locate a Pi exchange independently and flag any missing native coverage for all five routes.

**Keep the layers distinct.** A provider may add an unrelated field to its envelope. An adapter can tolerate that field while still rejecting an ambiguous result. The requested answer remains subject to its declared shape. Test the same extra key outside and inside a closed answer. Avoid parsing a nested answer into a map that discards duplicate keys before validation. Keep prompt decoration, envelope extraction, waiting states and provider-specific schema rewriting outside the generic codec unless the study demonstrates a shared need.

### 2. Design the parser and writer

Once the evidence table is in place, use the [worked-example method](https://github.com/tylergannon/agent-harness/blob/36b70811d745b620a95e5e6a8a8fe2dba994c0bb/zig/README.md#before-each-feature) to check the pinned Zig sources and tests. Then record a short decision in `zig/docs/typed-json.md`. For each significant choice point to a payload or caller need, a worked example and a test. Where evidence is missing, keep the choice local and reversible.

**Public contract.** `pub fn Codec(comptime T: type) type` returns a namespace specialized for `T`. Its `writeSchema`, `encode` and `decode` functions share the same compile-time shape rules. Calls need no runtime codec instance. Decoding takes the result allocator first and the scratch allocator second, followed by the input. Success returns a plain `T`.

```zig
const ReviewCodec = Codec(Review);
const review: Review = try ReviewCodec.decode(result_allocator, scratch_allocator, input);
```

**Caller-controlled lifetimes.** Use `result_allocator` for all storage reachable from the returned value, including list elements and the bytes behind slices. Use `scratch_allocator` for temporary parsing work. The codec borrows both allocators for the call and never resets or destroys either one. The caller decides when to reuse, reset or tear down scratch and how much capacity to keep. Use separate backing storage when resetting scratch while results are live. Resetting an arena invalidates everything allocated in it, even if two allocator handles refer to it.

**Schema writer.** Use the route study to choose how a caller writes a standalone schema, nests it in an existing JSON document or renders readable prompt text. Check writer error propagation, escaping and composition. Do not commit to a formatting API, reference engine or extra intermediate tree without an example that needs it.

#### Presence and nullability

Resolve two independent questions at compile time. Does the key have to appear? Does its value admit JSON `null`? Use the same answers to generate the schema, validate input and decode it.

```zig
const Review = struct {
    summary: []const u8,
    recommendation: ?[]const u8,
    confidence: ?f32,

    pub const json_schema = .{
        .description = "A code review",
        .fields = .{
            .recommendation = .{ .description = "Suggested course of action" },
            .confidence = .{ .required = false },
        },
    };
};
```

| Field | In the schema’s `required` list | Missing key | Explicit `null` | Example value |
| --- | --- | --- | --- | --- |
| `summary` | Yes | Reject | Reject | `"Looks good"` |
| `recommendation` | Yes | Reject | Accept | `"Merge"` |
| `confidence` | No | Decode to Zig `null` | Accept | `0` stays zero |

- **Nullability comes from the type.** A `?T` field accepts JSON `null` in either presence mode. A non-nullable field requires a value of its declared type. A Zig initializer such as `= null` has no effect on schema generation or validation.
- **Presence comes from metadata.** Every field is required by default. On a struct, `json_schema.require_nullable_fields = false` makes its nullable fields omittable by default. For each nullable field, `.fields.<name>.required` takes precedence in either direction. The struct setting leaves non-nullable fields required. Use this specific setting instead of a blanket strictness switch.
- **Missing and null converge in memory.** For an omittable nullable field, both inputs yield Zig `null`. Preserve zero and other present values. No separate presence flag or exact reproduction of the original omission is needed. Encoding a required nullable field with a null value must include its key.
- **Descriptions.** Allow sparse field metadata. Choose a single description when both a field and a nested type have documentation. Catch misspelled field names. Resolve nested structs using their own metadata.

#### OpenAI strict compatibility

For [strict Structured Outputs](https://developers.openai.com/api/docs/guides/structured-outputs#supported-schemas), the root must be an object. Close every object with `additionalProperties: false` and list every property in that object’s `required` array. A required nullable value can use a supported union with null. Check nested objects and union branches against the supported subset too.

The example above permits missing `confidence`, so it cannot be advertised as strict-compatible. A caller who wants strict output can remove that override and send `"confidence": null` when the value is unknown. Test both declarations. A nested omittable field also prevents strict compatibility. Never silently promote a key to required, discard nullability or weaken validation. Leave the exact way the API reports an incompatible strict target to the design step.

Use the payload study to check lists, closed objects, enums and nested tagged unions against these rules. Config and Batch use `!kind` in Polytype. Keep example-specific names local. Document differences such as Polytype’s omittable non-null fields versus Zig nullable fields, which accept explicit null even when omission is allowed.

#### Numbers and parsing

**Numbers.** The struct designer chooses numeric types to fit the payload. Use the declared Zig type for signedness, width, range and floating-point precision. Parse from the original token into that type. Report overflow instead of clamping, silently widening or truncating. Reject non-finite JSON numbers and fractional values in integer fields. Test ordinary signed and unsigned widths and multiple float precisions. Document any wire spelling or schema restrictions separately from Zig range checks. A sample may use `f32` USD and `u32` counts. Those are illustrative choices, with no global precision, billing or token-count policy.

**Parsing and bounds.** Compare the probe’s temporary tree and typed walk with token-based extraction where exact nested bytes matter. Consider late discriminators, repeated keys, memory amplification and useful diagnostics. Choose and justify input and depth limits from the examples. The earlier 1 MiB and 64-level figures are starting points. A byte cap alone does not bound temporary memory to the same size. Keep error reporting useful after scratch reset and on allocation failure.

### 3. Build and test the typed core

1. **Set up Zig on Bob.** Check `zig/.zigversion` against the active 0.17.1 compiler. Follow the [Zig development notes](https://github.com/tylergannon/agent-harness/blob/36b70811d745b620a95e5e6a8a8fe2dba994c0bb/zig/README.md). Add a dependency-free `agent_harness` module, a `zig build check` step covering Debug and ReleaseSafe, and ignores for local Zig output. Use the documented incremental build while editing.
2. **Prepare fixtures.** Keep the provider cases from task 1 and add unmodified Polytype Person, Team, Config and Batch at the revision below. Record source paths, revision and license. Create separate expected schemas for the selected OpenAI constructs and metadata examples. Compare structurally, ignoring whitespace and object key order while preserving array order and descriptions. For each Polytype example identify matching portions and explain divergent expectations. Self-test the comparer on reordered keys, reordered arrays, changed descriptions and duplicate keys. Use local fixtures for unproven shapes. `SimpleStruct.json` has a numeric score and no boolean. Use a local boolean and check `Paint.json` and `NumericConfig.json` before claiming more matches.
3. **Implement `Codec(T)`.** Derive schema, encoding and decoding from the same declaration and compile-time rules. Use `std.json` for suitable parsing and writing operations. Reject unsupported or ambiguous shapes at compile time with a type and field where relevant. Avoid assumptions tied to one provider. Keep examples such as Review, a usage sample and a tagged event in tests.
4. **Separate lifetimes.** Route temporary allocations through scratch and retained allocations through result storage. Release the call’s temporary allocations on every exit using normal allocator operations. Leave arena reclamation to the caller. No returned field may borrow input or scratch.
5. **Handle errors.** Unwind only the failed call’s result allocations, including partially initialized fields and list elements. Free initialized children before containers. Never destroy or reset caller storage or invalidate an earlier result. An arena can retain capacity until its caller resets it. Preserve invalid input as raw bytes in memory when needed, including malformed or non-UTF-8 input. Leave serialization to a future persistence consumer.
6. **Exercise the public API.** Use an ordinary Zig test module importing `agent_harness` by name from the same build. It extends the strict-compatible `Review` example with a verdict, approval flag and findings list. Keep the omittable variant as a separate validation case. Derive its schema and exercise the following sequence.
   - Supply independent result and scratch arenas. Decode a nonempty review, overwrite the input, reset scratch as the caller and verify every field.
   - Reuse scratch for a second success. Reset it again and decode an invalid later finding that fails after earlier fields have allocated storage. Use the same result arena throughout. Verify the earlier reviews after each call and after caller teardown of scratch.
   - Re-encode the first review and compare it structurally with the expected JSON. Copy a finding’s message to longer-lived storage before releasing the result arena. Verify only the copy afterward.
7. **Document the boundary.** The caller disposes of a successful result and deep-copies data needed beyond its storage lifetime, including bytes behind slices. Show both arena teardown and individual frees. A generated `typed.free` remains a possible future convenience. Keep wrappers, per-result arenas and generated disposal functions out of this sprint. State the cancellation convention only. Request stop, join local work before releasing its state and report uncertain completion honestly.

## Files summary

| Path | Purpose |
| --- | --- |
| `zig/docs/provider-payloads.md`, `zig/testdata/providers/` | First deliverable. Five route traces, evidence gaps, sanitized examples and offline expectations. |
| `zig/docs/typed-json.md`, `zig/docs/ownership.md`, `zig/docs/dependencies.md` | Design decisions, compatibility, lifetimes and guidelines for dependencies and security. |
| `zig/build.zig`, `zig/build.zig.zon`, `zig/src/` | One public module with private codec implementation. Choose internal layout after the study. |
| `zig/testdata/polytype/`, `zig/testdata/local/`, `zig/tests/` | Reference fixtures, local examples, public import test, negative cases and allocation tests. |
| `zig/README.md`, root `README.md`, `.gitignore` | Build instructions, accurate feature grid and local build exclusions. No claim that Zig runs providers. |

## Definition of done

- [x] The five-route study precedes the remaining parser and writer decisions. Every route-specific exception cites evidence and a test. Every route has a trace, evidence status and offline case. Every unverified claim is labeled. No synthetic fixture is presented as native evidence.
- [x] Offline tests cover standalone, nested and prompt schema output as justified by the study, nested answer extraction without silent loss, strict answer validation and harmless envelope additions. Provider behavior stays in fixture setup or adapter notes.
- [x] One importing test calls `Codec(Review)`’s `writeSchema`, `encode` and `decode` with shared shape rules. `decode(result_allocator, scratch_allocator, input)` returns a plain `Review`. Neither allocator is reset or destroyed by the codec.
- [x] The first review survives input overwrite, caller scratch reset, scratch reuse for a successful decode and a later failed decode, and scratch teardown. Re-encoding still matches. Only the separately copied message is read after result teardown.
- [x] Schema generation, validation and decoding agree on required non-nullable, required nullable and omittable nullable fields. Test missing, explicit null, zero and nonzero values on numeric examples. Compare `?T` with `?T = null`, exercise the struct default and both per-field overrides, and check that required null keys survive encoding.
- [x] Strict-target tests include a valid closed object with required nullable fields and incompatible cases for a non-object root, root `anyOf`, an open nested object and omittable keys at the root and deeper inside. The caller can detect incompatibility without a silent change to the schema or validation.
- [x] Document matches and deliberate differences for Person, Team, Config and Batch. Revisit the seven round trips and eleven historical rejections against the new rules. Replace obsolete expectations with explicit tests, including acceptance of null for an omittable nullable field. Check missing, null and empty lists, late or duplicate tags, escaped-equivalent duplicate keys, extra keys, invalid UTF-8, trailing input, partial and overlapping descriptions and limits at and beyond the boundary.
- [x] Numeric tests include `u32`, `i16`, `u64`, `f32` and `f64`. Test extrema, negative-to-unsigned, one-past-range, fractional integers, float overflow and non-finite output. Assert representable values at the declared precision. No intermediate conversion through a narrower or lossy type.
- [x] Inject failures independently into scratch and result allocations for Config, Batch and Review with `std.testing.checkAllAllocationFailures`. Verify cleanup on late invalid fields as well as out-of-memory failures. Exercise an individually freeing allocator and a caller arena containing an earlier live result. No leaks after application cleanup.
- [x] A negative compile test names an unsupported field. The docs state what the codec supports, which fixtures prove it, who owns memory, and how to vet dependencies for need, pinning, integrity, license, build scripts, transitive risk, advisory ownership and safe diagnostics.
- [x] From `zig/` on Bob, the documented offline `zig build check` passes both modes from a clean cache without a provider login, network, external cache checkout or Rust or Go build. Record compiler and revision. Follow `AGENTS.md` for delivery through `dev`.

## References

- [Chapter 0002](https://github.com/tylergannon/agent-harness/blob/36b70811d745b620a95e5e6a8a8fe2dba994c0bb/docs/chapters/CHAPTER-0002-headless-zig-harness.md) and [Rust behavior index](https://github.com/tylergannon/agent-harness/blob/36b70811d745b620a95e5e6a8a8fe2dba994c0bb/docs/rust-index/topics.md). Use the Rust paths above at `36b7081` to find behavior and edge cases.
- Use the main checkout’s `.agents/token-cache.local.json` when a worktree lacks the pointer. Follow the index from the task route to the source. Cite examples by revision, file and lines. Note version differences or missing coverage.
- On Bob, `/home/tyler/.codex/visualizations/2026/12/13/01a26ce4-873d-7920-aee5-06b4808d73b8/shapes.zig`, lines 63–117 and 149–260, shows reflection, a separate scratch allocator and plain results. The example omits partial-result cleanup. The follow-up tests in `/home/tyler/.codex/visualizations/2026/12/13/01a26d5d-de49-7c33-b507-1f59186cc4e2/zig-review/` (`checks.zig` and `partial.zig`) confirmed several integer widths and exposed duplicate descriptions and retained scratch capacity.
- Zig `be248cc1fdc3cc654f9ec8ba68514bcb93b204fe` at `lib/std/json/static.zig:39–79,103–124,796–812`, `lib/std/heap/ArenaAllocator.zig:608–635`, `lib/std/mem/Allocator.zig:465–484`, `lib/std/testing.zig:1145–1211` and `lib/std/Build/Step/Compile.zig:214–218`. The arena can reclaim only its latest individual allocation. Calling free on shared scratch does not guarantee the space becomes available.
- Groove Basin `19d13459f952db357dc0b6ed8063eb841656f9e3`, `player/musicbrainz.zig:5–57`, returns a plain response with arena-backed data and tolerates external fields. Its development compiler and input lifetime differ from this sprint’s requirements.
- Polytype `fd1f0eff0bdb6d7c886a51e60e2b8c207f5440e2` at `optionality.go:15–92` and `examples/{test_options,optionality,sealed_interface_slices}/jsonschema/`. These are examples for comparison. The OpenAI subset and the presence rules above govern the model-answer schema.
