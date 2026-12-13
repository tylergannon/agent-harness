const std = @import("std");
const t = std.testing;
const c = @import("common.zig");
const Text = c.Text;
const Codec = @import("agent_harness").Codec;

const Person = struct {
    name: Text,
    age: i64,
    email: ?Text = null,
    pub const json_schema = .{
        .description = "Person represents a person with basic information",
        .fields = .{
            .name = .{ .description = "Name is the person's full name" },
            .age = .{ .description = "Age is the person's age in years" },
            .email = .{ .description = "Email is an optional email address", .required = false },
        },
    };
};

const Team = struct {
    teamName: Text,
    members: []const Person,
    pub const json_schema = .{
        .description = "Team represents a team of people",
        .fields = .{
            .teamName = .{ .description = "TeamName is the name of the team" },
            .members = .{ .description = "Members is a list of people in the team" },
        },
    };
};

pub const Config = struct {
    name: Text,
    max_retries: ?i64,
    nickname: ?Text,
    metadata: ?Detail,
    backup: ?Detail,
    tags: ?[]const Text,
    pet: ?union(enum) {
        Cat: struct { lives: i64 },
        Dog: struct { name: Text },
        pub const json_schema = .{ .discriminator = "!kind" };
    },
    timeout: ?i64,
    detail: ?Detail,
    const Detail = struct { message: Text };
    pub const json_schema = .{
        .require_nullable_fields = false,
        .fields = .{ .timeout = .{ .required = true }, .detail = .{ .required = true } },
    };
};

pub const Batch = struct {
    events: []const union(enum) {
        Created: struct {
            name: Text,
            pub const json_schema = .{ .description = "Created is a value implementation of Event." };
        },
        Deleted: struct {
            id: Text,
            pub const json_schema = .{ .description = "Deleted is a pointer implementation of Event." };
        },
        pub const json_schema = .{ .discriminator = "!kind" };
    },
    pub const json_schema = .{ .description = "Batch is the desired supported shape: one direct, one-dimensional slice of a registered interface union on a named struct field." };
};

const Paint = struct { c: enum { ColorRed, ColorGreen, ColorBlue } };

test "Polytype reference schemas and local nullable projections" {
    try c.schema(Batch, @embedFile("../testdata/polytype/Batch.json"));
    try c.schema(Paint, @embedFile("../testdata/polytype/Paint.json"));
    inline for (.{ Person, Team, Config }, .{ "Person", "Team", "Config" }) |T, name| {
        const local = @embedFile("../testdata/local/" ++ name ++ ".json");
        const original = @embedFile("../testdata/polytype/" ++ name ++ ".json");
        try c.schema(T, local);
        // Undo only the documented null arms. Everything else, including
        // descriptions, branch order and required lists, must still match.
        const parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, local, .{});
        defer parsed.deinit();
        const root = parsed.value.object.get("properties").?.object;
        const props = if (T == Team) root.get("members").?.object.get("items").?.object.get("properties").?.object else root;
        const keys: []const Text = if (T == Config) &.{ "max_retries", "nickname", "metadata", "backup", "tags", "pet" } else &.{"email"};
        for (keys) |key| {
            const prop = props.getPtr(key).?;
            if (prop.object.getPtr("type")) |types| {
                try t.expectEqual(2, types.array.items.len);
                try t.expectEqualStrings("null", types.array.items[1].string);
                types.* = types.array.items[0];
            } else {
                const branches = &prop.object.getPtr("anyOf").?.array;
                const last = branches.pop().?;
                try t.expectEqualStrings("null", last.object.get("type").?.string);
                if (!std.mem.eql(u8, key, "pet")) {
                    try t.expectEqual(1, branches.items.len);
                    prop.* = branches.items[0];
                }
            }
        }
        const normalized = try std.json.Stringify.valueAlloc(t.allocator, parsed.value, .{});
        defer t.allocator.free(normalized);
        try c.compare(original, normalized);
    }
    try t.expect(Codec(Batch).strict_shape and !Codec(Team).strict_shape);
}

pub const batch =
    \\{"events":[{"!kind":"Created","name":"first"},{"!kind":"Deleted","id":"gone"}]}
;
pub const config =
    \\{"name":"n","max_retries":0,"nickname":"","metadata":{"message":"m"},"backup":{"message":"b"},"tags":["x","y"],"pet":{"!kind":"Cat","lives":9},"timeout":9223372036854775807,"detail":{"message":"ok"}}
;
const minimal =
    \\{"name":"n","timeout":null,"detail":null}
;

test "seven probe round trips, including late tags and empty lists" {
    try c.roundTrip(Batch, batch, batch);
    try c.roundTrip(Batch,
        \\{"events":[{"name":"first","!kind":"Created"},{"id":"gone","!kind":"Deleted"}]}
    , batch);
    const team =
        \\{"teamName":"t","members":[{"name":"a\"b","age":0},{"name":"c","age":3,"email":""}]}
    ;
    try c.roundTrip(Team, team, team);
    const person =
        \\{"name":"A","age":1}
    ;
    try c.roundTrip(Person, person, person);
    for ([_]Text{
        minimal, config,
        \\{"name":"n","tags":[],"pet":{"!kind":"Dog","name":"D"},"timeout":0,"detail":null}
    }) |input| try c.roundTrip(Config, input, input);
    try c.roundTrip(Batch, "{\"events\":[]}", "{\"events\":[]}");
}

test "nine probe rejections remain and two formerly forbidden nulls are valid" {
    try c.reject(Batch, "{}", error.MissingField);
    try c.reject(Batch, "{\"events\":null}", error.WrongType);
    try c.reject(Batch, "{\"events\":[{}]}", error.MissingTag);
    try c.reject(Batch, "{\"events\":[{\"!kind\":\"Other\"}]}", error.UnknownTag);
    try c.reject(Batch, "{\"events\":[{\"!kind\":\"Created\",\"!kind\":\"Deleted\"}]}", error.DuplicateField);
    try c.reject(Batch, "{\"events\":[{\"!kind\":\"Created\",\"name\":\"x\",\"id\":\"y\"}]}", error.UnknownField);
    try c.reject(Config, "{\"name\":\"n\",\"timeout\":null}", error.MissingField);
    try c.reject(Person, "{\"name\":\"n\",\"age\":\"2\"}", error.WrongType);
    try c.reject(Person, "{\"name\":\"n\",\"age\":9223372036854775808}", error.Overflow);
    try c.roundTrip(Config, "{\"name\":\"n\",\"pet\":null,\"timeout\":null,\"detail\":null}", minimal);
    try c.roundTrip(Person, "{\"name\":\"n\",\"age\":1,\"email\":null}", "{\"name\":\"n\",\"age\":1}");
    try c.reject(Paint, "{\"c\":\"orange\"}", error.UnknownTag);
}
