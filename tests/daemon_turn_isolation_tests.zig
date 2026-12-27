//! Multi-turn accounting: a daemon turn streams and bills only its own transcript records.
//!
//! Every expectation comes from SPEC.md's daemon stdout contract, and every emitted frame
//! is compared with the exact records the simulated child appended for that turn.
const std = @import("std");
const claude_p = @import("claude_p");
const platform = @import("platform");
const driver = claude_p.driver;
const TurnTranscript = claude_p.daemon.turn.TurnTranscript;
const emitTurnResult = claude_p.daemon.turn.emitTurnResult;
const PendingStop = claude_p.daemon.turn.PendingStop;
const pumpTranscript = claude_p.daemon.turn.pumpTranscript;
const DaemonLoop = claude_p.daemon.runtime.DaemonLoop;
const testing = std.testing;

/// Append-only session transcript, as the interactive child writes it.
const Session = struct {
    tmp: testing.TmpDir,
    bytes: std.ArrayList(u8) = .empty,
    path: []u8 = &.{},

    fn init(self: *Session) !void {
        self.* = .{ .tmp = testing.tmpDir(.{}) };
        errdefer self.tmp.cleanup();
        try self.append("");
        self.path = try platform.realPathAlloc(self.tmp.dir, "t.jsonl", testing.allocator);
    }

    fn deinit(self: *Session) void {
        testing.allocator.free(self.path);
        self.bytes.deinit(testing.allocator);
        self.tmp.cleanup();
    }

    fn append(self: *Session, records: []const u8) !void {
        try self.bytes.appendSlice(testing.allocator, records);
        // Rewriting the grown contents in place keeps the inode, like an append.
        try self.tmp.dir.writeFile(platform.io(), .{ .sub_path = "t.jsonl", .data = self.bytes.items });
    }

    /// Replace the file with a new inode holding the same records.
    fn rotate(self: *Session) !void {
        try self.tmp.dir.writeFile(platform.io(), .{ .sub_path = "next.jsonl", .data = self.bytes.items });
        try self.tmp.dir.rename("next.jsonl", self.tmp.dir, "t.jsonl", platform.io());
    }

    fn transcript(self: *Session) !TurnTranscript {
        return .{ .initial_resume = false, .path = try testing.allocator.dupe(u8, self.path) };
    }
};

const Expected = struct { text: []const u8, turns: i64, input: i64, output: i64 };

/// Assert `out` is exactly `forwarded` followed by one successful result frame.
fn expectTurn(out: []const u8, forwarded: []const u8, want: Expected) !void {
    try testing.expect(std.mem.startsWith(u8, out, forwarded));
    const frame = out[forwarded.len..];
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame, "\n"));
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, frame, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("result", obj.get("type").?.string);
    try testing.expectEqualStrings(want.text, obj.get("result").?.string);
    try testing.expect(!obj.get("is_error").?.bool);
    try testing.expectEqual(want.turns, obj.get("num_turns").?.integer);
    const usage = obj.get("usage").?.object;
    try testing.expectEqual(want.input, usage.get("input_tokens").?.integer);
    try testing.expectEqual(want.output, usage.get("output_tokens").?.integer);
}

fn finishTurn(out: *std.Io.Writer.Allocating, tr: *TurnTranscript, prompt: []const u8, stop: []const u8) !void {
    out.clearRetainingCapacity();
    const now: i128 = @intCast(driver.monotonicNs());
    try emitTurnResult(testing.allocator, &out.writer, tr, prompt, stop, false, now, "s");
}

const user_retry =
    \\{"type":"user","message":{"content":"retry"}}
    \\
;
const stop_done =
    \\{"last_assistant_message":"done"}
;

/// One flushed assistant text record carrying its message's cumulative token usage.
inline fn answer(comptime id: []const u8, comptime text: []const u8, comptime in: u64, comptime out: u64) []const u8 {
    return std.fmt.comptimePrint("{{\"type\":\"assistant\",\"message\":{{\"id\":\"{s}\",\"content\":" ++
        "[{{\"type\":\"text\",\"text\":\"{s}\"}}],\"usage\":" ++
        "{{\"input_tokens\":{d},\"output_tokens\":{d}}}}}}}\n", .{ id, text, in, out });
}

