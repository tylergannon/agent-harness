//! Predict the answer directly from the fixture. For example, we can read
//! a list's length right away. The recorder only gets that length at .close.
const fixtures = @import("fixtures");
const types = fixtures.types;
const Event = @import("workspace.zig").Event;

pub const report = types.Report{ .groups = &.{
    .{ .name = "Alice", .scores = &.{ 1, 2, 3 } },
    .{ .name = "Bob", .scores = &.{ 4, 5 } },
} };

pub const Case = struct {
    events: [2048]Event = undefined,
    facts: [1024]usize = undefined,
    targets: [1024]usize = undefined,
    len: usize = 0,
    count: usize = 0,
    patches: usize = 0,
    depth: usize = 0,
    max_depth: usize = 0,
    suffix_peak: usize = 0,

    fn emit(c: *Case, event: Event) void {
        c.events[c.len] = event;
        c.len += 1;
    }

    fn fact(c: *Case, value: usize) void {
        c.facts[c.count] = value;
        c.count += 1;
        c.suffix_peak = @max(c.suffix_peak, c.count + c.depth);
    }

    pub fn begin(c: *Case, value: usize) usize {
        c.depth += 1;
        c.max_depth = @max(c.depth, c.max_depth);
        c.fact(value);
        c.emit(.open);
        return c.count - 1;
    }

    pub fn end(c: *Case, index: usize) void {
        c.targets[c.patches] = index;
        c.patches += 1;
        c.emit(.{ .close = c.facts[index] });
        c.depth -= 1;
    }

    pub fn known(c: *Case, value: usize) void {
        c.fact(value);
        c.emit(.{ .known = value });
    }

    // Declaration order for ordinary fields. Try the same value with
    // discriminators before and after the payload. Ignore all text.
    pub fn add(c: *Case, value: anytype, late: bool) void {
        switch (@typeInfo(@TypeOf(value))) {
            .pointer => |p| if (p.child != u8) {
                const index = c.begin(value.len);
                for (value) |child| c.add(child, late);
                c.end(index);
            },
            .@"struct" => |s| inline for (s.field_names) |name| {
                c.add(@field(value, name), late);
            },
            .@"union" => switch (value) {
                inline else => |payload, tag| {
                    // The shared catalog uses dense automatic tags.
                    const ordinal = @backingInt(tag);
                    if (late) {
                        const index = c.begin(ordinal);
                        c.add(payload, late);
                        c.end(index);
                    } else {
                        c.known(ordinal);
                        c.add(payload, late);
                    }
                },
            },
            .float, .int, .bool => {},
            else => @compileError("unsupported experiment fixture"),
        }
    }
};
