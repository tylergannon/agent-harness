# Reserve arrays from local lengths

**Give each array its own count. Reserve all its rows together before
descending into the first row.** A single cursor suffices for the tested
nested lists. No alignment buckets or per-type pools are needed.

Whether the caller needs a size in advance is a separate question. We tested
both a stable result tail and an allocator that must see no request until the
whole document passes validation.

## Reproduce

From `zig/` on Bob with Zig 0.17.1, run the eight tests in each mode.

```sh
for mode in Debug ReleaseSafe; do
    zig test -O "$mode" --dep fixtures -Mroot=experiments/local-reservation/tests.zig \
        -Mfixtures=experiments/fixtures/root.zig || exit 1
done
```

The tests use the [shared Group and Report](../fixtures/types.zig) and the
[fixture generator](../fixtures/README.md). They passed in both modes on
x86-64 Linux. These are byte counts and correctness checks. We did not time
decoding or measure cache behavior.

## Already have a stable tail

[Team.begin](tests.zig) takes the hand-written counts 2 and 3. It writes
`AliceBob` directly into the tail and uses the resulting cursor as the text
length. The caller inspects both row addresses and Alice's scores **before
it supplies Bob's count** to `finish`. No total, later count or destination
table is available to `begin`. Both runs use the same backing array and
capacity is never used to infer a count.

| Aligned start, offsets in bytes | Bob has 2 scores | Bob has 200 scores |
| --- | ---: | ---: |
| Names | 0–8 | 0–8 |
| Alice's Group | 8–40 | 8–40 |
| Bob's Group | 40–72 | 40–72 |
| Alice's scores | 72–84 | 72–84 |
| Bob's scores | 84–92 | 84–884 |

Ends are exclusive. Each Group contains two 16-byte slices. The actual name
and score bytes live elsewhere in the same region. At starting residue r
modulo eight, add (8 − r) modulo eight bytes after the names. The tests
check all eight residues, exact fits, untouched padding and a guard byte.
A second answer starting at 92 needs 96 bytes. With 95 it fails on the last
claim, leaves the committed end at 92 and permits reuse of the same tail.
An error may leave dirty bytes beyond that end.

[Runs.claim](runs.zig) aligns the actual next address and checks multiplication
and remaining capacity before advancing. Empty and zero-sized runs consume
no padding. An independent example shows why simply summing native sizes
can be wrong. From an eight-byte boundary, one u16 followed by one u64
needs 16 bytes. Reversing the runs takes 10. For arbitrary mixed layouts,
exact sizing must account for padding in reservation order.

## Want an exact allocation after validation

[The two-pass reader](exact.zig) accepts one declaration, Report with at most
32 groups. Its first pass checks the entire JSON document, including required
and duplicate keys, escapes and unsigned 32-bit scores. The scanner checks
number grammar. A digit and lexicographic range check accepts minus zero
and rejects fractions, exponents and out-of-range values. Only the second
pass converts scores. No temporary payload is stored.

Keep the local counts for construction plus **two byte totals**, decoded
names and native data. One aligned request suffices for a nonempty report.
Here all Group rows precede all score runs. Each 32-byte row preserves
four-byte alignment and every score run does too. With an eight-byte-aligned
allocation, native rows first and text last therefore need exactly the sum
of the two totals. Text first needs up to seven extra bytes before the rows.
These totals alone would miss the mixed-alignment example above.

| Controlled input | Layout | Bytes |
| --- | --- | ---: |
| Alice and Bob, five scores | One text prefix, then rows and scores | 92 |
| Same | Rows, each name immediately before its scores | 96 |
| Seven decoded name bytes, two rows, two scores | Text first | 80 |
| Same | Text last | 79 |

Alice's five bytes and Bob's three bytes each force a gap before the next
u32 run when interleaved. A contiguous text block avoids both gaps here.
A slice can point backward or forward. Only the address where the rows
start needs row alignment. Text can start at any byte.

We checked both contiguous placements against 256 seeded reports with
shuffled fields, raw UTF-8 and escapes. Tests check every row and nonempty
score address, name intervals, values, requested bytes and allocation count.
A failing target allocator distinguishes late wire errors and scratch
exhaustion from a valid document that actually reaches allocation. Empty
results need no request. The scanner uses a private one-byte nesting buffer
for the four valid open containers. The fixed counts and scanner are scratch,
separate from the result byte figures.

This trades first-pass delivery for validation and measurement. Escaped
strings are interpreted twice and written once. The immutable input must
last until the second visit completes. The returned block belongs to the
caller, who frees it once after all slices expire. Both examples are synchronous.
The exact size excludes the root returned by value and allocator overhead.
Allocation can still fail. This experiment establishes prevalidation for the
tested integer report only. A reader that defers enum or numeric checks until
construction cannot promise the same behavior merely by measuring bytes.

## Worked Zig precedents

The Mission Control token cache contains Zig revision
`be248cc1fdc3cc654f9ec8ba68514bcb93b204fe`.

- [lib/std/heap/FixedBufferAllocator.zig, lines 62–72](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/heap/FixedBufferAllocator.zig#L62-L72)
  aligns the current pointer. Here the cursor stays private until success.
- [lib/std/process/Args.zig, lines 479–506](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/process/Args.zig#L479-L506)
  binds slices into one text block. We use the final block directly.
- [lib/std/json/Scanner.zig, lines 192–209](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/Scanner.zig#L192-L209)
  handles decoded fragments. Our first pass adds their lengths and the second
  places each fragment at its final address.
