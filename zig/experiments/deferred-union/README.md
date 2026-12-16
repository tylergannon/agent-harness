# Waiting for a union tag

Run from `zig/` on Bob with Zig 0.17.1. The [demo](demo.zig) prints
the real workspace after each reservation, delivery and patch.

```sh
zig run experiments/deferred-union/demo.zig
zig test -O Debug --dep fixtures -Mroot=experiments/deferred-union/tests.zig -Mfixtures=experiments/fixtures/root.zig
zig test -O ReleaseSafe --dep fixtures -Mroot=experiments/deferred-union/tests.zig -Mfixtures=experiments/fixtures/root.zig
```

## What the reader can do before the discriminator

Only the decoded `type` at the current object's depth selects the arm.
[Each child codec](reader.zig) reports the kinds of data it contains.
A parent combines those flags at compile time. The four loops below use
the same [two ends of one usize array](work.zig).

| Declaration | Capture while waiting | Example |
|---|---|---|
| Same declared payload type | Call its typed reader, including any nested unions | A report with notes |
| Every quoted payload value is text, no child tags | Copy string values, skip keys below the union, count arrays | Shared [Result](../fixtures/types.zig) including Department and Publication |
| No retained text or child tags | Skip quoted enum names and scalars, count arrays | Numeric lists or enum lists |
| Other payloads | Use a first tag directly. Otherwise search only this object and resume at its opening | Labels versus codes, or an unshared nested union |

The generic loop counts *every* array. A fixed array costs one extra
count in that loop and replay checks its arity. The typed loop already
knows which arrays have fixed length. Replay uses the same convention as
capture. Every first tag takes one ordinal cell without a pending index.

## Watch a late tag

For `{"children":[{"message":"hello","type":"warning"}],"type":"report"}`,
the [tests](tests.zig) check each actual prefix and stack against these
handwritten expectations. Question marks identify unresolved cells.
Zero is an ordinary ordinal.

| Operation | Ordered facts | Pending, top first | Final text so far |
|---|---|---|---|
| Open report | ? | 0 | |
| Open list | ? ? | 1 0 | |
| Open note | ? ? ? | 2 1 0 | |
| Deliver message | ? ? ? 7 5 | 2 1 0 | hello |
| Read warning | ? ? 1 7 5 | 1 0 | hello |
| Close list | ? 1 1 7 5 | 0 | hello |
| Read report | 2 1 1 7 5 | | hello |

Eight cells suffice. Seven fixed cells fail before delivery. A list
starting at seven grows with three indices live. Construction takes the
ordinal at each opening, checks the actual tag in place and binds the
message at its original destination. A middle tag releases its index
before the next list opens. A following text sibling consumes its own pair.

## Change one leaf

In `Result → Department → Employee`, changing `extra` from text to an
enum preserves the input spelling `"open"`. With text, capture delivers
`Xopen` without looking ahead. With the enum, a late department tag
causes one local search, capture delivers `X` and construction matches
the enum. The adjacent Publication retains its simple traversal.
A shared outer payload can delegate to a child with a local search even
while the outer ordinal is pending.

The shared fixture generator supplies 160 shuffled Result documents.
Every one decodes without a search. Tests poison input and scratch before
comparing the returned values with the independently generated originals.

## Where the tag matters

- For `9007199254740993`, `-0` and `1e0`, the reader can count before
  conversion. The trace has the complete count when the tag is patched.
  The integer path preserves the large integer exactly and rejects the
  exponent. The floating path rounds the integer and preserves signed zero.
- For `["12","34"]` the first string requires a decision about immediate
  delivery. Labels take four permanent bytes and two length pairs. Codes
  take neither. A first tag requires zero searches and a late tag requires
  one. Replay performs no search. Moving delivery to construction, as in
  [alignment buckets](../alignment-buckets/report.zig), changes this constraint.

## Inspect the generated code

```sh
zig build-obj -O ReleaseFast -fllvm -fstrip -fno-emit-bin -femit-llvm-ir=/tmp/result.ll --dep fixtures -Mroot=experiments/deferred-union/inspect.zig -Mfixtures=experiments/fixtures/root.zig
grep -E '^define .*(@.*captureResult|@reader\.)' /tmp/result.ll
```

For [Result capture alone](inspect.zig) on Bob, the optimized IR has
the entry and one recursive `Call.plain` body. Its arguments are the call,
cursor and depth. The choice to copy text is compiled in. The four tag
spellings remain in the object. There is no runtime capability lookup.

## Scope and precedents

These examples use acyclic fixtures, per-list placement, required fields,
96-byte name buffers and a depth limit of 32 for generic scans. The
observer copies small snapshots only when attached. The proof uses
the explicit pending suffix to make each lifetime observable.
[Workspace mechanics](../workspace-mechanics/README.md) compares keeping
an index in the active frame. Grouped placement and recursive coverage
are separate experiments.

- [Zig static.zig, lines 335–372](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/static.zig#L335-L372) pairs declared names and field types for typed replay.
- [simd-json stage2.rs, lines 509–542](https://github.com/simd-lite/simd-json/blob/00a71f6a931f7f365c23d7fc8d1f84ad693304d3/src/stage2.rs#L509-L542) reserves entries at container openings. Here the pending indices also cover late ordinals.
- [json.zig decode.zig, lines 1097–1117](https://github.com/lalinsky/json.zig/blob/443bd1c303d75700f769084d82de42628db3b7eb/src/decode.zig#L1097-L1117) dispatches on the first discriminator. This example also accepts middle and last tags.
