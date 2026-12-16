# Scanning unpadded JSON in 16-byte blocks

These four standalone tests address the [Sprint 0017 SIMD questions](../../docs/SPRINT-0017-proposed-architecture.md#scanning-blocks-of-json-with-simd).
Run each command in this directory on Bob with Zig 0.17.1. Append
`-O ReleaseSafe` to repeat an individual test in the optimized safety mode.

| Experiment | Command | What the reader can rely on for the tested inputs |
| --- | --- | --- |
| [Numeric arrays](numeric_array.zig) | `zig test numeric_array.zig` | For a flat numeric list, count commas before the first closing bracket with a population count. Empty lists take a separate check. No number conversion is needed. |
| [String boundaries](string_boundary.zig) | `zig test string_boundary.zig` | One bit of escape state suffices across blocks. The first unescaped quote ends the body, even after multiple full blocks of backslashes. |
| [Nested arrays](nested_array.zig) | `zig test nested_array.zig` | Mask quoted punctuation with prefix XOR. Process the remaining commas and brackets in order as each block arrives. Only commas at the root array depth count. |
| [String delivery](string_delivery.zig) | `zig test string_delivery.zig` | Copy plain ASCII runs directly to final storage. At escapes and non-ASCII bytes, decode or validate one scalar and resume block scanning. Return the quoted source length and decoded byte length. |

## Evidence and limits

All 11 tests passed in Debug and ReleaseSafe on Bob (`x86_64-linux`).
ReleaseSafe disassembly showed packed byte comparisons (`vpcmpeqb`) in all
four routines, `popcnt` in the numeric counter and a 16-byte `vmovdqu` store
in the delivery loop. This establishes that the compiler emitted SIMD
instructions. No timings were collected.

- Each scan starts at the opening delimiter. The returned end is exclusive.
  A vector load can include bytes from the next field within the supplied
  slice. Those bytes never advance the returned cursor or contribute to the
  count. [Shared helpers](common.zig) fill unused lanes of a short last block
  locally with spaces. Delivery handles its short tail one scalar at a time.
- The [reference tests](scalar.zig) count complete values with
  `std.json.Scanner.skipValue`, skip escaped bytes individually to find
  closing quotes and decode strings separately with `std.json`. Array tests
  vary all 16 source alignments and 32 leading whitespace lengths, with and
  without a following field. At alignment zero they also try every truncation.
- The escape test checks all 65,536 backslash masks with both incoming
  states against a scalar recurrence, including the outgoing state. Source
  tests move runs of 0 through 65 backslashes across every lane.
- The nested counter keeps a stack of up to 64 expected closing delimiters
  including the root. A 65th opening returns `DepthExceeded`. Neither counter
  builds a structural index. Both assume the declared shape and leave full
  grammar checks to construction. For example, `[01,1e+]` yields two candidate
  numbers but must fail validation. A closing quote alone also says nothing
  about the validity of the enclosed spelling.
- Delivery requires disjoint input and output. Only complete, checked runs
  are written. Tests compare both lengths and the bytes, check guard bytes
  around exact, short and roomy destinations, and overwrite the source after
  a split surrogate pair. Malformed UTF-8, raw controls, illegal escapes and
  unpaired surrogates fail. A failed call may have written a prefix. The
  caller must keep it unpublished. The full-block counter is test evidence
  that copying resumes after an escape.

## Worked examples

Paths below are relative to the Agent Harness token cache.

- simdjson at `repos/59b480e72fbc2da5424c2265/0fd234a586ab04fd64b4e3e275503268df5dd194/`
  uses alternating bits and subtraction for escape runs in
  `src/generic/stage1/json_escape_scanner.h:50-135` and carries quote parity
  in `src/generic/stage1/json_string_scanner.h:62-85`. Here the masks are
  16 bits. Its `src/generic/stage2/stringparsing.h:143-200` assumes spare
  output padding. This experiment finds the safe prefix before each store.
- json.zig at `repos/cdc32698f93174822d745019/443bd1c303d75700f769084d82de42628db3b7eb/src/decode.zig:762-789`
  shows a bounded 16-byte scan and first-hit lookup. Delivery also stops at
  high bytes so a multibyte scalar can straddle a block boundary.
