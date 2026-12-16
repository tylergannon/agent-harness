# Finish one field before its siblings

[Both modes passed](tests.zig). For this report the root owns a stable
inline header. Capture converts its revision once and saves the object's
byte extent. Replay jumps that distance and leaves the initialized header
alone. The u7 findings list contributes one count. Capture reads numeric
spellings without converting them. Replay reserves the run after the
text prefix and converts each element directly there.

Evidence can mean one retained label or one enum. Only payload-first
evidence probes the remaining part of that object. Replay takes the saved
choice and checks the real tag. The label needs a quoted extent. Its
decoded length equals the entire text prefix because there is just one
possible retained string. This gives three cells for codes and four for
labels, plus the unpublished root, text cursor and traversal state.

192 seeded documents, each with fixed scratch and a growing ArrayList,
cover all six orders for both arms, early and late tags, escaped keys,
a following sibling and input and scratch reuse. Tests compare the
header's actual source range with the jump, the probe interval and row
addresses. Three fixed cells fail on the label example without retry.

In the failing document `999` overflows u7 at `findings[2]`. The test
checks the original byte offset and index, two tentative rows and dirty
text. Only a fully checked root advances the committed end. Reusing
the same tail leaves the previous answer intact under both policies.

[Zig's field dispatch](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/static.zig#L335-L372)
supplies the name/type loop and seen checks. The separate capture and
replay actions here are specific to the three declared children. This
doesn't establish a general strategy selector, a destination for a
header inside an unmeasured list, or a speed advantage.

## Reproduce on Bob

From `zig/` with Zig 0.17.1 and the [shared fixtures](../fixtures/README.md), run both modes.

```sh
zig test --dep fixtures -Mroot=experiments/mixed-strategies/tests.zig -Mfixtures=experiments/fixtures/root.zig
zig test --dep fixtures -Mroot=experiments/mixed-strategies/tests.zig -Mfixtures=experiments/fixtures/root.zig -O ReleaseSafe
```
