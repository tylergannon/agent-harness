//! In-process Linux POSIX process supervision (Wave 1B).
const builtin = @import("builtin");

pub const is_linux = builtin.os.tag == .linux;
pub const PlatformError = error{UnsupportedPlatform};
