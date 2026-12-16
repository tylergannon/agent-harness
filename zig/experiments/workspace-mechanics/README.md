# Where to remember an unfinished array count

**Save the index in a local variable.** When the reader opens an array,
it leaves a space for the count. When it reaches the closing bracket, it
writes the count at that index. The same trick works for a union whose
tag comes after its payload.

We stop at clever. Prefer a simple, well-chosen algorithm over a hard
or experimental one. Here the function reading each array stays active
until that array ends. It already has somewhere to remember the index.

## Why one local variable works

For `[[1, 2, 3], [4, 5]]`, the second pass needs the outer count first,
even though the first pass learns it last. Each `?` below marks a cell
that the reader will fill later.

| First pass | Counts so far | What the function remembers |
| --- | --- | --- |
| Open the outer array | `[?]` | Save index 0 |
| Open the first inner array | `[?, ?]` | Save index 1 in the child call |
| Finish the first inner array | `[?, 3]` | Write 3 at index 1 and return |
| Open the second inner array | `[?, 3, ?]` | Save index 2 in the next child call |
| Finish the second inner array | `[?, 3, 2]` | Write 2 at index 2 and return |
| Finish the outer array | `[2, 3, 2]` | Write 2 at index 0 |

**The buffer can move and index 0 still means index 0.** In the frame
version of [`visit`](workspace.zig), each call keeps its own `slot`.
When it calls `resolve`, the writer gets the current slice and writes
through it. A pointer saved before a child call could have gone stale.

## Run the comparison

Run on Bob with Zig 0.17.1 from this directory.

```sh
zig test --dep fixtures -Mroot=tests.zig -Mfixtures=../fixtures/root.zig
zig test -O ReleaseSafe --dep fixtures -Mroot=tests.zig -Mfixtures=../fixtures/root.zig
```

## Why we tried a second approach

Could we save space by putting the indices in the same buffer as the
counts? [The recorder](workspace.zig) compares two ways to remember them.

- **Frame** is the local variable above. Each active call keeps a
  `usize` index. The buffer holds only counts and union choices.
- **Suffix** stores the pending indices at the right end of the buffer.
  Counts and union choices grow from the left. The last index saved must
  be the first one used. When the buffer grows, the indices have to move
  to its new right edge.

Both worked on the tested inputs when the values fit. We keep the suffix
version here for comparison. The local variable avoids the harder problem
of maintaining a second stack as the buffer grows.

Each count or union choice takes one cell, even while unfinished. The
suffix adds one more cell per unfinished value. A tag seen first can be
recorded immediately. A tag seen between fields frees its pending index
before the reader visits the remaining fields.

### Alice and Bob

The [shared Report](cases.zig) contains Alice's three scores and Bob's
two. It gives the same counts as the example above. When Bob's list
opens, the buffer holds three counts and two are unfinished. That's
three cells with local indices or five with a suffix.

| Observation with u16 cells | Frame | Suffix |
| --- | ---: | ---: |
| Peak metadata cells | 3 | 5 |
| Minimum fixed bytes | 6 | 10 |
| Size of the two local indices on Bob, before optimization | 16 bytes | 0 bytes |
| Final expandable span starting from zero, cells | 4 | 8 |
| Allocation requests / actual relocations | 3 / 2 | 3 / 2 |
| Bytes copied by ArrayList on relocation | 6 | 12 |
| Additional bytes moved to shift pending indices | 0 | 4 |

These growth figures use doubling, exact capacity requests and forced
relocation. They exclude allocator internals. Initial allocation moves
no bytes.

### When the index changes the cell width

[The width test](tests.zig) emits 1,000 successive list counts cycling
from 0 through 100, as for a fixed array of bounded lists.

| Storage | Largest stored value | Smallest unsigned width | Peak metadata on Bob |
| --- | ---: | ---: | ---: |
| Frame | 100 | u7 | 1,000 × 1 = 1,000 bytes |
| Suffix | 999 | u10 | 1,001 × 2 = 2,002 bytes |

Only one list is open, yet the suffix needs wider cells throughout
the buffer to store index 999. With `u8` cells both versions can use
index 255. Only the frame version can open a list at index 256. Both
reject a count of 256 with `SizeOverflow`. More cells cannot fix that.
These are explicit widths for the experiment. A generator would need
an enforced count limit to justify the narrow choice.

## Growth, errors and lifetime

The caller supplies a fixed slice or an `ArrayList` and its allocator.
Only one call uses this storage at a time. If the fixed slice lacks room
for the next operation, the reader returns `PlanFull`. With a list we let
Zig handle reallocation. The experiment uses spare capacity first, then
doubles the usable space within checked size limits. The list copies
only `items` when it has to allocate a replacement. We keep both ends
inside that slice so the pending indices survive. Only the suffix
version needs an extra move after growth.

Keep the error path simple too. If an allocation fails, return the error.
The calls unwind and their local indices disappear. The next call starts
at zero and can reuse the storage. On success, `record` returns a read-only
slice of completed counts and choices. It expires on the next call or
when the caller frees the backing storage.

The growth tests disable allocator remapping, observe actual address
changes with three reservations pending, fail each allocation in turn,
and check the stopping event against an equally short fixed buffer.
They overwrite the storage before a new call. A separate test moves
three pending indices by one cell without allocating.

## Evidence and limits

[The test generator](cases.zig) reads lengths and tags directly from
[shared fixture values](../fixtures/README.md) to predict the final
sequence. It gives the recorder events that reveal those values as the
reader would learn them. The tests exercise Point, Report, Tensor, Batch and
Expression with 64 seeds each and two discriminator schedules. Ordinary
fields follow declaration order. A separate trace resolves a discriminator
midway through the payload. The observer checks the index at each actual
patch, including an intentionally corrupted pop with equal counts.
All four combinations run against the same expected facts. Small fixed
cases cover every shorter capacity, exact fit and one extra cell.

The experiment starts with bounded events and ends with the recorded
integers. JSON parsing, recursion limits and [result allocation](../alignment-buckets/README.md)
are separate questions. Text lengths and native byte totals stay outside
the metadata buffer.

Keep each index inside the call that opened it and use it once. The
low-level helpers assume this discipline. They cannot tell a stale index
from a new one with the same number. Keeping the index local makes a
system for tracking and validating old indices unnecessary.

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
