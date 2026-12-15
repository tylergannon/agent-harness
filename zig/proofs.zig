//! Private, test-only reader components. No production entry point.
test {
    _ = @import("tests/proofs/options.zig");
    _ = @import("tests/proofs/model.zig");
    _ = @import("tests/proofs/contracts.zig");
    _ = @import("tests/proofs/recovery.zig");
    _ = @import("tests/proofs/report.zig");
    _ = @import("tests/proofs/visit.zig");
    _ = @import("tests/proofs/text.zig");
    _ = @import("tests/proofs/layout.zig");
    _ = @import("tests/proofs/bounds.zig");
    _ = @import("tests/proofs/workspace.zig");
}
