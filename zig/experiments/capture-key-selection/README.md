# Capture key selection on real JSON

[Tests](tests.zig) extend the [event experiment](../capture-equivalence/README.md).
Both modes passed. Across 64 seeds each for Person, Employee, Company and
Committee, capture can use one traversal that retains all string values and
counts all lists. It makes zero field identity comparisons. For 64 Ticket
documents it tests only `status`, three comparisons per document. The
number needs none. Full dispatch and reduced dispatch agree on each source
offset, quoted and decoded length, list count and retained byte. A literal
escaped-key case shows blind capture incorrectly keeps the enum name.

This is a claim about effects on valid fixtures with per-list counts.
The scanner still consumes key tokens and checks escapes. The counters
measure explicit name lookups, not lexical work. A declaration with enum
descendants conservatively distinguishes those children. Fixed arrays,
unions, grouped totals and final schema validation are outside this test.
The trace and text buffers bound these fixtures only.

The [Zig field loop](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/static.zig#L335-L372)
pairs each name with its type. Reduced dispatch uses that pairing at compile
time to remove comparisons whose children have the default effect.

## Reproduce on Bob

From `zig/` with Zig 0.17.1 and the [shared fixtures](../fixtures/README.md), run both modes.

```sh
zig test --dep fixtures -Mroot=experiments/capture-key-selection/tests.zig -Mfixtures=experiments/fixtures/root.zig
zig test --dep fixtures -Mroot=experiments/capture-key-selection/tests.zig -Mfixtures=experiments/fixtures/root.zig -O ReleaseSafe
```
