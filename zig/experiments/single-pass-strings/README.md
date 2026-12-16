# One JSON traversal for small string lists

The [reader and tests](tests.zig) passed both modes. On Bob a four-entry
table uses 32 bytes for decoded lengths. It works for a fixed [4] array
and a slice with an enforced maximum of four. The scanner sends raw runs
and decoded escapes straight to the caller's stable bytes. At the close,
binding takes only those bytes and lengths. Fixed descriptors live inline,
while the slice uses aligned descriptors immediately after the text.
An empty list consumes no padding. No quoted extents or input offsets
are needed for binding.

64 seeds per declaration cover lengths zero through four, escaped text
and every starting alignment modulo eight. Long escaped fixtures exercise
the maximum count. Tests check increasing token positions, one visit per
string, exact addresses, exact fit, one byte short, source poisoning and
the first excess token. A prediction alone cannot justify this table.
Rejection can dirty the supplied suffix without returning a result.

[Zig's argument conversion](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/process/Args.zig#L479-L506)
binds by walking lengths. Stable storage avoids its staging copy.
[Scanner nesting state](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/Scanner.zig#L63-L86)
is separate. Default list growth exhausted a 128-byte fixed allocator in
the initial trial. Reserving exactly one byte for nesting works for this
flat shape and depends on the pinned scanner representation.

## Reproduce on Bob

From `zig/` with Zig 0.17.1 and the [shared fixtures](../fixtures/README.md), run both modes.

```sh
zig test --dep fixtures -Mroot=experiments/single-pass-strings/tests.zig -Mfixtures=experiments/fixtures/root.zig
zig test --dep fixtures -Mroot=experiments/single-pass-strings/tests.zig -Mfixtures=experiments/fixtures/root.zig -O ReleaseSafe
```

## Selecting the table

This example uses a 32-entry stack budget. Exact [4] and [32] arrays
take 32 and 256 bytes of length storage on Bob. An enforced maximum of
four takes 32 bytes. With just a prediction of four, or no bound at all,
the same loop appends lengths to a temporary ArrayList and accepts a fifth
item. Only the fallback uses the test allocator. In both cases binding
has access to the permanent text and decoded lengths alone. The budget
is illustrative. The experiment covers a standalone collection whose
descriptors can be placed at its close.
