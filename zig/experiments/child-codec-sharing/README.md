# Compile-time duck typing in a generated Zig codec

**One child definition can work with unrelated workspace types.** The
parent passes a concrete pointer to `Codec(T).visit`. Zig infers its type
from `work: anytype` and checks the operations reached for that declaration
and phase. The type is known at compile time. Counts, capacities, buffers
and cursor positions are runtime data.

## Run the small proof

On Bob with Zig 0.17.1, run this from the experiment directory.

```sh
zig test proof.zig
```

[proof.zig](proof.zig) uses the actual [generated visitor](codec.zig).
The example input is two rows, `[[10, 20, 30], [40, 50]]`. Both calls
below produce counts `[2, 3, 2]` and reconstruct the original rows.

```zig
const C = Codec(Rows);
const a = try C.run(&rows, limits, t.allocator, &fixed);   // Fixed(u8, .frame)
defer t.allocator.free(a.block);
const b = try C.run(&rows, limits, t.allocator, &growing); // Expandable(u32, .frame)
defer t.allocator.free(b.block);
```

Those writers share implementation code. To test whether that matters,
the second test supplies two unrelated objects directly to the same
visitor. Neither declares a common interface.

```zig
try C.visit(.measure, &rows, &observer, view, limits, {});
// Allocate the result from the measured layout.
try C.visit(.construct, &rows, &replay, view, limits, &result);
```

| Specialization | Methods Zig requires on the workspace | Evidence |
| --- | --- | --- |
| Measure rows | `open`, `resolve` | Observer stores two counters and checks patches in closing order, slots 1, 2, 0 with counts 3, 2, 2. |
| Construct rows | `read` | Replay supplies independently specified counts in opening order, 2, 3, 2. |
| Visit a scalar in either phase | None | Both workspace and layout arguments are `void`. |

**Try the boundary.** [reject.zig](reject.zig) deliberately omits
`resolve` during measurement and passes the observer to construction,
where it lacks `read`. The checker below verifies both compiler errors
at the calls in the visitor. An unrelated compilation failure fails the check.

## Run the full experiment

```sh
zig test --dep fixtures -Mroot=tests.zig -Mfixtures=../fixtures/root.zig
zig test -O ReleaseSafe --dep fixtures -Mroot=tests.zig -Mfixtures=../fixtures/root.zig
python3 inspect_calls.py
```

The suite includes the small proof, then exercises the shared fixture
types. The checker also inspects the optimized machine code. Static
dispatch and sharing one machine-code body are separate claims.

## What the parent owns

[Codec(T)](codec.zig) consumes typed values in declaration order. Measurement
sums native bytes by alignment and counts text bytes. Construction claims
each entire sibling run before filling its elements and writes text into
the final block. The root alone resets scratch, seals counts, requests
result storage and verifies the final cursors. For a declaration without
non-text lists the automatic path passes `void` as scratch. Text still
needs result space.

- [Fixed and Expandable](workspace.zig) select different buffer types at
  compile time. One borrows a slice and returns `PlanFull` on exhaustion.
  The other borrows an ArrayList and allocator and can grow. Both reuse
  the same generic reservation logic. For example, the root can supply
  `ws.Fixed(u16, .frame)` or `ws.Expandable(u32, .frame)`. Automatic
  scratch uses the fixed type with the calculated width and capacity.
- Measurement takes `work: anytype`. A list calls `open()` before its
  children and `resolve(slot, count)` afterwards. Both numbers are
  `usize`. The writer checks narrowing and moves any pending suffix.
  A traversal frame holds the opening index or a dummy token for the
  suffix strategy. No pointer into cell storage survives a child call.
- The root calls `seal()` after all holes close. It returns a
  `Reader(Cell)` containing only a `[]const Cell` over the finished
  prefix. Construction calls `read()` to widen each fact to `usize`.
  The reader has no growth policy, pending strategy or write methods.
  This borrow ends before the writer is reset or its buffer released.
- [View](layout.zig) borrows pointers to the parent's stable cursors. A
  compile-time alignment mask selects them at each edge. Company has buckets
  8 and 2. Committee adds 4 between them. Employee receives the cursors for
  8, 2 and text in both cases. Its permissions go to the parent's second
  or third native counter respectively. All siblings advance the same cursors.
- The caller retains the input unchanged for both synchronous visits. A
  result shares no slices with the input or scratch. The next root invocation
  resets logical scratch, including after a failed child.

## How the parent sizes the call

