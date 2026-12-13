//! Replay only the parts of captured and constructed envelopes relevant to answers.
const std = @import("std");
const t = std.testing;
const json = std.json;
const c = @import("common.zig");
const Text = c.Text;
const Codec = @import("agent_harness").Codec;
const Probe = struct { ok: bool };
const Count = struct { n: u64 };

fn fixture(comptime name: Text) Text {
    return @embedFile("../testdata/providers/" ++ name);
}

// Fixture helper. Return the original value span, even for null and nested
// objects. Only materialize envelope keys. Reject competing answers.
fn member(bytes: Text, key: Text) !?Text {
    var s = json.Scanner.initCompleteInput(t.allocator, bytes);
    defer s.deinit();
    try t.expect(try s.next() == .object_begin);
    var found: ?Text = null;
    while (try s.peekNextTokenType() != .object_end) {
        const name = (try s.nextAlloc(t.allocator, .alloc_always)).allocated_string;
        defer t.allocator.free(name);
        _ = try s.peekNextTokenType();
        const start = s.cursor;
        try s.skipValue();
        if (std.mem.eql(u8, key, name)) {
            if (found != null) return error.AmbiguousAnswer;
            found = bytes[start..s.cursor];
        }
    }
    _ = try s.next();
    try t.expect(try s.next() == .end_of_document);
    return found;
}

test "CLI file and app-server nested schema, final answer unescaped once" {
    try c.schema(Probe,
        \\{"type":"object","properties":{"ok":{"type":"boolean"}},"required":["ok"],"additionalProperties":false}
    );
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var w: json.Stringify = .{ .writer = &out.writer };
    try w.beginObject();
    try w.objectField("outputSchema");
    try Codec(Count).writeSchema(&w);
    try w.endObject();
    try c.compare(
        \\{"outputSchema":{"type":"object","properties":{"n":{"type":"integer"}},"required":["n"],"additionalProperties":false}}
    , out.written());
    inline for (.{ Probe, Count }, .{ "codex.jsonl", "app-server.jsonl" }) |T, name| {
        var lines = std.mem.tokenizeScalar(u8, fixture(name), '\n');
        for (0..2) |i| {
            const frame = lines.next().?;
            const item = if (T == Probe) (try member(frame, "item")).? else frame;
            const text = try Codec(Text).decode(t.allocator, t.allocator, (try member(item, "text")).?);
            defer t.allocator.free(text);
            if (i == 0) {
                const v = try Codec(T).decode(t.allocator, t.allocator, text);
                try t.expect(if (T == Probe) v.ok else v.n == 1);
            } else try c.reject(T, text, if (T == Probe) error.MissingField else error.WrongType);
        }
    }
}

fn completion(frame: Text) !?Text {
    const body = (try member(frame, "structured_output")).?;
    const state = (try member(body, "state")).?;
    if (std.mem.eql(u8, state, "\"waiting\"") and try member(body, "message") != null) return null;
    try t.expectEqualStrings("\"completed\"", state);
    return (try member(body, "value")) orelse error.MissingValue;
}

test "Claude wrapper definition and exact completion bytes" {
    const wrapper = fixture("claude-wrapper.json");
    const defs = (try member(wrapper, "$defs")).?;
    try c.schema(Text, (try member(defs, "__gimbal_completion_value")).?);
    const fields = (try member(wrapper, "properties")).?;
    try c.compare("{\"$ref\":\"#/$defs/__gimbal_completion_value\"}", (try member(fields, "value")).?);
    var lines = std.mem.tokenizeScalar(u8, fixture("claude.jsonl"), '\n');
    try c.roundTrip(Probe, (try completion(lines.next().?)).?, "{\"ok\":true}");
    try t.expect(try completion(lines.next().?) == null);
    try t.expectError(error.MissingValue, completion(lines.next().?));
    const explicit = (try completion(lines.next().?)).?;
    try c.reject(Probe, explicit, error.WrongType);
    try c.roundTrip(?Probe, explicit, "null");
    try c.reject(struct { a: u32 }, (try completion(lines.next().?)).?, error.DuplicateField);
    try c.roundTrip(Count, (try completion(lines.next().?)).?, "{\"n\":18446744073709551615}");
    try t.expectError(error.AmbiguousAnswer, member("{\"value\":1,\"\\u0076alue\":2}", "value"));
}

fn agy(frame: Text) !Text {
    const result = (try member(frame, "result")).?;
    try t.expectEqualStrings("\"SUCCESS\"", (try member(result, "status")).?);
    const value = (try member(result, "structured_output")) orelse return error.MissingOutput;
    if (std.mem.eql(u8, value, "null")) return error.MissingOutput;
    return value;
}

test "Antigravity tolerates added envelope fields and preserves nested numbers" {
    var lines = std.mem.tokenizeScalar(u8, fixture("agy.jsonl"), '\n');
    const Fact = struct { fact: Text };
    try c.roundTrip(Fact, try agy(lines.next().?), "{\"fact\":\"x\"}");
    for (0..2) |_| try t.expectError(error.MissingOutput, agy(lines.next().?));
    try c.roundTrip(Fact, try agy(lines.next().?), "{\"fact\":\"x\"}");
    try c.reject(Fact, try agy(lines.next().?), error.UnknownField);
    const raw = try agy(lines.next().?);
    try t.expectEqualStrings("{\"n\":1.2300e+02}", raw);
    try t.expectEqual(@as(f32, 123), (try Codec(struct { n: f32 }).decode(t.allocator, t.allocator, raw)).n);
}

fn bracketed(text: Text) Text {
    const start = std.mem.findAny(u8, text, "[{") orelse return text;
    const end = std.mem.findLastAny(u8, text, "]}") orelse return text;
    return if (start <= end) text[start .. end + 1] else text;
}

test "Pi prompt rendering and final assistant text" {
    const Prompt = struct {
        ok: bool,
        pub const json_schema = .{ .description = "Say \"yes\" & finish" };
    };
    const prompt = fixture("pi-prompt.txt");
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var w: json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    try Codec(Prompt).writeSchema(&w);
    try t.expect(std.mem.find(u8, out.written(), "\n  \"") != null);
    try c.compare(bracketed(prompt), out.written());
    const fenced = fixture("pi-answer.txt");
    try c.reject(Prompt, fenced, error.SyntaxError);
    for ([_]Text{ fenced, "Here it is: {\"ok\":true}." }) |text|
        try c.roundTrip(Prompt, bracketed(text), "{\"ok\":true}");
    try c.reject(Prompt, bracketed("first {} then {}"), error.SyntaxError);
}
