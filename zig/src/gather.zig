//! Project one request onto the ordered events following it. A later wait
//! can rebuild this view even if another reader already took the mail.
const std = @import("std");
const Board = @import("agent").Board;
const eql = std.mem.eql;

pub const Row = struct {
    peer: []const u8,
    state: enum { pending, answered, failed, ended_without_reply, left, blocked, paused, idle, timed_out } = .pending,
    seq: ?u64 = null,
    unlinked: ?u64 = null,
    text: ?[]const u8 = null,
};

pub const Report = struct {
    pub const json_schema = .{ .require_nullable_fields = false };
    board: []const u8,
    parent: u64,
    kind: Board.MessageKind,
    also: ?[]const u8 = null,
    harness_recipients: ?usize = null,
    answered: usize,
    replies: []const Row,
    continuation: ?[]const u8 = null,
    help: ?[]const u8 = null,
};

pub fn project(name: []const u8, request: Board.BoardRecord, kind: Board.MessageKind, records: []const Board.BoardRecord) Row {
    const parent = request.seq;
    var row: Row = .{ .peer = name };
    var run: ?[]const u8 = null;
    for (records) |record| {
        if (record.seq <= parent) continue;
        if (record.body == .message and eql(u8, record.from, Board.runner_name)) {
            const msg = record.body.message;
            if (msg.reply_to == parent and eql(u8, msg.blocked_peer orelse "", name)) {
                row.state = .blocked;
                row.text = msg.text;
            }
        }
        if (record.body == .closed) {
            if (row.state == .pending) row.state = .left;
            break;
        }
        if (!eql(u8, name, record.from)) continue;
        switch (record.body) {
            .message => |msg| {
                if (msg.kind != kind) continue;
                if (msg.reply_to == parent and (msg.share == true or Board.addressedTo(record, request.from))) return .{ .peer = name, .state = .answered, .seq = record.seq, .text = msg.text };
                if (msg.reply_to == null) row.unlinked = record.seq;
            },
            .turn_started => |start| {
                // An older turn ending while this brief is queued says
                // nothing about whether the peer will answer the brief.
                if (std.mem.indexOfScalar(u64, start.offered orelse &.{}, parent) != null or
                    std.mem.indexOfScalar(u64, start.stubbed orelse &.{}, parent) != null)
                {
                    run = start.run_id;
                    row.state = .pending;
                    row.text = null;
                }
            },
            .turn_finished => |finish| if (run) |id| {
                if (eql(u8, id, finish.run_id)) {
                    row.state = if (finish.outcome == .completed) .ended_without_reply else .failed;
                    row.text = finish.diagnostic;
                    run = null;
                }
            },
            .left => {
                if (row.state == .pending) row.state = .left;
                break;
            },
            else => {},
        }
    }
    return row;
}

test "only the receiving turn and the first linked reply of the requested kind count" {
    const testing = std.testing;
    const request: Board.BoardRecord = .{ .seq = 3, .ts_ms = 0, .from = "lead", .body = .{ .message = .{ .text = "Review" } } };
    const log = [_]Board.BoardRecord{
        .{ .seq = 4, .ts_ms = 0, .from = "peer", .body = .{ .turn_finished = .{ .run_id = "old", .outcome = .completed } } },
        .{ .seq = 5, .ts_ms = 0, .from = "peer", .body = .{ .turn_started = .{ .run_id = "new", .offered = &.{3} } } },
        .{ .seq = 6, .ts_ms = 0, .from = "peer", .body = .{ .message = .{ .kind = .done, .reply_to = 3, .text = "Done" } } },
        .{ .seq = 7, .ts_ms = 0, .from = "peer", .body = .{ .message = .{ .kind = .review, .text = "Maybe" } } },
        .{ .seq = 8, .ts_ms = 0, .from = "peer", .body = .{ .message = .{ .kind = .review, .to = "other", .reply_to = 3, .text = "Private reply" } } },
        .{ .seq = 9, .ts_ms = 0, .from = "peer", .body = .{ .turn_finished = .{ .run_id = "new", .outcome = .completed } } },
        .{ .seq = 10, .ts_ms = 0, .from = "peer", .body = .{ .message = .{ .kind = .review, .share = true, .reply_to = 3, .text = "Evidence" } } },
        .{ .seq = 11, .ts_ms = 0, .from = "peer", .body = .{ .message = .{ .kind = .review, .to = "lead", .reply_to = 3, .text = "Again" } } },
    };
    const pending = project("peer", request, .review, log[0..5]);
    try testing.expect(pending.state == .pending);
    try testing.expectEqual(7, pending.unlinked.?);
    try testing.expect(project("peer", request, .review, log[0..6]).state == .ended_without_reply);
    try testing.expectEqual(10, project("peer", request, .review, &log).seq.?);
    try testing.expect(project("other", request, .review, &log).state == .pending);
}
