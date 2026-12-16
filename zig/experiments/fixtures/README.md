# Shared Zig fixtures

Use the [catalog](types.zig) or supply an ordinary Zig declaration. The
[generator](root.zig) specializes at compile time. A runtime seed drives
both value generation and a separate shuffle of fields, whitespace and
flattened union tags.

```zig
const std = @import("std");
const fixtures = @import("fixtures");

test "shared fixtures" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const example = try fixtures.emit(fixtures.types.Publication, arena.allocator(), .{
        .seed = 42,
        .escapes = true,
        .unicode_escapes = true,
    });
    try std.testing.expect(try std.json.validate(std.testing.allocator, example.json));
    // Compare the reader's result with example.value.
}
```

From `zig/`, supply the module to any sibling test root. Replace the
example path with your experiment's path.

```sh
zig test --dep fixtures -Mroot=experiments/example/tests.zig -Mfixtures=experiments/fixtures/root.zig
```

Run the fixture tests themselves on Bob with Zig 0.17.1.

```sh
zig test experiments/fixtures/tests.zig
zig test experiments/fixtures/tests.zig -O ReleaseSafe
```

## Controls

- `generate(T, arena, options)` returns just the value. Use a scratch arena
  for all generation calls. Reset it after the last use of the value and
  JSON, including after errors. Text can also point into static samples.
- `render(value, writer, options)` takes an existing value and uses only
  `seed` and `unicode_escapes`. Change the seed to vary wire order while
  keeping the same expected value. Rendering always escapes JSON specials.
- `escapes` adds a random newline, tab, quote or backslash to each generated
  text value with a nonzero byte budget. Toggling it preserves list lengths
  and union choices. `unicode_escapes` renders non-ASCII characters as
  `\uXXXX` or surrogate pairs and escapes initial ASCII letters and digits,
  including in keys. Both flags default to false. Raw UTF-8 is allowed.
- `max_string_length` caps decoded bytes on a UTF-8 boundary. Text comes
  from short samples, including names drawn once with Python Faker 40.69.0
  (seed 17, en_US, es_MX, fr_FR and ja_JP). Tests run offline.
- `max_array_length` caps each non-text slice. `max_depth` counts nested
  non-text slices. At zero, further slices are empty. `max_nodes` budgets
  one root plus all non-text slice elements. Fixed arrays retain their
  declared length. These limits let recursion through slices terminate.

The catalog uses ordinary structs, const slices, fixed arrays, optionals,
numbers, booleans and tagged unions with struct payloads and a reserved
`type` key. The generator also accepts enums. Each experiment owns its
expected metadata and storage calculations.

## Zig precedents

At Zig revision `be248cc1fdc3cc654f9ec8ba68514bcb93b204fe`,
[Random.zig lines 82–144](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/Random.zig#L82)
samples declared enum values and arbitrary integer widths.
[Stringify.zig lines 448–522](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/Stringify.zig#L448)
illustrates compile-time field dispatch. Here we shuffle the field indices
and include the discriminator. The [string writer at lines 677–716](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/Stringify.zig#L677)
handles escaping after the optional first-character escape.
