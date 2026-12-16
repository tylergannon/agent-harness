//! Compile just capture for Result so all routes in the object are reachable from this one entry.
const r = @import("reader.zig");
const Result = @import("fixtures").types.Result;

export fn captureResult(call: *r.Call, input: *r.Cursor) bool {
    call.capture(Result, input) catch return false;
    return true;
}
