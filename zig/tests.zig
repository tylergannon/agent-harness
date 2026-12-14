test {
    _ = @import("tests/contract.zig");
    _ = @import("tests/static/answers.zig");
    _ = @import("tests/static/writers.zig");
    _ = @import("tests/static/fixed.zig");
}
test "import the public module" {
    _ = @import("agent_harness");
}
test "streaming typed answers and mutations" {
    try @import("fixtures/check.zig").batches(2);
}
