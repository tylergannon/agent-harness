pub const WireError = error{ Syntax, TrailingData, InvalidText, InvalidNumber, OutOfRange, UnknownKey, DuplicateKey, MissingKey, InvalidLength, UnknownEnum, UnknownTag, DepthExceeded };
pub const MeasureError = WireError || error{SizeOverflow};
pub const Reason = enum { Syntax, TrailingData, InvalidText, InvalidNumber, OutOfRange, UnknownKey, DuplicateKey, MissingKey, InvalidLength, UnknownEnum, UnknownTag, DepthExceeded };
pub const Segment = union(enum) { field: []const u8, index: usize };
pub const Diagnostic = struct {
    storage: []Segment,
    reason: Reason = undefined,
    offset: usize = undefined,
    path: []const Segment = &.{},
    depth: usize = 0,
};
pub const Frame = struct {
    parent: ?*const Frame,
    segment: Segment,
    pub fn report(last: ?*const Frame, out: *Diagnostic, comptime err: WireError, offset: usize) void {
        var n: usize = 0;
        var item = last;
        while (item) |f| : (item = f.parent) n += 1;
        out.reason = @field(Reason, @errorName(err));
        out.offset = offset;
        out.depth = n;
        out.path = out.storage[0..@min(n, out.storage.len)];
        item = last;
        while (item) |f| : (item = f.parent) {
            n -= 1;
            if (n < out.storage.len) out.storage[n] = f.segment;
        }
    }
};
