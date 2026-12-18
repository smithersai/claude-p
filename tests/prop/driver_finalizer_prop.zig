//! Property & fuzz tests for `driver/finalizer.zig` (`FinalizerState` Stop resolution).
const std = @import("std");
const claude_p = @import("claude_p");

const finalizer = claude_p.driver.finalizer;
const raw_fuzz = @import("../raw_fuzz.zig");
const testing = std.testing;

fn fuzzRecordAndFallback(_: void, input: []const u8) anyerror!void {
    if (input.len == 0) return;
    var f: finalizer.FinalizerState = .{ .allocator = testing.allocator, .deadline_ns = 0 };
    defer f.deinit();
    const is_failure = (input[0] & 1) != 0;
    try f.recordStop(is_failure, input[1..]);
    var sum = f.resolveFinalSummary() catch |err| switch (err) {
        error.TranscriptUnavailable => return,
        else => return err,
    };
    defer sum.deinit(testing.allocator);
    if (is_failure) {
        try testing.expect(sum.is_error);
        try testing.expect(sum.final_text.len > 0);
    }
}

test "fuzz: FinalizerState recordStop + resolveFinalSummary preserves failure invariants" {
    try raw_fuzz.run({}, fuzzRecordAndFallback, .{
        .corpus = &.{
            "\x00{\"session_id\":\"s\",\"last_assistant_message\":\"ok\"}",
            "\x01{\"session_id\":\"s\",\"error\":\"overloaded\"}",
            "\x00{\"last_assistant_message\":\"   \"}",
            "\x00{\"transcript_path\":\"/tmp/../etc/passwd\",\"last_assistant_message\":\"safe\"}",
            "\x01not-json",
        },
    });
}

test "prop: FinalizerState ignores unsafe traversal transcript paths and resolves fallback" {
    const payloads = [_][]const u8{
        "{\"session_id\":\"s1\",\"transcript_path\":\"/tmp/../etc/passwd\",\"last_assistant_message\":\"hello\"}",
        "{\"session_id\":\"s2\",\"transcript_path\":\"relative.jsonl\",\"last_assistant_message\":\"world\"}",
    };
    for (payloads, [_][]const u8{ "hello", "world" }) |payload, expected| {
        var f: finalizer.FinalizerState = .{ .allocator = testing.allocator, .deadline_ns = 0 };
        defer f.deinit();
        try f.recordStop(false, payload);
        try testing.expect(f.transcript_path == null);
        var sum = try f.resolveFinalSummary();
        defer sum.deinit(testing.allocator);
        try testing.expect(!sum.is_error);
        try testing.expectEqualStrings(expected, sum.final_text);
    }
}
