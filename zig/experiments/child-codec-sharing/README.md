# Sharing generated child codecs

**A parent can choose the width, scratch policy and alignment buckets while
sharing one Employee routine per pass.** On Bob the optimized calls from
Company, Committee and a direct Employee root reached the same two addresses.
The cost visible in this probe is three borrowed cursor pointers and one
indirect call per workspace operation. Throughput remains unmeasured.

Run here on Bob with Zig 0.17.1.

```sh
zig test --dep fixtures -Mroot=tests.zig -Mfixtures=../fixtures/root.zig
zig test -O ReleaseSafe --dep fixtures -Mroot=tests.zig -Mfixtures=../fixtures/root.zig
python3 inspect_calls.py
```

## What the child receives

[Codec(T)](codec.zig) takes typed fixture values as events in declaration
order. Both visits descend through the same fields. The first measures text,
sums native bytes by alignment and records list counts. The second reads a
count, claims the entire sibling run, fills the elements and writes text
directly to the final block. Only the root resets scratch, requests result
storage and checks the final cursors. The test harness keeps the aligned
base alongside the ordinary result so it can check addresses and free it.

- [Workspace](workspace.zig) exchanges `usize` values through three operations.
  Open reserves a hole in preorder. Resolve patches it after visiting children.
  Read widens a sealed fact. The concrete storage checks narrowing, grows the
  caller's ArrayList when allowed, and moves any pending suffix. A traversal
  frame holds the opening index or a dummy token for the suffix strategy.
  No pointer into cell storage survives a child call.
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
and all three modes. Separate tests force relocation with two counts open,
fixed exhaustion, allocation failure, narrowing failure and reuse.

[The probe](probe.zig) exports 72 entry points with runtime inputs.
[The checker](inspect_calls.py) follows direct calls in the ReleaseFast LLVM
object using GNU nm and objdump on x86-64 Linux. It checks both Committee
call sites, the chair and a member, with normal inlining enabled.

| Types passed to Employee | Distinct measurement bodies | Distinct construction bodies |
| --- | ---: | ---: |
| Workspace and projected child view | 1 | 1 |
| Concrete storage and projected child view | 4 | 2 |
| Workspace and full parent view | 2 | 2 |

The concrete control splits measurement by width and pending strategy.
Construction splits only by width. The full view splits both visits by
alignment set. Counts are per mode. LLVM also merged some identical bodies
across modes. In the shared body Employee's three lists produce six indirect
calls during measurement and three during construction. Storage adapters
remain width-specific. These observations concern the emitted object.
They establish neither compiler evaluation counts nor a speed advantage.
If another optimizer inlines a visit or changes merging, inspect the new
disassembly before interpreting a checker failure as a semantic change.

## Precedents

Zig commit `be248cc1fdc3cc654f9ec8ba68514bcb93b204fe` in the token cache,
under `repos/04ebca0d38e26b4fb430d808/` at that revision, supplies three examples.

- [lib/std/Random.zig lines 31–62](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/Random.zig#L31)
  pairs an opaque state pointer with a generated typed adapter. Here the
  adapter implements the three workspace operations.
- [lib/std/json/static.zig lines 335–361](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/static.zig#L335)
  iterates field names and types together. The typed fixture already identifies each field.
- [lib/std/array_list.zig lines 1352–1380](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/array_list.zig#L1352)
  preserves the item slice during relocation. The workspace includes both
  ends in that slice and moves the suffix after reacquiring it.
