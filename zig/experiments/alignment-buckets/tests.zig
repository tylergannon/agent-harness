//! Run from here with `zig test tests.zig`. No dependencies on the codec.
test {
    _ = @import("layout.zig");
    _ = @import("model.zig");
    _ = @import("strings.zig");
    _ = @import("report.zig");
}