test "daemon turn: resending an interrupted prompt never replays or bills the abandoned attempt" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    var tr = try session.transcript();
    defer tr.deinit(testing.allocator);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    // Attempt one is interrupted mid-answer; the user sends the same prompt again.
    try session.append(user_retry ++ answer("old", "abandoned", 900, 800));
    tr.begin(testing.allocator, true);
    tr.refresh(testing.allocator, "retry", true);
    try testing.expect(tr.start == null and tr.tailer == null);

    // The abandoned attempt may still flush records after the interrupt.
    try session.append(answer("late", "abandoned tail", 60, 70));
    tr.refresh(testing.allocator, "retry", true);
    try testing.expect(tr.start == null and tr.tailer == null);

    const boundary = session.bytes.items.len;
    const second = user_retry ++ answer("new", "done", 3, 5);
    try session.append(second);
    try finishTurn(&out, &tr, "retry", stop_done);
    try testing.expectEqual(@as(?u64, boundary), tr.start);
    try expectTurn(out.written(), second, .{ .text = "done", .turns = 1, .input = 3, .output = 5 });
}

test "daemon turn: consecutive turns with equal prompts and answers keep separate streams and usage" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    var tr = try session.transcript();
    defer tr.deinit(testing.allocator);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    // Turn one: a tool round trip whose first message is flushed as two chunks.
    tr.begin(testing.allocator, false);
    const live = user_retry ++ answer("a", "checking", 10, 1) ++
        \\{"type":"assistant","message":{"id":"a","content":[{"type":"tool_use"}],"usage":{"output_tokens":7}}}
        \\
    ;
    try session.append(live);
    tr.refresh(testing.allocator, "retry", true);
    try testing.expectEqual(@as(usize, 3), try pumpTranscript(&tr.tailer.?, &out.writer));
    try testing.expectEqualStrings(live, out.written());
    const tail =
        \\{"type":"user","message":{"content":[{"type":"tool_result","content":"42"}]}}
        \\
    ++ answer("b", "done", 20, 4);
    try session.append(tail);
    // Records already streamed live are not repeated, but they still count.
    try finishTurn(&out, &tr, "retry", stop_done);
    try expectTurn(out.written(), tail, .{ .text = "done", .turns = 2, .input = 30, .output = 11 });

    tr.begin(testing.allocator, false);
    const second = user_retry ++ answer("c", "done", 2, 1);
    try session.append(second);
    try finishTurn(&out, &tr, "retry", stop_done);
    try expectTurn(out.written(), second, .{ .text = "done", .turns = 1, .input = 2, .output = 1 });
}

