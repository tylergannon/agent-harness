const std = @import("std");
const diag = @import("diag.zig");
const meta = @import("meta.zig");
const layout = @import("layout.zig");

const ResourceError = diag.ResourceError;
pub const BackingKind = enum { fixed, expandable };

pub fn probeBudget(input_len: usize) usize {
    return @max(@as(usize, 64 * 1024), input_len *| 32);
}

/// Owned per-type workspace exposed as `Codec(T).Workspace`.
/// Owns ONLY facts + name buffer; Cursor and Buckets live on the call stack.
pub fn Workspace(comptime bounds: meta.Bounds, comptime max_name_bytes: usize) type {
    const C = bounds.Cell();
    if (bounds.isBounded()) {
        const Fixed = struct {
            pub const Cell = C;
            pub const is_fixed: bool = true;
            pub const backing_kind: BackingKind = .fixed;
            facts: [bounds.cells.?]C = undefined,
            names: [max_name_bytes]u8 = undefined,

            pub fn deinit(_: *@This()) void {}
            pub fn borrowNames(self: *@This(), min_len: usize) ResourceError![]u8 {
                if (self.names.len < min_len) return error.PlanFull;
                return self.names[0..min_len];
            }
            pub fn makeMeasureCtx(self: *@This(), name_buf: []u8, probe_remaining: usize) MeasureCtx(C, .fixed) {
                return .{ .backing = .{ .cells = &self.facts }, .name_buf = name_buf, .probe_remaining = probe_remaining };
            }
        };
        comptime std.debug.assert(@sizeOf(Fixed) == meta.fixedWorkspaceSize(bounds, max_name_bytes));
        return Fixed;
    }
    return struct {
        pub const Cell = C;
        pub const is_fixed: bool = false;
        pub const backing_kind: BackingKind = .expandable;
        allocator: std.mem.Allocator,
        facts: std.ArrayList(C) = .empty,
        names: [max_name_bytes]u8 = undefined,

        pub fn init(scratch_allocator: std.mem.Allocator) @This() {
            return .{ .allocator = scratch_allocator };
        }
        pub fn deinit(self: *@This()) void {
            self.facts.deinit(self.allocator);
            self.* = undefined;
        }
        pub fn borrowNames(self: *@This(), min_len: usize) ResourceError![]u8 {
            if (self.names.len < min_len) return error.PlanFull;
            return self.names[0..min_len];
        }
        pub fn makeMeasureCtx(self: *@This(), name_buf: []u8, probe_remaining: usize) MeasureCtx(C, .expandable) {
            self.facts.clearRetainingCapacity();
            return .{ .backing = .{ .list = &self.facts, .allocator = self.allocator }, .name_buf = name_buf, .probe_remaining = probe_remaining };
        }
    };
}

/// Caller-supplied fixed workspace reusable across types (returns PlanFull if cells or names too short).
pub fn FixedWorkspace(comptime CellType: type) type {
    return struct {
        pub const Cell = CellType;
        pub const is_fixed: bool = true;
        pub const backing_kind: BackingKind = .fixed;
        cells: []CellType,
        names: []u8,

        pub fn init(cells: []CellType, names: []u8) @This() {
            return .{ .cells = cells, .names = names };
        }
        pub fn deinit(_: *@This()) void {}
        pub fn borrowNames(self: *@This(), min_len: usize) ResourceError![]u8 {
            if (self.names.len < min_len) return error.PlanFull;
            return self.names[0..min_len];
        }
        pub fn makeMeasureCtx(self: *@This(), name_buf: []u8, probe_remaining: usize) MeasureCtx(CellType, .fixed) {
            return .{ .backing = .{ .cells = self.cells }, .name_buf = name_buf, .probe_remaining = probe_remaining };
        }
    };
}

/// Caller-supplied expandable workspace reusable across types.
pub fn ExpandableWorkspace(comptime CellType: type) type {
    return struct {
        pub const Cell = CellType;
        pub const is_fixed: bool = false;
        pub const backing_kind: BackingKind = .expandable;
        allocator: std.mem.Allocator,
        facts: std.ArrayList(CellType) = .empty,
        names: std.ArrayList(u8) = .empty,

        pub fn init(scratch_allocator: std.mem.Allocator) @This() {
            return .{ .allocator = scratch_allocator };
        }
        pub fn deinit(self: *@This()) void {
            self.facts.deinit(self.allocator);
            self.names.deinit(self.allocator);
            self.* = undefined;
        }
        pub fn borrowNames(self: *@This(), min_len: usize) ResourceError![]u8 {
            if (self.names.items.len < min_len) {
                self.names.resize(self.allocator, min_len) catch return error.OutOfMemory;
            }
            return self.names.items[0..min_len];
        }
        pub fn makeMeasureCtx(self: *@This(), name_buf: []u8, probe_remaining: usize) MeasureCtx(CellType, .expandable) {
            self.facts.clearRetainingCapacity();
            return .{ .backing = .{ .list = &self.facts, .allocator = self.allocator }, .name_buf = name_buf, .probe_remaining = probe_remaining };
        }
    };
}

