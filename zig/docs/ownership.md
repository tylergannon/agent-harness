# Owning an answer

A successful decode returns a plain value. Every retained string and list, including nested elements, belongs to the result allocator. A plain assignment copies slice descriptors and keeps their original lifetime. Copy the bytes to extend that lifetime.

```zig
const std = @import("std");
const Codec = @import("agent_harness").Codec;
const Finding = struct { message: []const u8 };
const Report = struct { findings: []const Finding };

fn keepFirst(a: std.mem.Allocator, input: []const u8) ![]const u8 {
    var results = std.heap.ArenaAllocator.init(a);
    defer results.deinit();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();

    const report = try Codec(Report).decode(results.allocator(), scratch.allocator(), input);
    _ = scratch.reset(.retain_capacity);
    if (report.findings.len == 0) return error.NoFinding;
    return a.dupe(u8, report.findings[0].message);
}
```

The caller frees the returned copy with `a.free(message)`. The [Review test](../tests/public.zig) reuses scratch across successes and a later failure. Scratch must have independent storage to be reset while results are live. Two handles to the same arena still share its lifetime. Reset only when the last user is done. The codec does no reset. Its temporary tree and scanner are released on every return, but arena frees can retain capacity until reset or teardown.

A caller using a general allocator can dispose of a successful result field by field.

```zig
const report = try Codec(Report).decode(a, scratch, input);
defer {
    for (report.findings) |finding| a.free(finding.message);
    a.free(report.findings);
}
```

Only the codec knows which fields and elements were initialized on failure. It unwinds those children before their containers, leaving earlier answers alone. [Failure sweeps](../tests/allocation.zig) exercise both allocators separately.

Input is borrowed during decode. If the caller needs failed bytes later, copy the original byte slice before reusing its buffer, including when the bytes are invalid UTF-8. Errors contain no borrowed data. Writers may have emitted a prefix when an error occurs. Discard that document.

## Cancellation convention

This codec is synchronous. An operation starting concurrent work must request stop on cancellation and join every worker on every exit before releasing its state. Report uncertain external completion honestly. A local stop cannot establish that a remote side effect was prevented.