[Bounds](bounds.zig) composes child requirements at compile time for enforced
list counts and decoded byte limits by list depth. A fixed array repeats its
child's facts. A list also owns one count and reserves rows at the native
stride. Inline records sum coexisting fields. The largest possible stored
count propagates by maximum across children. A suffix must also represent
the last possible opening index. A frame holds that index as a separate
`usize`. The automatic call instantiates an actual fixed array for these
small bounded examples. Generated fixture limits alone provide no proof.

| Witness | What the tests check |
| --- | --- |
| Shared Alice and Bob report | Counts 2, 3, 2. Five cells at suffix peak. 64 bytes of rows, 20 of scores, 8 of text. |
| Committee at two items and two bytes per string | 11 sealed cells, 12 at suffix peak, 292 native bytes and 18 text bytes. The child fits u2 and the root uses u4 with the suffix. |
| Employee after 300 empty lists, maximum count 200 | Suffix needs 304 u9 cells. Forced u8 fails at index 256. Frames use 303 u8 cells plus local indices. |
| Company with at most two employees | Permissions can have 256 elements. That child alone forces u9 under both strategies. 257 violates the enforced limit. |
| Inline Point | Zero metadata cells and zero result allocations. |

These bounds assume acyclic, required fields and representable compile-time
totals. This proof covers ordinary const slices, fixed arrays, records and
numeric or boolean leaves. It leaves wire parsing, arbitrary field order,
unions, recursive types and general sizing to their own experiments.

## Evidence and controls

[Tests](tests.zig) use the [shared generator](../fixtures/README.md) for 32
seeds each of Employee, Company and Committee. A handwritten oracle checks
the ordered counts, total bytes, every nonempty slice address and the final
value across both widths, both pending strategies, both backing policies
and both alignment modes. Separate tests force relocation with two counts open,
fixed exhaustion, allocation failure, narrowing failure and reuse.

The same Observer checks the Alice and Bob report, which has the same
list counts as the two rows. A text-only record uses void scratch and
retains its own text after the original input is overwritten.

[The probe](probe.zig) exports 96 entry points with runtime inputs.
[The checker](inspect_calls.py) follows direct calls in the ReleaseFast LLVM
object using GNU nm and objdump on x86-64 Linux. It checks both Committee
call sites, the chair and a member, with normal inlining enabled.

| Alignment view | Measurement bodies | Bytes | Construction bodies | Bytes |
| --- | ---: | ---: | ---: | ---: |
| Projected to Employee | 8 | 5,910 | 2 | 2,075 |
| Full parent layout | 16 | 11,820 | 4 | 4,150 |

These totals cover the distinct Employee visit symbols for each row on
Bob. They exclude callees, wrappers, padding and other types. Count each
row separately, since an optimizer may merge identical functions across
experiments. They do not measure throughput or compiler evaluation counts.

- With projection, two widths × two pending strategies × two backing
  policies give eight measurement bodies. A program using just fixed
  `u16` with frame indices across the three roots needs only one of
  those combinations. The reader varies only by width.
- Passing the full parent layout adds a second alignment set. This
  doubles the distinct bodies even though the Employee fields are unchanged.
- The checker uses GNU addr2line to trace every indirect call or jump.
  All 12 sites in this object are in ArrayList growth through the caller's
  `std.mem.Allocator` (remap, allocate and free in four expandable writers).
  Workspace operations are direct or inlined. The probe covers the two
  visits and sealing, excluding root result allocation.

With a given writer and projected view, both parents and the standalone
Employee reach the same Employee routine. Changing the writer can change
the emitted measurement routine. Sealing to `Reader(Cell)` removes the
backing and pending policies from construction. A different compiler may
inline or merge routines differently. Inspect the disassembly if the
target counts change.

## Precedents

Zig commit `be248cc1fdc3cc654f9ec8ba68514bcb93b204fe` in the token cache,
under `repos/04ebca0d38e26b4fb430d808/` at that revision, supplies these examples.

- [lib/std/json/static.zig lines 101–118 and 216–231](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/static.zig#L216)
  passes a concrete token source through `anytype` and calls its methods.
  [lib/std/json/static_test.zig lines 291–317](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/static_test.zig#L291)
  exercises that entry point with both a scanner and a reader. Here the
  type inferred at each call is a pointer to the writer or reader.
- [lib/std/json/static.zig lines 335–361](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/static.zig#L335)
  iterates field names and types together. The typed fixture already identifies each field.
- [lib/std/array_list.zig lines 1352–1380](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/array_list.zig#L1352)
  preserves the item slice during relocation. The workspace includes both
  ends in that slice and moves the suffix after reacquiring it.
