# How much metadata fits?

A decision with a boolean, a confidence score and an arbitrarily long explanation
uses **zero metadata bytes**. Wrap a text payload in a three-way tagged union
and two bytes suffice, including the pending index. Text and native rows have
their own result allocation.

Run on Bob with Zig 0.17.1 from this directory. The first command prints the
[shared catalog](../fixtures/types.zig) and a table of row capacities.

```sh
zig run --dep fixtures -Mroot=report.zig -Mfixtures=../fixtures/root.zig
zig test --dep fixtures -Mroot=tests.zig -Mfixtures=../fixtures/root.zig
zig test -O ReleaseSafe --dep fixtures -Mroot=tests.zig -Mfixtures=../fixtures/root.zig
```

## Choosing a workspace

1. Start with [Plan](sizing.zig) and no limits. Eight of the 19 fixture
   declarations have a finite peak from the type alone. Two use no cells.
   A list of numbers needs just a count and a pending index, even for a
   million items. Without a count limit the plan reserves room for a
   machine-sized count.
2. If the application already enforces a document size or a maximum number of
   items per list, supply that contract. Check the **actual byte length**
   before capture and the zero-based index before entering each non-text
   slice element. An over-limit value is outside this plan. A smaller plan
   based on the actual length can also be selected before capture.
3. If `Fixed` returns null, choose expandable storage with the proved cell
   width. Use predictions only for the initial reservation. The test with
   four predicted articles and 4,096 actual articles grows successfully.
   Growth cannot make a narrow cell hold a larger integer.

```zig
const P = sizing.Plan(fixtures.types.Report, .{ .input_bytes = 4096 }, .suffix);
try P.contract.checkInput(input.len);
const Buffer = P.Fixed(512).?; // [173]u11 on Bob, 346 bytes
// In each variable list, before visiting the next element
try P.contract.checkItem(index);
```

The caller chooses the fixed byte budget. Use `P.bounds.fits(u16, 512, .suffix)`
to check a particular cell type instead. All sizes use Zig's actual
`@sizeOf(Cell)`. The bit count describes range, not packed storage.

### Two failure modes for the same type

For the shared Report, a 4,092-byte document can fit 170 groups with empty
names and scores. Its 171 count slots and two open indices reach the full
173-cell bound. A much smaller document with **one group and 256 scores**
uses just four live cells but overflows a byte. A 4 KiB input limit therefore
justifies 346 bytes of two-ended metadata on Bob. The same limit lets Polygon
use only **two bytes** because even a minimal point takes 28 JSON bytes and
at most 140 fit. The [tests](tests.zig) parse both compact witnesses.

| Shape | No input limit | 4 KiB input limit |
| --- | ---: | ---: |
| Point or Person | 0 B | 0 B |
| Polygon | 16 B | 2 B |
| Tags | 16 B | 4 B |
| WeeklyDigest | 64 B | 16 B |
| Publication | unknown | 360 B |
| Department | unknown | 456 B |
| Report | unknown | 346 B |
| Recursive Node | unknown | 8,192 B |

These are sufficient upper bounds. Independent maxima for siblings can
spend the same input budget several times. For recursive edges the estimate
falls back to counting delimiter pairs. Prefer expandable storage when that
estimate is too costly. An item limit alone cannot bound a chain of Nodes.

### How many rows can I afford?

For a single outer list, `listCapacity` returns a guaranteed row count given
a byte budget, a cell type and a contract for lists inside each row. A null
answer means the requested guarantee is unavailable. For instance,

```zig
const rows = sizing.listCapacity(fixtures.types.Group,
    .{ .items_per_list = 255 }, u8, 128, .suffix); // 125
```

| Budget | Cell | Groups | Employees | Maximum items in each inner list |
| ---: | --- | ---: | ---: | ---: |
| 16 B | u8 | 13 | 4 | 255 |
| 128 B | u8 | 125 | 41 | 255 |
| 128 B | u16 | 61 | 20 | 65,535 |
| 512 B | u8 | 255 | 85 | 255 |
| 512 B | u16 | 253 | 84 | 65,535 |
| 1 KiB | u16 | 509 | 169 | 65,535 |

Each group contributes one list. Each employee contributes three. For
nonempty outer lists of these rows the peak is `3 + rows × lists_per_row`.
The three extra cells cover the outer count and two pending positions.
With u8, employee 86 would require a pending index above 255 even if all
inner lists were empty. Without enforced inner limits, treat this table
only as guidance for the **initial** reservation and choose width separately.

## Why the bounds hold

The [alignment-bucket schedule](../alignment-buckets/README.md) measures
text on pass one and delivers it on pass two. Only variable list counts and
dense union ordinals survive in order. Each reserves a slot before descent.
The analysis pessimistically keeps every slot pending through its children.

For sealed length F and peak H, holding a slot adds one to F and two to H.
Repeating a child n positive times costs nF sealed and (n−1)F + H peak.
Zero repetitions cost nothing. Unbounded repetition of a child with zero
facts still costs zero here. Independent fields add their sealed sizes and
either field may be last at peak. Union arms take separate maxima. Arithmetic
overflow loses the fixed guarantee. With frame-held indices the workspace
peak equals F and the active frames carry the indices instead.

A cell must represent the largest count, ordinal and, in suffix mode,
possible slot index F−1. For B input bytes, each recorded object or list
owns two distinct delimiters, so F ≤ floor(B/2). A nonempty list with
minimum element size m needs at least 1 + n(m+1) bytes. Even with m = 1,
**512 bytes allow u8 and 128 KiB allow u16** if the ordinals also fit.
The next byte allows one more numeric element. The analyzer tightens this
by subtracting enclosing syntax and minimum required siblings. Escaped
spellings and whitespace can only increase the wire size.

## Evidence and scope

The [observer](observer.zig) walks native values independently, writes
real slots and checks actual peaks. For 2,432 seeded fixtures it exercises
both policies in forward and reverse declaration order. The JSON supplies
the byte length. The observer does not replay the shuffled order. Literal
cases cover unequal union arms, sparse tags, exact fits, one short, empty
lists, 255/256 and 65,535/65,536 counts and indices, overflow and deep trees.
The shared Alice/Bob report seals `[2,3,2]` with peaks of five and three.

This is a sizing experiment for valid fixture declarations, required keys,
ordinary const slices, inline fixed arrays and flattened unions with a
`type` discriminator. Custom wire rules would need new bounds. Keep runtime
checks on every store and reservation, including malformed input.
`PlanFull` and `SizeOverflow` distinguish capacity from range. The estimate
excludes scanner state, stack frames, aggregate byte counters, allocator
overhead and result storage. The experiment makes no throughput claim.

At Zig revision `be248cc1fdc3cc654f9ec8ba68514bcb93b204fe`,
[lib/std/json/static.zig lines 276–312](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/static.zig#L276)
and [330–390](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/static.zig#L330)
pair reflected names with field types. We reuse that technique with the
fixture union format. [lib/std/math.zig lines 798–827](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/math.zig#L798)
supply the inclusive integer range helper and tests. The schedule and byte
bounds above are specific to this experiment.
