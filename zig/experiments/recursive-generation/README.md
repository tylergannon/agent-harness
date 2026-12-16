# Can the two-pass reader handle recursion?

**Yes for the tested trees, mutually recursive records and tagged expressions.**
The same [typed visitor](reader.zig) measures and constructs them. The part
worth selecting separately is how to remember the parent while visiting a
child. Use ordinary calls for acyclic declarations. For recursive declarations
with an explicit memory budget, prefer a caller-supplied frame slice. Calls
also worked at shallow depths on Bob, but a depth count alone cannot promise
a machine stack budget.

## Reproduce

Run from this directory on Bob with Zig 0.17.1, x86-64 Linux. These standalone
[tests](tests.zig) use the [shared fixtures](../fixtures/README.md).

```sh
zig test --dep fixtures -Mroot=tests.zig -Mfixtures=../fixtures/root.zig
zig test -O ReleaseSafe --dep fixtures -Mroot=tests.zig -Mfixtures=../fixtures/root.zig
```

All 12 tests passed in both modes. Each mode checks 2,048 seeded documents
(512 each for Node, Expression, mutually recursive Left/Right and the
acyclic Report) with fixed and growing fact storage and both driver requests.
Report always selects calls. A separate walk of the native values predicts
the facts, byte totals and number of conversions. Each of these fixture
records has at most one field that emits facts, so shuffled field order
preserves the oracle's sequence. Literal cases check physical addresses,
including the Alice and Bob Report with counts `[2, 3, 2]` in 92 result bytes.

## What happens on a recursive edge

[Graph.of](storage.zig) distinguishes a type on the active path from
one already completed. Node has three entries including the slice and
text. The back edge terminates discovery. Two Report fields reuse a
completed description without turning their parent into a recursive type.
Zig specializes the visitor by type within a reader. The runtime depth
and occurrence index never enter that specialization.

- **Calls** keep state in the typed visitor and call the child directly.
- **Frames** store the same state with a destination and a generated
  continuation. The scanner's nesting height indexes the active frame.
  Opening a child returns to the driver. Closing it exposes the previous
  frame again. Each continuation recovers only its own destination type.
  The call drops destination references on every exit.
- **Acyclic roots** have zero-sized frame and limit types, even if frames
  were requested. A fixed numeric pair also uses zero facts and makes no
  result allocation. Both drivers still need a JSON scanner.

The two visits use the same forward-only scanner operations. Count lengths
and select variants on the first pass. On the second, claim each complete
run at its opening, convert numbers once and copy decoded text into the
result. Each incoming payload key in Expression identifies exactly one
arm. The actual discriminator must appear once and agree. A call with
`arguments` first can therefore descend immediately, even with every
`type` last. No subtree is searched again.

## Three separate costs

For R with children A and B, and A with child C, names precede children.

| Account | Observed on Bob |
| --- | --- |
| Result | One 100-byte request. A, B and C start at offsets 0, 32 and 64. Text `RACB` starts at 96. The root is returned by value. |
| Facts | Four `usize` cells, `[2, 1, 0, 0]`, occupying 32 live bytes. A frame holds each unresolved index across possible list growth. |
| Traversal | Six simultaneously open objects and arrays. In explicit mode that uses 384 frame bytes. The scanner has a separate 1 KiB fixed backing buffer. |

Aggregate text and alignment counters are separate from facts. The byte
totals exclude the test observer, allocator overhead, unused capacity,
and local variables. As in [alignment-buckets](../alignment-buckets/README.md),
the caller owns result memory as a group. Keep input immutable until return.
Scratch is exclusive to the synchronous call and reusable afterward. A failed
conversion may consume result capacity. The decoder returns no partial value.
Tests poison input and facts, force allocation and capacity failures, and
reuse storage after a deferred range error at `arguments[1].value` while an
earlier answer stays live.

## Depth, breadth and work

Depth counts open JSON objects and arrays. The experiment caps calls at
64 and frames at 4,096, even if the caller specifies more. These are test
limits. An opening beyond the effective depth returns `DepthLimit`. A short
frame slice returns `FramesFull`. Neither condition restarts the reader.

| Test | Observation |
| --- | --- |
| 4,096 leaf siblings | Four open containers, 4,097 counts, identical in both drivers |
| Chain of n calls around one number, all tags last | Exactly 2n + 1 open containers at peak and 9n + 7 scanner tokens per pass including end-of-document |
| Deepest successful chain tested | 31 calls with native recursion, 2,047 with explicit frames. The next call exceeds each configured ceiling. |
| Truncated chain with 300 openings of a Node and children list | Both stop after 15 scanner tokens at depth 10 with no construction pass |

The chain test also supplies one fewer frame and lowers the depth by one
independently. Token counts measure scanner output for these spellings.
Escapes can produce additional fragments. There is no timing claim.

## Compiled stack cost

```sh
zig build-obj -O ReleaseFast -fllvm --dep fixtures -Mroot=probe.zig -Mfixtures=../fixtures/root.zig -femit-bin=/tmp/recursive-probe.o
objdump -dr -Mintel /tmp/recursive-probe.o
```

In the [probe](probe.zig), LLVM inlined the arguments-list loop into the
self-calling Expression visitor. Its prologue pushed six registers and
reserved 0xe8 bytes. Including the return address, that adds **288 machine
stack bytes** per nested expression. The explicit walk calls a continuation
indirectly. `frameBytes` returns 64, so one more call object and arguments
list add **128 caller-provided bytes**. The caller may keep this array off
the machine stack. Both still have fixed call overhead and transient costs
such as float conversion. These figures depend on code generation, build
mode and declaration. The acyclic Report walk emitted no frame continuation.

## Boundary of this proof

The reader accepts the fixture subset of required records, ordinary const
slices of nonzero-sized elements, text, u32, f64 and flattened unions
with distinct payload keys. It uses a 63-field mask and a 64-byte name
buffer. Numeric error observations retain a 12-segment path prefix. This
is a traversal experiment, without the production wire contract or general
diagnostics. Values are finite trees. The code does not reconstruct shared
identity or cycles.

For example, if two arms both accept `payload` and its children require
different measurements, that key alone cannot choose an arm. This generator
rejects overlapping payload keys at compile time. The
[union narrowing experiment](../union-narrowing/README.md) investigates
shared keys. Its local probes would need a separate work bound before using
them at every recursive level. The linear token result here relies on
unambiguous keys.

## Worked precedents

The cached Zig revision `be248cc1fdc3cc654f9ec8ba68514bcb93b204fe`
matched Bob's installed files byte for byte.

- [lib/std/json/static.zig, lines 335–365](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/static.zig#L335-L365)
  matches names and tracks seen fields using type information.
- [lib/std/json/dynamic.zig, lines 82–124](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/dynamic.zig#L82-L124)
  keeps unfinished containers on a stack. Here the continuation writes
  directly into a typed destination.
- [lib/std/json/Scanner.zig, lines 309–338](https://codeberg.org/ziglang/zig/src/commit/be248cc1fdc3cc654f9ec8ba68514bcb93b204fe/lib/std/json/Scanner.zig#L309-L338)
  supplies nesting height and stack reservation. The reader checks its
  limit before consuming each expected opening.
