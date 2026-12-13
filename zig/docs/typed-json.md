# A codec for model answers

[The payload study](provider-payloads.md) points to three needs. Write one schema at the current position in a JSON document, validate one complete answer, and leave envelope extraction to the adapter. See [ownership](ownership.md) for the caller’s responsibilities.

## Decisions before implementation

* Use a namespace per type. A reusable decoder would still need an allocator policy, while the caller already has reusable scratch storage. No mutable instance or worker is necessary.
* Take a std.json.Stringify pointer. Its value grammar covers files, a nested outputSchema, and indented prompts. Reject options that change strings or numbers into other JSON types.
* Preflight with Scanner, then parse a temporary std.json.Value with duplicate rejection and parse_numbers disabled. Claude’s raw answer, the late Batch tag and full-width integers survive. A token-only implementation would need buffering or a second lookup for late tags and array lengths. The map costs more space but gives exact result lengths and straightforward cleanup. No shared reference graph.
* Bound decoding before building the tree. Allow 1 MiB (four Pi prompt budgets, ample headroom for reviews), 32 containers (examples need only a handful), and 65,536 complete scanner tokens (including keys and container delimiters, counting each escaped string once) to limit dense arrays. These local limits are independent of model quotas. Tree overhead can greatly exceed input bytes. In a review probe on Bob, a 32,000-key object of about 283 KB needed about 19 MB of scratch before unknown-field rejection. This example is not an upper bound. Use bounded allocators for hard memory budgets.
* Encode omittable nulls as absent. A field description wins over a type description. Keep a compile-time structural strictness flag for the generated subset. Open objects cannot be declared. Local validation remains stricter than schema numeric categories.

## Worked examples

Mission Control paths below are relative to the recorded Git repositories.

* Groove Basin `19d13459f952db357dc0b6ed8063eb841656f9e3`, `player/musicbrainz.zig:5–57`, returns a plain arena-backed response. It keeps the input alive and tolerates extra keys. Here the caller may overwrite input immediately and answers are closed.
* Zig `be248cc1fdc3cc654f9ec8ba68514bcb93b204fe`, `lib/std/json/static.zig:29–79,103–124,796–812`, explains scratch ownership and defaults. We need independent key presence. See `lib/std/json/dynamic.zig:76–184` for duplicate rejection and raw numbers, `lib/std/json/Scanner.zig:1–45,76–85` for token bounds, `lib/std/json/Stringify.zig:1–20,348–378` for composition, `lib/std/heap/ArenaAllocator.zig:608–635` for last-allocation reclamation and `lib/std/testing.zig:1145–1189` for failure injection.
* Polytype `fd1f0eff0bdb6d7c886a51e60e2b8c207f5440e2`, `optionality.go:15–92`, distinguishes omission from null. No indexed Zig example combined these schema and ownership requirements. The local shapes.zig probe (63–117,149–260) showed the reflection approach but lacked partial cleanup.

## Calling the module

```zig
const std = @import("std");
const Codec = @import("agent_harness").Codec;
const Answer = struct {
    summary: []const u8,
    confidence: ?f32 = null,
    pub const json_schema = .{
        .fields = .{ .confidence = .{ .description = "Confidence from 0 to 1" } },
    };
};
const C = Codec(Answer);

fn writeRequest(stream: *std.json.Stringify) !void {
    if (!C.strict_shape) return error.IncompatibleShape;
    try stream.beginObject();
    try stream.objectField("outputSchema");
    try C.writeSchema(stream);
    try stream.endObject();
}
```

For a standalone schema, initialize `var stream: std.json.Stringify = .{ .writer = writer };` and call `try C.writeSchema(&stream)`. For a prompt set `.options = .{ .whitespace = .indent_2 }`. The caller manages flushing. Decode with `const answer = try C.decode(result, scratch, input)`. Write the answer to a fresh stream with `try C.encode(&stream, answer)`. Each operation writes one value. Keep string-as-array and number-as-string options off. See [the route tests](../tests/providers.zig) for composition.

## Shapes

* A named-field struct becomes a closed object. All keys are required by default, including `confidence` above. Zig field initializers have no effect. A nullable field accepts explicit null. To allow omission, set `.fields = .{ .confidence = .{ .required = false } }` in `json_schema`. Use `.require_nullable_fields = false` to make nullable fields omittable within the current struct. Per-field settings win in either direction. Missing and explicit null then both decode to null and encode as omission. Required nulls are emitted.
* Use `[]const u8` for UTF-8 strings and `[]const T` for lists of other supported shapes. Enums use their names. A tagged union of structs emits an object with a required string discriminator named `type`. Set the union’s `pub const json_schema = .{ .discriminator = "!kind" };` to rename it. Each branch has its own closed schema under anyOf. Tag order is immaterial. Ambiguous nested optionals, conflicting discriminators, unknown metadata keys, tuples, recursive shapes and unsupported pointers fail compilation.
* Integers of 1 through 64 bits use decimal integer tokens only. Reject quotes, fractions, exponents and negative values on unsigned fields. Both signed and unsigned integers accept -0 as zero. Booleans require JSON booleans. f32 and f64 round at their declared precision, including underflow to zero. Formatting preserves the declared precision, so 0.1 in f32 prints as 0.1. Non-finite output and overflow to infinity fail. Integer and number schemas express categories. Local range and spelling checks can still reject a schema-valid number. A description is documentation and cannot enforce a constraint.
* `strict_shape` checks for an object root and required fields throughout the generated closed shapes. It is false for root lists, primitives, nullable roots, root anyOf and any omittable field. Check model limits such as depth, property and enum counts separately against the [Structured Outputs guide](https://developers.openai.com/api/docs/guides/structured-outputs#supported-schemas). This flag says nothing about arbitrary external schemas or native acceptance.

For a failing field path, pass a caller-owned `Diagnostic` to `C.decodeWithDiagnostic(result, scratch, input, &location)`. The returned error supplies the reason. `location.path()` yields declared field names and zero-based indices, for example `findings`, 1, `line`. The path borrows only the diagnostic itself and static field names. Scanner failures record a byte position in `location.byte_offset`. Failures before typed traversal such as duplicate keys can have an empty path. The next call with that diagnostic replaces its contents.

Errors distinguish syntax, bounds, duplicate, missing and unknown fields, wrong types, tags, overflow, writer failures and allocation failure. They survive scratch reset without retaining model content. [Validation tests](../tests/validation.zig) cover limits and metadata. [Negative compilation cases](../build.zig) check unsupported shapes and spelling.

## Reference comparisons

Unmodified files in [testdata/polytype](../testdata/polytype/) come from Polytype at the revision above, BSD Zero Clause. Paths are relative to its examples directory. The [tests](../tests/fixtures.zig) compare JSON structurally with ordered arrays, exact number tokens and duplicate rejection.

| Reference | Comparison |
| --- | --- |
| test_options/jsonschema/Person.json and Team.json | Same descriptions, names, order of required keys and list elements. In both places email may also be explicitly null. |
| optionality/jsonschema/Config.json | Same required name, nullable timeout and detail, nested fields, Cat and Dog tags. The six omittable properties also allow explicit null, including pet. |
| sealed_interface_slices/jsonschema/Batch.json | Full match including branch descriptions, !kind constants and event order. |
| enums_stringmode/jsonschema/Paint.json | Full match for the three string enum names. |

The [local expectations](../testdata/local/) isolate those nullability changes and add the Review and Variant shapes. NumericConfig.json informed the scalar categories only. Boolean coverage comes from local examples. All seven historical round trips are exercised. Nine rejections remain, and null email and pet are accepted.
