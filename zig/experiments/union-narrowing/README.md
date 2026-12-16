# Narrowing a flattened union

The [tests](tests.zig) passed in both modes. For three closed alternatives
with required scalar fields, compile-time reflection assigns one bit per
arm. Each incoming key intersects the candidate set with arms that accept
it. A separate mask identifies which arms retain text. The common action
can run before the selected arm is known.

- `name` leaves created and updated. Both retain it. A subsequent
  `revision` leaves only updated. Neither step searches ahead. An actual,
  unique agreeing tag is still mandatory.
- `owner` first leaves created and deleted. The same spelling `"open"`
  can be retained text or an enum. This reader probes the object once
  before deciding whether to write. A prior tag, name or revision removes
  that search. Deferring the action and revisiting the field is another
  possible schedule.

192 seeded documents cover all six orders for each arm, including escaped
names. Using the same seed for the choice and shuffle originally missed
the ambiguous prefix. The test separates the seeds and asserts the full
18-case coverage. Literal cases check missing, duplicate and contradictory
tags, escaped duplicates and a nested lookalike in the probe.

This tests capture decisions. Numeric range and enum membership remain
construction work. The trace buffers bound the examples. The probe owns
a separate scanner for this single root object.

[json.zig's flattened dispatch](https://github.com/lalinsky/json.zig/blob/443bd1c303d75700f769084d82de42628db3b7eb/src/decode.zig#L1097-L1140)
requires the tag first. Here the reader can keep several alternatives live,
using [Zig's structural skip](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/Scanner.zig#L252-L289)
inside the local probe.

## Reproduce on Bob

From `zig/` with Zig 0.17.1 and the [shared fixtures](../fixtures/README.md), run both modes.

```sh
zig test --dep fixtures -Mroot=experiments/union-narrowing/tests.zig -Mfixtures=experiments/fixtures/root.zig
zig test --dep fixtures -Mroot=experiments/union-narrowing/tests.zig -Mfixtures=experiments/fixtures/root.zig -O ReleaseSafe
```
