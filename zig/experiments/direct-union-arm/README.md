# Finish a fixed union arm directly

[Both test modes passed](tests.zig). A first tag selecting a fixed Point
payload enables one forward cursor, one selection and three scalar
conversions. The test supplies zero result space. The scalar scanners
receive a failing allocator. There is no sizing walk, plan or result
allocation. The field loop still checks duplicates and presence.
Moving the same tag last takes one local probe in this implementation.
Only the decoded discriminator selects the arm, even for distinct payload keys.

128 seeded documents cover both tag positions for both strategies. The
dynamic control takes a caller-supplied typed row buffer and fails on a
short buffer. It does not prove general list layout. The fixed classifier
accepts only flat numeric and boolean records. The other arm has one
u32 list. The 64-byte name buffer bounds the tested declarations.

[json.zig's flattened union](https://github.com/lalinsky/json.zig/blob/443bd1c303d75700f769084d82de42628db3b7eb/src/decode.zig#L1097-L1140)
dispatches directly after a first tag. Here late tags also work. A
separate scanner skips values until the tag, then the selected member
loop checks the actual tag during replay. The probe can allocate scanner
state. Only the direct path makes the allocation-free claim.

## Reproduce on Bob

From `zig/` with Zig 0.17.1 and the [shared fixtures](../fixtures/README.md), run both modes.

```sh
zig test --dep fixtures -Mroot=experiments/direct-union-arm/tests.zig -Mfixtures=experiments/fixtures/root.zig
zig test --dep fixtures -Mroot=experiments/direct-union-arm/tests.zig -Mfixtures=experiments/fixtures/root.zig -O ReleaseSafe
```
