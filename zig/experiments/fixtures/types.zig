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

pub const all = .{
    Point,    Person,     Polygon,    Tags,      Article, Publication, WeeklyDigest,
    Employee, Department, Company,    Committee, Matrix,  Tensor,      Result,
    Batch,    Node,       Expression, Group,     Report,
};
