# Finish an inline record while capturing its siblings

Run the [tests](tests.zig) from `zig/` on Bob with Zig 0.17.1.
They use the shared [fixtures](../fixtures/README.md) and the actual
[two-list reader](../deferred-union/reader.zig) as local Zig modules.

```sh
zig test -O Debug --dep fixtures --dep reader -Mroot=experiments/mixed-strategies/tests.zig -Mfixtures=experiments/fixtures/root.zig -Mreader=experiments/deferred-union/reader.zig
zig test -O ReleaseSafe --dep fixtures --dep reader -Mroot=experiments/mixed-strategies/tests.zig -Mfixtures=experiments/fixtures/root.zig -Mreader=experiments/deferred-union/reader.zig
```

## One unpublished report

The test wraps a three-field report and a following string in a JSON
array. Each child consumes one value and leaves the separator to the parent.
One root owns the result tail and commits it after both visits finish.

| Child | First visit | Construction |
|---|---|---|
| Numeric header | Convert into the root and save the checked source extent | Jump that extent and preserve the header |
| Findings | Count rows and write each message to its final address | Reserve adjacent rows, bind slices and convert line numbers |
| Evidence | Read a first tag directly or look up a late tag within this object. Keep label bytes and skip code spellings | Check the saved choice against the tag, bind labels or match enum names |
| Following string | Write its bytes and both lengths | Bind the next slice and verify the final cursors |

In the literal example the header `{"revision":12}` costs one extra
cell and saves a 15-byte visit. The control defers that record. Both
convert the revision once, use the same result space and return the same
value. The root has to remain live until publication. These are operation
counts only.

## What changes the work

The field loop uses each child's compile-time properties and the
availability of an inline destination. The reader emits direct code for
fields with a destination and no variable lists or tagged unions.
Other fields use capture and construction. The loop doesn't special-case
the names or identities of the three fields.

- Moving the same header inside a variable list postpones its conversion
  until the row exists.
- Replacing the findings slice with `[2]Finding` allows both records to
  finish immediately. Their descriptors live inline. Two saved extents
  let replay advance over the source and the already bound text. Only
  the labels need a native array claim in this example.
- Replacing evidence with an ordinary record eliminates its tag search.
- Putting late evidence in a finding confines the search to that child.
  The message following it, the line number and the outer evidence advance
  their own cursors. The permanent prefix is `M34Z`.

## Checks

192 independently generated and shuffled documents cover all six field
orders, both meanings and both positions of the evidence tag. Each runs
with fixed cells and a growing ArrayList. The tests check actual source
ranges, conversions, probes, text addresses, aligned runs, fact consumption
and the committed byte count. They overwrite input and scratch before
comparing the surviving values.

An out-of-range `4294967296` at `findings[2].line` fails during
construction at the original byte offset after the header has been
skipped. Both policies leave the previous answer intact and reuse the
uncommitted tail. Short metadata stops before text delivery. Invalid
enum escaping fails during construction.

The [Zig field loop at static.zig lines 335–372](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/static.zig#L335-L372)
supplies the name/type iteration and presence checks. This example adds
the per-child choice and the replay handoff. The trace is sized for these
three-field reports and their deferred numeric error.