test "daemon turn: a provisional Stop is judged only by complete records of its own turn" {
    const Status = driver.StopSummaryStatus;
    const allowed =
        \\{"type":"system","subtype":"stop_hook_summary","preventedContinuation":false}
        \\
    ;
    const blocked =
        \\{"type":"system","subtype":"stop_hook_summary","preventedContinuation":true}
        \\
    ;
    const tool_call =
        \\{"type":"assistant","message":{"id":"t","content":[{"type":"tool_use"}]}}
        \\
    ;
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    var tr = try session.transcript();
    defer tr.deinit(testing.allocator);

    // The previous turn ended with its own Stop summary.
    try session.append(user_retry ++ answer("p", "earlier", 1, 1) ++ allowed);
    tr.begin(testing.allocator, false);
    try session.append(user_retry ++ answer("d", "done", 1, 1));
    tr.refresh(testing.allocator, "retry", true);
    const payload = try testing.allocator.dupe(u8, stop_done);
    defer testing.allocator.free(payload);
    const before_rotation = tr.inode.?;
    const provisional: PendingStop = .{ .payload = payload, .deadline = 0 };

    // Rotation forces a rescan, which must not reach the previous turn's records.
    var stop = provisional;
    try session.rotate();
    tr.refresh(testing.allocator, "retry", true);
    try testing.expect(tr.inode.? != before_rotation);
    try testing.expectEqual(Status.none, try stop.status(testing.allocator, &tr, "retry"));

    // An unfamiliar inode needs a newly observed prompt, even for the same text.
    try testing.expect(tr.start == null);
    try session.append(user_retry ++ answer("r", "done", 1, 1));
    tr.refresh(testing.allocator, "retry", true);
    try testing.expect(tr.matched_prompt);
    tr.scan.begin(tr.size, false);
    try testing.expectEqual(Status.none, try stop.status(testing.allocator, &tr, "retry"));
    try testing.expect(!tr.scan.activity);

    // Only complete records count as activity. The summary decides the Stop.
    try session.append(tool_call[0..20]);
    tr.refresh(testing.allocator, "retry", true);
    try testing.expectEqual(Status.none, try stop.status(testing.allocator, &tr, "retry"));
    try testing.expect(!tr.scan.activity);
    try session.append(tool_call[20..]);
    tr.refresh(testing.allocator, "retry", true);
    try testing.expectEqual(Status.none, try stop.status(testing.allocator, &tr, "retry"));
    try testing.expect(tr.scan.activity);
    try session.append(blocked);
    tr.refresh(testing.allocator, "retry", true);
    try testing.expectEqual(Status.continued, try stop.status(testing.allocator, &tr, "retry"));

    // The Stop after that continuation is confirmed by this turn's own summary.
    stop = .{ .payload = payload, .deadline = 0 };
    tr.scan.begin(tr.size, false);
    try session.append(allowed);
    tr.refresh(testing.allocator, "retry", true);
    try testing.expectEqual(Status.confirmed, try stop.status(testing.allocator, &tr, "retry"));
}

test "daemon turn: StopFailure supersedes a provisional Stop and closes the interrupt window" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var shared: driver.SharedState = .{ .session = undefined, .debug = false };
    var loop: DaemonLoop = .{
        .allocator = testing.allocator,
        .stdout = &out.writer,
        .shared = &shared,
        .state = .busy,
        .injections = 1,
        .active_prompt = try testing.allocator.dupe(u8, "retry"),
        .interrupt_deadline_ns = std.math.maxInt(i64),
        .after_interrupt = true,
    };
    defer loop.deinit();
    const accepted =
        \\{"prompt":"retry"}
    ;
    const failure =
        \\{"error":"quota reached"}
    ;
    // A late Stop from the previous turn precedes this turn's acknowledgment.
    _ = try loop.handleHookEvent(.{ .event = .stop, .payload = stop_done });
    try testing.expect(loop.pending_stop.?.quarantined and loop.state == .busy);
    try testing.expectEqualStrings("", out.written());
    _ = try loop.handleHookEvent(.{ .event = .user_prompt_submit, .payload = accepted });
    try testing.expect(loop.prompt_acked and loop.pending_stop == null);
    _ = try loop.handleHookEvent(.{ .event = .stop, .payload = stop_done });
    try testing.expect(loop.pending_stop != null and loop.state == .busy);
    try testing.expectEqualStrings("", out.written());

    _ = try loop.handleHookEvent(.{ .event = .stop_failure, .payload = failure });
    try testing.expectEqual(claude_p.daemon.State.idle, loop.state);
    // Leftovers here would end the next turn with this turn's payload or an ESC timeout.
    try testing.expect(loop.pending_stop == null and loop.interrupt_deadline_ns == null);
    try testing.expect(!loop.after_interrupt);

    // Duplicate terminal hooks after the turn ended must not emit a second result.
    _ = try loop.handleHookEvent(.{ .event = .stop, .payload = stop_done });
    _ = try loop.handleHookEvent(.{ .event = .stop_failure, .payload = failure });
    try testing.expect(loop.pending_stop == null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "\n"));
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out.written(), .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expect(obj.get("is_error").?.bool);
    try testing.expectEqualStrings("stop_failure", obj.get("error").?.string);
    try testing.expectEqualStrings("quota reached", obj.get("result").?.string);
}