/// Thin borrowed pass-1 context for child codegen sharing: specializes only on (Cell, backing_kind).
pub fn MeasureCtx(comptime Cell: type, comptime backing_kind: BackingKind) type {
    const Backing = switch (backing_kind) {
        .fixed => struct { cells: []Cell },
        .expandable => struct { list: *std.ArrayList(Cell), allocator: std.mem.Allocator },
    };
    return struct {
        const Self = @This();
        pub const CellType = Cell;
        pub const kind = backing_kind;
        backing: Backing,
        used: usize = 0,
        pending: usize = 0,
        name_buf: []u8,
        buckets: layout.Buckets = .{},
        depth: usize = 0,
        probe_remaining: usize,

        fn span(self: *const Self) []Cell {
            return if (backing_kind == .fixed) self.backing.cells else self.backing.list.items;
        }
        fn ensure(self: *Self, need: usize) ResourceError!void {
            const total_need = std.math.add(usize, self.used, need) catch return error.SizeOverflow;
            if (backing_kind == .fixed) {
                if (total_need > self.backing.cells.len) return error.PlanFull;
                return;
            }
            const list = self.backing.list;
            if (total_need <= list.items.len) return;
            if (total_need <= list.capacity) {
                list.items.len = list.capacity;
                return;
            }
            const limit = std.math.maxInt(usize) / @sizeOf(Cell);
            if (total_need > limit) return error.SizeOverflow;
            const next = @max(total_need, @min(@max(list.capacity, 8) *| 2, limit));
            list.ensureTotalCapacityPrecise(self.backing.allocator, next) catch return error.OutOfMemory;
            list.items.len = list.capacity;
        }
        pub fn open(self: *Self) ResourceError!usize {
            const slot = self.used;
            try self.ensure(1);
            self.span()[slot] = 0;
            self.used += 1;
            self.pending += 1;
            return slot;
        }
        pub fn patch(self: *Self, slot: usize, value: usize) ResourceError!void {
            const s = self.span();
            if (self.pending == 0 or slot >= self.used or slot >= s.len) return error.Inconsistent;
            s[slot] = std.math.cast(Cell, value) orelse return error.SizeOverflow;
            self.pending -= 1;
        }
        pub fn append(self: *Self, value: usize) ResourceError!void {
            const narrowed = std.math.cast(Cell, value) orelse return error.SizeOverflow;
            const slot = self.used;
            try self.ensure(1);
            self.span()[slot] = narrowed;
            self.used += 1;
        }
        pub fn seal(self: *const Self) ResourceError![]const Cell {
            const s = self.span();
            if (self.pending != 0 or self.used > s.len) return error.Inconsistent;
            return s[0..self.used];
        }
        pub fn spendProbe(self: *Self, bytes: usize) ResourceError!void {
            if (bytes > self.probe_remaining) return error.ProbeLimit;
            self.probe_remaining -= bytes;
        }
    };
}

/// Thin borrowed pass-2 / fixed-path context for child codegen sharing: specializes only on (Cell).
pub fn ConstructCtx(comptime Cell: type) type {
    return struct {
        const Self = @This();
        pub const CellType = Cell;
        facts: []const Cell,
        fact_pos: usize = 0,
        name_buf: []u8,
        cursors: layout.BucketCursors,
        depth: usize = 0,
        probe_remaining: usize = 0,

        pub fn readFact(self: *Self) ResourceError!usize {
            if (self.fact_pos >= self.facts.len) return error.Inconsistent;
            const v: usize = self.facts[self.fact_pos];
            self.fact_pos += 1;
            return v;
        }
        pub fn finish(self: *const Self) ResourceError!void {
            if (self.fact_pos != self.facts.len) return error.Inconsistent;
            try self.cursors.finish();
        }
        pub fn spendProbe(self: *Self, bytes: usize) ResourceError!void {
            if (bytes > self.probe_remaining) return error.ProbeLimit;
            self.probe_remaining -= bytes;
        }
    };
}

pub fn validateWorkspacePtr(comptime WsPtr: type, comptime required_largest: usize) type {
    const pinfo = @typeInfo(WsPtr);
    if (pinfo != .pointer or pinfo.pointer.size != .one or pinfo.pointer.attrs.@"const") {
        @compileError("workspace must be a mutable single-item pointer (*Workspace, *FixedWorkspace, or *ExpandableWorkspace)");
    }
    const W = pinfo.pointer.child;
    if (!@hasDecl(W, "Cell") or !@hasDecl(W, "backing_kind") or !@hasDecl(W, "borrowNames") or !@hasDecl(W, "makeMeasureCtx")) {
        @compileError("invalid workspace type " ++ @typeName(W));
    }
    if (std.math.maxInt(W.Cell) < required_largest) {
        @compileError(std.fmt.comptimePrint("workspace Cell ({s}) cannot represent largest required fact value ({d})", .{ @typeName(W.Cell), required_largest }));
    }
    return W;
}
