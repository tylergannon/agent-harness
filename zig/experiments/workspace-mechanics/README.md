# Where to keep unfinished counts and union choices

**Keep the opening index in the traversal frame** when a visit owns a
reservation until it closes. It survives list relocation, leaves the
metadata width dependent only on counts and ordinals, and removes suffix
moves. Both approaches worked for every representable trace tested.

Run on Bob with Zig 0.17.1 from this directory.

```sh
zig test --dep fixtures -Mroot=tests.zig -Mfixtures=../fixtures/root.zig
zig test -O ReleaseSafe --dep fixtures -Mroot=tests.zig -Mfixtures=../fixtures/root.zig
```

## What changes in the workspace

[The recorder](workspace.zig) takes events from a traversal. An opening
reserves one initialized cell in encounter order. A close fills that
cell. A known value, such as a discriminator seen first, immediately
appends one cell. A late discriminator can resolve between fields.

- **Frame** stores the opening index as a local `usize` in the visitor.
  Reacquire the slice before patching. A pointer saved at entry could
  dangle after a nested call.
- **Suffix** pushes the opening index into the last free cell of the
  same array. This requires properly nested reservations. Pop the index
  from the current right edge. The recorded values and pending indices must both
  fit in the chosen unsigned cell type.

For a prefix of length L (including holes) and D open reservations, the
live metadata occupies L or L + D cells respectively. The frame strategy
also holds D logical indices in the traversal. Count these separately
from the actual compiled stack frame. The aggregate text and native byte
counters in [alignment-buckets](../alignment-buckets/README.md) are
independent of this comparison. Neither recorder stores string lengths
or allocates result data.

### Alice and Bob

The shared Report has two groups with three and two scores. The oracle
expects patch targets 1, 2, 0 and sealed counts `[2, 3, 2]`. The last
opening has three prefix cells and two pending counts.

| Observation with u16 cells | Frame | Suffix |
| --- | ---: | ---: |
| Peak metadata cells | 3 | 5 |
| Minimum fixed bytes | 6 | 10 |
| Peak logical local index bytes on Bob | 16 | 0 |
| Final expandable span starting from zero, cells | 4 | 8 |
| Allocation requests / actual relocations | 3 / 2 | 3 / 2 |
| Bytes copied by ArrayList on relocation | 6 | 12 |
| Additional bytes moved to shift pending indices | 0 | 4 |

These growth figures use doubling, exact capacity requests and forced
relocation. They exclude allocator internals. Initial allocation moves
no bytes. For fixed storage a short span returns `PlanFull` before
opening a partial reservation.

### When the index changes the cell width

[The width test](tests.zig) emits 1,000 successive list counts cycling
from 0 through 100, as for a fixed array of bounded lists. Only one is
open at a time.

| Storage | Largest stored value | Smallest unsigned width | Peak metadata on Bob |
| --- | ---: | ---: | ---: |
| Frame | 100 | u7 | 1,000 × 1 = 1,000 bytes |
| Suffix | 999 | u10 | 1,001 × 2 = 2,002 bytes |

One local index is live for the frame version. The cost difference
comes mostly from widening every cell. At u8 both accept index 255,
only the frame version can reserve index 256, and both reject a count
of 256 with `SizeOverflow`. Growth cannot repair a width mismatch.
These are explicit widths for the experiment. A generator would need
an enforced count limit to justify the narrow choice.

## Growth, errors and lifetime

The caller owns the fixed slice or the list and its allocator. One
synchronous call borrows them exclusively. The list's item slice spans
the full workspace so any live suffix survives reallocation. Use
existing spare capacity first, otherwise double the span with checked
size limits. Reacquire the slice and shift the suffix with an
overlap-safe move. The frame variant has no suffix. No operation
restarts the traversal or switches policy.

Only the returned prefix is sealed. It expires on the next call or
release of the backing. An error clears the logical cursors and unwinds
the local indices. Dirty cells and retained capacity are reusable.
The growth tests disable allocator remapping, observe actual address
changes with three reservations pending, fail each allocation in turn,
and check the stopping event against an equally short fixed buffer.
They overwrite the storage before a new call. A separate test moves
three pending indices by one cell without allocating.

## Evidence and limits

[The oracle](cases.zig) uses [shared fixture values](../fixtures/README.md)
to compute preorder facts directly, then emits events that reveal the
unknowns later. The tests exercise Point, Report, Tensor, Batch and
Expression with 64 seeds each and two discriminator schedules. Ordinary
fields follow declaration order. A separate trace resolves a discriminator
midway through the payload. The observer checks the index at each actual
patch, including an intentionally corrupted pop with equal counts.
All four combinations run against the same expected facts. Small fixed
cases cover every shorter capacity, exact fit and one extra cell.

These are bounded event traces. They isolate workspace behavior from
JSON recognition, strategy selection, result allocation and recursion
limits. In the unobserved code the visitor owns its slot lexically.
The primitives assume correct pairing and are unsuitable as public
handles across calls. An iterative reader with compact explicit frames
could benefit from a suffix if avoiding a per-frame index saves enough
space. That case still needs measurement.

### Optimized code

```sh
zig build-obj probe.zig -O ReleaseFast -fllvm -femit-bin=/tmp/workspace-probe.o
objdump -dr -Mintel /tmp/workspace-probe.o
```

[These probes](probe.zig) use fixed u16 storage with observers compiled
out. On Bob, x86-64 Linux, Zig 0.17.1 with normal LLVM inlining,
`frameShallow` kept the outer index in RAX and the child in R8. The
recursive frame visitor held its index in R14 across its self-call.
The suffix visitor wrote and reloaded a 16-bit index in the workspace.
The frame visitor pushed seven registers. The suffix visitor pushed six
and reserved another 24 bytes. Including the eight-byte return address
gives 64 and 80 bytes per recursive visit respectively. These totals
include all visitor state and depend on the compiler and call shape.
They provide no throughput estimate or general stack guarantee.

### Worked precedents from the token cache

- [simd-json 00a71f6, src/stage2.rs, lines 509–578](https://github.com/simd-lite/simd-json/blob/00a71f6a931f7f365c23d7fc8d1f84ad693304d3/src/stage2.rs#L509-L578)
  saves a container start in traversal state and fills the header at
  close. Here the target is one integer in movable scratch.
- [Zig be248cc, lib/std/array_list.zig, lines 1355–1381](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/array_list.zig#L1355-L1381)
  attempts remapping before copying the item slice to a new allocation.
  [Lines 1241–1247](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/array_list.zig#L1241-L1247)
  describe pointer invalidation. The pinned local source matched the
  cached file byte for byte.
