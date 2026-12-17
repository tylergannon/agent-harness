//! Wave 2B: private session store, flock, statx/O_NOFOLLOW, dir fsync, torn-tail tests.
const agent = @import("agent");
comptime {
    _ = agent;
}
