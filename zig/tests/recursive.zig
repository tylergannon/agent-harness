const Codec = @import("agent_harness").Codec;

const Node = struct {
    children: []const Node,
};

test "recursive type fails to compile" {
    _ = Codec(Node);
}
