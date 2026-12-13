# Sprint 0014 · Merge notes

The revised candidate incorporates the second independent reviews by Claude Fable and Gemini Neon and Tyler’s follow-up. It supersedes the initial interview choices where they conflict. The original intent, drafts and critiques remain as the history of the proposal.

## Changes after review

| Decision | Basis and consequence |
| --- | --- |
| Study actual payloads first | Tyler’s first priority. Inspect all five routes before settling parser and writer details. Use the study to trace delivery, composition, answer extraction and evidenced exceptions. Distinguish native examples, adapter output, test doubles and gaps. The listed Rust paths establish local behavior only. |
| Use OpenAI’s supported schema subset | Tyler selected [Structured Outputs](https://developers.openai.com/api/docs/guides/structured-outputs#supported-schemas) as the model-answer baseline. Use Polytype as example material. Record intentional differences instead of requiring four identical schemas. |
| Separate presence from nullability | Use `pub const json_schema` for descriptions and key presence. Begin with all keys required. On nullable fields, per-field `.required` overrides the struct’s `.require_nullable_fields` default. Zig optionals admit null independently of field defaults. Missing allowed keys and explicit null both decode to null. |
| Surface strict incompatibility | An omittable property makes the requested shape incompatible with OpenAI strict output. Preserve the semantics. The reporting mechanism remains open. |
| Use the declared numeric type | Tyler’s direction and Fable’s finding. The probe already round-trips `u32`, `i16` and `u64`. The old cost answer reflected Go and Rust precedent. Neither that choice nor the later `f32` cost and `u32` count suggestions set a codec-wide policy. |
| Keep the compile-time builder | Tyler chose `Codec(T)` with shared shape rules for `writeSchema`, `encode` and `decode`. No persistent parser state justified a runtime decoder object. This supersedes the earlier proposal to evaluate one. |
| Supply both allocators | `Codec(T).decode(result_allocator, scratch_allocator, input)` returns a plain `T`. The retained-capacity experiment demonstrated the benefit of separate lifetimes. The caller alone controls scratch reuse, capacity, reset and teardown. The codec never resets or destroys either allocator. No library retention policy or benchmark is required. |
| Test caller-controlled reuse | Overwrite input, reset scratch, reuse it through a success and a later failure, then destroy scratch. Earlier results must remain usable in independent result storage. Inject failures into each allocator separately. |
| Return plain values | Tyler’s ownership decision stands. The codec releases its temporary allocations and unwinds partial results on failure. The application disposes of successful results. Both reviewers proposed exposing `typed.free`. Keep the idea for a demonstrated need in a later sprint. |
| Keep invalid bytes in memory | Both reviews and Tyler’s follow-up defer any serialized form until persistence needs one. |
| Use representative types in tests | Fable questioned premature public contracts. Tyler wants evidence from providers to inform the codec. Study them now and defer detailed session, operational and provider contracts to Sprint 2. |
| Test the import directly | Adopt Fable’s ordinary importing module. A separate consumer project can wait for a real consumer. |

## Evidence retained

- Both reviewers favor shared compile-time shape rules, copied data independent of input and offline compatibility tests. Retain the four Polytype comparisons and the review lifetime demo.
- Both reviewers found that SimpleStruct lacks a boolean and SimpleFloat has a root description. Use fixture-specific evidence for additional shapes. Regression tests should also cover the sparse and duplicate descriptions exposed by the follow-up probe.
- Keep strict validation for declared closed answers. Let the payload study determine where a provider envelope tolerates extra fields and where nested bytes must remain raw.
- Cancellation stays a written lifetime rule. The prior selection fields and operational outcome types are deferred. Parser strategy, limits, writer composition and the API for reporting strict incompatibility remain open until the study.

The pre-revision candidate, independent reviews and reproduction tests remain on Bob under `/home/tyler/.codex/visualizations/2026/12/13/01a26d5d-de49-7c33-b507-1f59186cc4e2/zig-review/`. The reviews refer to the earlier snapshot with SHA-256 `505652d7388fe9840fad5fb519e6af0ae9fd3441cf2a6e4af785c1121fe7a544`.
