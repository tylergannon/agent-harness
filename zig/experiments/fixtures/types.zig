const Text = []const u8;

pub const Point = struct { x: f64, y: f64, visible: bool };
pub const Person = struct { first_name: Text, last_name: Text, biography: ?Text };
pub const Polygon = struct { vertices: []const Point };
pub const Tags = struct { values: []const Text };

pub const Article = struct { title: Text, tags: []const Text };
pub const Publication = struct { articles: []const Article };
pub const WeeklyDigest = struct { days: [7]Article };

pub const Employee = struct {
    name: Text,
    aliases: []const Text,
    scores: []const f64,
    permissions: []const u16,
};
pub const Department = struct { employees: []const Employee };
pub const Company = struct { employees: []const Employee, revenue: []const f64 };
pub const Committee = struct { chair: Employee, members: []const Employee, votes: []const u32 };

pub const Matrix = []const []const f64;
pub const Tensor = []const Matrix;

pub const Result = union(enum) {
    stop: struct {},
    message: struct { text: Text },
    articles: Publication,
    department: Department,
};
pub const Batch = struct { results: []const Result };

pub const Node = struct { name: Text, children: []const Node };
pub const Expression = union(enum) {
    number: struct { value: f64 },
    variable: struct { name: Text },
    call: struct { function: Text, arguments: []const Expression },
};

pub const Group = struct { name: Text, scores: []const u32 };
pub const Report = struct { groups: []const Group };

pub const Finding = struct { line: u32, message: Text };
pub const NoteBody = struct { message: Text };
pub const CommonNote = union(enum) { info: NoteBody, warning: NoteBody };
pub const CodeKind = enum { @"12", @"34", @"56" };
pub const IncompatibleEvidence = union(enum) {
    labels: struct { payload: []const Text },
    codes: struct { payload: []const CodeKind },
};
pub const TaggedReport = struct {
    title: Text,
    revision: u32,
    findings: []const Finding,
    recommendations: []const Finding,
    note: CommonNote,
    evidence: IncompatibleEvidence,
};

pub const Left = struct {
    label: Text,
    rights: []const Right,
};
pub const Right = struct {
    weight: i32,
    lefts: []const Left,
};

pub const OddInts = struct {
    a: u1,
    b: i1,
    c: u3,
    d: i7,
    e: u7,
    f: i13,
    g: u17,
    h: i33,
    i: u53,
    j: i64,
    k: u64,
};

pub const Floats = struct {
    a: f32,
    b: f64,
    list32: []const f32,
    list64: []const f64,
};

pub const ZstUnit = struct {};
pub const ZstHolder = struct {
    items: []const ZstUnit,
    opt_items: ?[]const ZstUnit,
    zero_arr: [0]u32,
    fixed_bytes: [4]u8,
};

pub const Status = enum(u8) { pending = 1, active = 2, done = 9 };

pub const SchemaRecord = struct {
    pub const json_schema = .{
        .description = "Record with omittable nulls and max_items bounds",
        .require_nullable_fields = false,
        .fields = .{
            .required_opt = .{ .required = true, .description = "Must appear even if null" },
            .tags = .{ .max_items = 3 },
            .opt_scores = .{ .max_items = 2 },
            .empty_only = .{ .max_items = 0 },
        },
    };
    id: u32,
    status: Status,
    omittable: ?Text,
    required_opt: ?i16,
    tags: []const Text,
    opt_scores: ?[]const u16,
    empty_only: []const u8_item,
};
pub const u8_item = struct { v: u8 };

pub const CustomTagged = union(enum) {
    pub const json_schema = .{
        .description = "Union with custom discriminator",
        .discriminator = "kind",
    };
    alpha: struct { count: u16, label: Text },
    beta: struct { flag: bool, values: []const i32 },
};

pub fn WideStruct(comptime N: usize) type {
    @setEvalBranchQuota(100_000);
    var names: [N][]const u8 = undefined;
    var types_arr: [N]type = undefined;
    for (0..N) |idx| {
        names[idx] = std.fmt.comptimePrint("f{d:0>3}", .{idx});
        types_arr[idx] = switch (idx % 4) {
            0 => u32,
            1 => i16,
            2 => bool,
            else => Text,
        };
    }
    return @Struct(.auto, null, &names, &types_arr, &@splat(.{}));
}

const std = @import("std");

pub const Wide64 = WideStruct(64);
pub const Wide256 = WideStruct(256);

pub const all = .{
    Point,    Person,     Polygon,    Tags,      Article, Publication, WeeklyDigest,
    Employee, Department, Company,    Committee, Matrix,  Tensor,      Result,
    Batch,    Node,       Expression, Group,     Report,
};

pub const sprint18 = .{
    TaggedReport, Left,       Right,        OddInts, Floats,
    ZstHolder,    SchemaRecord, CustomTagged, Wide64,  Wide256,
};
