# Can a codec promise a scratch budget?

**Yes for these readers.** A fixed workspace for a million enum values
occupied 752 bytes on Bob. Every value reused the same 512-byte name
buffer. An unrestricted list of groups with even an empty scores list per
group needed expandable storage. The difference is what each child leaves
behind for the second pass.

Run `./check.sh` here on Bob with Zig 0.17.1. It checks formatting, compiles
an exact budget, verifies four expected compilation failures by diagnostic,
then runs the [tests](tests.zig) in Debug and ReleaseSafe. For one mode:

```sh
zig test --dep fixtures --dep layout -Mroot=tests.zig \
  -Mfixtures=../fixtures/root.zig -Mlayout=../recursive-generation/storage.zig
```

The experiment uses the [shared fixtures](../fixtures/README.md) and only
the [alignment bucket Storage function](../recursive-generation/storage.zig#L81)
from the recursive experiment. The caller supplies immutable JSON, exclusive
scratch for the duration of the call and a separate result allocator. Reclaim
results together, including allocations left after a late failure.

## Three choices for the author

```zig
const Report = struct {
    groups: []const Group,
    pub const json_schema = .{
        .fields = .{ .groups = .{ .max_items = 2 } },
        .scratch = .bounded,
    };
};
```

- `max_items` restricts the named list. The reader checks the next index
  before visiting the item. The test observes the opening byte and index
  of the third group. Limits on scores belong to Group.
- `.scratch = .bounded` requires a proof at codec construction. Removing
  the groups limit makes the compiler point to `Report.groups`.
- `.scratch = .{ .max_bytes = 1024 }` additionally checks
  `@sizeOf(Codec(T).Workspace)`. For the [single-list example](claims.zig)
  240 bytes compiled and 239 failed. Neither scratch assertion alters the
  accepted input.

With no assertion the codec uses fixed storage when proved and expandable
storage otherwise. A direct `children: []const Self` declines sizing locally.
For indirect recursion, mark the containing implementation
`.scratch = .expandable` before asking for its size. We do this on a wrapper
around the shared Expression. An unmarked indirect cycle can produce a Zig
dependency error. There is no cycle search. An expandable child propagates
to a parent that needs its storage.

## What each codec knows

[Codec(T)](codec.zig) looks only at its own fields, their local restrictions
and the published figures of its direct children. On this schedule each
list reserves one count and each flattened union one dense ordinal. The
visitor keeps the patch index in a local variable across child calls.
Opening a slot immediately counts it as occupied. No cell is released
before replay, so peak and final cell counts coincide.

Records add counts. Alternatives take the larger upper bound. A fixed
array repeats its child. A variable list with no limit can repeat a
zero-cell child indefinitely. If the child can leave even one cell per
item, the list needs expandable facts. An unrestricted count uses
`usize`. Integer width is independent of the number of cells. Arithmetic
overflow loses the fixed guarantee. No input byte budgets, predictions or
sample frequencies enter these decisions.

The ten-level keep/flip declaration that exceeded the previous analyzer's
100,000-branch quota now decodes with eleven facts. Both ten and 32 levels
compile with the default quota. The tests check shared child codec identity
and the address of its storage declaration. They do not count compiler
evaluations. These bounds apply to this reader's operations. A strategy
that records additional facts must publish different figures.

## Physical storage on Bob

The x86-64 [workspaces](workspace.zig) below all have eight-byte alignment.
The final column includes both preceding columns, the scanner and its
backing, result layout counters and cursors, allocator handles, the test
observer pointer, other bookkeeping and padding.

| Fixed workspace | Fact bytes | Shared name bytes | Total bytes |
| --- | ---: | ---: | ---: |
| Person | 0 | 10 | 216 |
| Decision with a two-way union | 1 | 8 | 216 |
| List limited to 255 numbers | 1 | 6 | 232 |
| List limited to 256 numbers | 2 | 6 | 240 |
| Two groups, up to 255 scores each | 3 | 6 | 264 |
| WeeklyDigest | 56 | 5 | 288 |
| List of enums with a 512-byte spelling | 8 | 512 | 752 |

For an expandable workspace, `@sizeOf` covers the handles only for dynamic
arrays. The unbounded Report keeps a fixed six-byte name buffer while
its facts grow. With an unknown name bound the same workspace can grow
the name buffer before borrowing it. Allocation failure ends the call.
The next call can reuse retained capacity.

The byte assertions exclude input, the result, external test observations,
allocator internals and the native call stack. Ordinary typed calls keep
local indices, presence masks, scalar conversions and return state on
that stack. Both passes enforce a limit of 64 open objects and arrays.
64 worked, the next opening failed, and 4,096 siblings needed four levels.
This limit makes no promise about exact machine-stack bytes.

## Evidence and limits

- All 19 shared shapes, including the wrapped Expression, ran with 128
  seeds each. Both passes consume real JSON in wire order. Tests compare
  the constructed values with the independently generated originals.
  An optimized-build failure on an escaped optional biography led to a
  separate regression test. The reader now initializes the payload before
  assigning the optional.
- The one-million-element test observes two million borrows at one address,
  including the full 512-byte spelling. The scratch allocator refuses every
  request. With tracing enabled each release overwrites the borrowed bytes.
  Another test deliberately attempts an overlapping borrow and descent.
  Matchers return indices. Retained strings go directly to result storage.
- Counts cross 255/256 and 65,535/65,536. Tests exercise an item over each
  limit, failed growth with the outer count pending, reuse, a rejected
  unsupported field rule and a schema change breaking a bounded claim.
- The fixture subset uses required fields, nullable values, ordinary const
  slices of nonzero-sized rows aligned up to eight bytes, inline arrays,
  enums and flattened unions. A key shared by multiple arms needs the tag
  first. Distinct keys can precede the tag. This proof covers storage for
  these operations. It does not implement full wire diagnostics or choose
  between decoding strategies.

## Worked precedents

At [lalinsky/json.zig 443bd1c, src/decode.zig lines 1470–1485](https://github.com/lalinsky/json.zig/blob/443bd1c303d75700f769084d82de42628db3b7eb/src/decode.zig#L1470-L1485)
the declaration supplies maximum key and tag sizes. Its
[escape path at lines 1305–1313](https://github.com/lalinsky/json.zig/blob/443bd1c303d75700f769084d82de42628db3b7eb/src/decode.zig#L1305-L1313)
uses a temporary list. We feed decoded fragments into the shared buffer.

At Zig revision `be248cc1fdc3cc654f9ec8ba68514bcb93b204fe`,
[lib/std/json/static.zig lines 335–365](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/static.zig#L335)
finishes key lookup before child parsing.
[lib/std/json/Scanner.zig lines 193–210](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/Scanner.zig#L193)
show escaped token fragments and
[lines 310–331](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/Scanner.zig#L310)
show the nesting stack. Its ordinary capacity request exceeded a 64-byte
backing on Bob because of ArrayList growth. The proof uses the pinned
scanner's underlying byte list to reserve exactly eight bytes for 64 bits.
Recheck that implementation detail on a compiler upgrade.
