//! Block-local masks. Bit zero always denotes the first byte.
pub const width = 16;
pub const Bytes = @Vector(width, u8);
pub const Mask = u16;
pub const Array = struct { count: usize, end: usize };

pub fn load(src: []const u8) Bytes {
    if (src.len >= width) return src[0..width].*;
    // Only the scanner's local lanes are padded. Spaces cannot create events.
    var last: [width]u8 = @splat(' ');
    @memcpy(last[0..src.len], src);
    return last;
}

pub fn mask(bits: @Vector(width, bool)) Mask {
    const lane_zero: @Vector(width, bool) = @bitCast(@as(Mask, 1));
    return if (lane_zero[0]) @bitCast(bits) else @bitReverse(@as(Mask, @bitCast(bits)));
}

pub fn eq(bytes: Bytes, c: u8) Mask {
    return mask(bytes == @as(Bytes, @splat(c)));
}

pub fn skipSpace(src: []const u8, start: usize) usize {
    var i = start;
    while (i < src.len) : (i += 1) switch (src[i]) {
        ' ', '\t', '\r', '\n' => {},
        else => break,
    };
    return i;
}

// A run of backslashes alternates escape initiators and escaped bytes.
// Subtraction propagates the run's starting parity through adjacent bits
// (simdjson json_escape_scanner.h, see README). Carry only one bit.
pub const Escapes = struct {
    carry: u1 = 0,

    pub fn escaped(self: *Escapes, slashes: Mask) Mask {
        const incoming: Mask = self.carry;
        const candidates = slashes & ~incoming;
        const odd: Mask = 0xaaaa;
        const alternating = (((candidates << 1) | odd) -% candidates) ^ odd;
        self.carry = @intCast((alternating & slashes) >> 15);
        return alternating ^ (slashes | incoming);
    }

    pub fn quotes(self: *Escapes, bytes: Bytes) Mask {
        return eq(bytes, '"') & ~self.escaped(eq(bytes, '\\'));
    }
};
