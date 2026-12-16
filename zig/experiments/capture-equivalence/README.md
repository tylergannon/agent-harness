# Which keys must capture recognize?

Run [the standalone tests](tests.zig) from this directory on Bob with Zig 0.17.1.

```sh
zig test tests.zig
zig test tests.zig -O ReleaseSafe
```

The question is about [first-pass capture](../../docs/SPRINT-0017-proposed-architecture.md#which-keys-must-capture-recognize)
with per-list counts. Given valid input, can a reader produce the same retained
bytes and ordered facts as full field lookup while ignoring some key identities?

## What the tests show

| Fixture | Key comparisons in reduced capture |
| --- | --- |
| Nested catalog with nine keys, empty lists, null and escaped text | Zero. All string values are retained. |
| Two strings with the same values in the same order, keys swapped | Distinguishing `status` changes the retained text from `done` to `open`. Forcing the reader to ignore both keys yields `opendone` for both inputs. |
| Two text fields, nullable enum and revision | Only compare against `status`, once per quoted value. All 24 field orders × two key spellings × two enum states agree with full lookup. |
| Three lists, one containing enum names | Compare each list key against `states`. No key comparisons inside any list. |
| Enum and list of labels | Zero. A quote identifies the enum and a bracket identifies the list. |
| Two objects with identical payloads but opposite field meanings | Distinguish `right` at the parent, then `a` or `b` inside the selected child. |

One candidate name can still require several comparisons. For example, three
quoted values each require testing whether the key is `status`. The tests count
key decodes separately and record the actual candidate of every comparison.

## Why this works

In a plain subtree, numbers, booleans and null contribute nothing. Each string
value contributes its quoted byte extent, decoded length and decoded bytes.
A list prefixes its children's facts with its count. An object concatenates
its children's effects in source order. By induction, if all children follow
these rules, the parent can compute every effect without knowing a field name.
It still distinguishes keys from values and consumes the key events.

The compiler maps every such subtree to one `Plain` traversal. Elsewhere it
groups possible fields by opening token. For each group it picks a default
action and emits comparisons only for fields with a different action. On valid
input a miss must belong to the default group. Complex children conservatively
keep their Zig type identity, so this rule may emit more comparisons than
strictly necessary.

## Scope

The two readers share list bookkeeping and text delivery. Full lookup uses
the declared field types directly. Reduced lookup derives its actions at
compile time. Tests compare the fact sequence, retained text and the source
event index of each retained string, so switching two equal strings is visible.
Literal expectations check the shared machinery.

Fixtures supply bounded, valid structural events for acyclic declarations.
The standard scanner decodes individual quoted tokens, including
`"st\u0061tus"`, into fixed storage. The tests use no application code.
They leave document parsing, malformed input, field validation, construction,
fixed arrays, tagged unions, aggregate totals and timing outside the experiment.
A complete decoder still has to reject unknown, duplicate and missing fields.

## Worked examples

- [json.zig at 443bd1c, src/decode.zig lines 500–553](https://github.com/lalinsky/json.zig/blob/443bd1c303d75700f769084d82de42628db3b7eb/src/decode.zig#L500-L553)
  dispatches by type. Its [field matcher at lines 1164–1219](https://github.com/lalinsky/json.zig/blob/443bd1c303d75700f769084d82de42628db3b7eb/src/decode.zig#L1164-L1219)
  uses decoded names on the fallback path. This experiment makes no field order prediction.
- [Zig at be248cc, lib/std/json/static.zig lines 335–365](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/static.zig#L335-L365)
  pairs field names with field types in an inline loop. That is the full lookup
  reference here. The reduced reader uses the same reflection to decide which
  comparisons to generate.
