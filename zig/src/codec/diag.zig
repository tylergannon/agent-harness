const std = @import("std");

pub const max_depth: usize = 64;

pub const WireError = error{
    Syntax,
    TrailingData,
    InvalidText,
    InvalidNumber,
    OutOfRange,
    UnknownKey,
    DuplicateKey,
    MissingKey,
    InvalidLength,
    MaxItemsExceeded,
    UnknownEnum,
    UnknownTag,
};
pub const Reason = enum {
    Syntax,
    TrailingData,
    InvalidText,
    InvalidNumber,
    OutOfRange,
    UnknownKey,
    DuplicateKey,
    MissingKey,
    InvalidLength,
    MaxItemsExceeded,
    UnknownEnum,
    UnknownTag,
};
pub const ResourceError = error{
    OutOfMemory,
    PlanFull,
    DepthLimit,
    ProbeLimit,
    SizeOverflow,
    Inconsistent,
};
pub const DecodeError = WireError || ResourceError;
pub const EncodeError = std.Io.Writer.Error || error{ InvalidText, NonFinite, DepthLimit, DuplicateKey, MaxItemsExceeded };

pub const Segment = union(enum) { field: []const u8, index: usize };
pub const Diagnostic = struct {
    storage: []Segment,
    reason: Reason = undefined,
    offset: usize = undefined,
    path: []const Segment = &.{},
    depth: usize = 0,
};
pub const Frame = struct {
    parent: ?*const Frame = null,
    segment: Segment,
};

pub fn reasonFromError(err: WireError) Reason {
    return switch (err) {
        inline else => |e| @field(Reason, @errorName(e)),
    };
}

/// Records a WireError into `maybe_diag` if non-null. Never call for ResourceError.
pub fn record(maybe_diag: ?*Diagnostic, err: WireError, offset: usize, frame: ?*const Frame, extra: ?Segment) WireError {
    if (maybe_diag) |d| {
        d.reason = reasonFromError(err);
        d.offset = offset;
        var depth: usize = @intFromBool(extra != null);
        var cur = frame;
        while (cur) |f| : (cur = f.parent) depth += 1;
        d.depth = depth;
        const cap = @min(depth, d.storage.len);
        var idx = depth;
        if (extra) |seg| {
            idx -= 1;
            if (idx < cap) d.storage[idx] = seg;
        }
        cur = frame;
        while (cur) |f| : (cur = f.parent) {
            idx -= 1;
            if (idx < cap) d.storage[idx] = f.segment;
        }
        d.path = d.storage[0..cap];
    }
    return err;
}
