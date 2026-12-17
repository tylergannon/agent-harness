//! Wave 1B: Linux fork/exec, closed fds 0..2, PDEATHSIG, waitid+SIGKILL teardown tests.
const agent = @import("agent");
comptime {
    _ = agent;
}
