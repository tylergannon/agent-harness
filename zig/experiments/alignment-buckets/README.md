# One allocation for a two-pass JSON reader

Can unrelated arrays share storage by alignment while returning ordinary Zig
values? On Bob with Zig 0.17.1 the worked report uses one exact allocation
for its backing data. The compiler still determines every native layout.

Run from `zig/` on Bob.

```sh
zig test experiments/alignment-buckets/tests.zig
zig build experiments --summary all
```

The second command runs Debug and ReleaseSafe. The experiment is also in
`just zig-check`. It imports only the standard library and local test files.

## How the addresses work

1. Discover the natural alignments of reachable variable array elements at
   compile time. A slice of bytes represents text. Fixed arrays and record
   fields are inline, so visit their children without charging their own stride.
2. Walk the input. Keep one count per variable array and one ordinal per
   tagged union in encounter order. Add each array's byte size to its
   alignment bucket and count retained UTF-8 bytes separately.
3. Request the sum from a caller-supplied `std.mem.Allocator`, aligned to
   the largest reachable alignment. Lay out buckets in descending alignment
   order, followed by text. A native stride is a multiple of its alignment.
   Every earlier bucket therefore ends at an address suitable for the next.
4. Walk the input again. At each array opening, take the entire run from
   the corresponding byte cursor before visiting children. Each string
   binds the interval just written. Check all ends before returning the root.

The byte count includes each element's internal padding. It excludes the
root returned by value, scratch, allocator bookkeeping and any padding the
allocator needs before the block. The tests exercise all eight starting
residues for the report. Empty runs and zero-sized elements take no bytes.

## What the tests establish

| Evidence | Observation on x86_64 Linux |
| --- | --- |
| [Typed layout](layout.zig) | Three different element types share the eight-byte cursor in a 209-byte block. The department fixture occupies 213 bytes. A recursive Node reserves A and B before C. |
| [Independent model](model.zig) | For 4,096 seeded reservation trees, each address agrees with a sum over stricter alignments and earlier peers. Swapping two live buckets fools the end checks and fails the address check. |
| [Strings](strings.zig) | 10,000 strings use one ordered count, one native byte total and one text total. The observer checks consecutive stores for 276,000 UTF-8 bytes. The test poisons the source and checks every slice. |
| [Report and ownership](report.zig) | 720 root orders × two positions for each of two tags × two meanings give 5,760 cases. Tests also cover unequal runs, empty results, exact fits, one byte short, allocation failure, late rejection and reuse. |

For the [original field order](../../docs/SPRINT-0017-proposed-architecture.md#13-worked-report)
the five facts are the recommendation count, note ordinal, evidence ordinal,
payload count and finding count.

| Meaning | Facts | Eight-byte bucket | One-byte bucket | Text | Requested |
| --- | --- | ---: | ---: | ---: | ---: |
| Labels | `1 1 0 2 1` | 80 | 0 | 12 | 92 |
| Codes | `1 1 1 2 1` | 48 | 2 | 8 | 58 |

A late evidence tag needs no lookahead here. Both payloads are arrays of
strings. At most one candidate byte subtotal is live until the tag decides
whether to retain those bytes. This shortcut depends on the two alternatives
sharing that structure.

## Scope and lifetime

This tests a different schedule from the proposal's first-pass text delivery.
The report reader is hand-written for one declaration. It uses a separate
1 KiB fixed buffer for scanner nesting and a 32-byte buffer for matching
names. The scanner processes escapes during both visits. Only construction
writes retained text. The recursive example tests placement of a finite tree.
These tests make no claim about throughput or a general recursive parser.

Keep the input immutable until return. Reclaim result allocations together
after their last use. A failed decode can leave an allocation outstanding.
The arena test deliberately fails after all rows and text have been written,
then checks previously returned values after input and scratch reuse.
Never free an interior slice. All calls in the experiment are synchronous.

## Zig precedents

At Zig revision `be248cc1fdc3cc654f9ec8ba68514bcb93b204fe`,
[MultiArrayList](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/multi_array_list.zig#L181)
orders fields by alignment (lines 181–218), computes byte addresses (237–248)
and forms typed slices (90–100). Here each cursor serves unrelated runs of
different lengths. The optimized LLVM probe of `claim(f64, n)` on Bob used
fixed offsets for the cursor with bounds, alignment and overflow checks.
[Scanner](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/Scanner.zig#L193)
shows how to consume partial strings and decoded escape fragments (193–205).
The experiment counts or delivers those fragments directly.
