//! Property & fuzz tests for `driver/stop_scan.zig` (Stop continuation & StopFailure synthesis).
const std = @import("std");
const claude_p = @import("claude_p");

const stop_scan = claude_p.driver.watchdog.stop_scan;
const raw_fuzz = @import("../raw_fuzz.zig");
const testing = std.testing;

fn fuzzStopScan(_: void, input: []const u8) anyerror!void {
    if (input.len == 0) return;
    if (try stop_scan.isContinuationRecord(testing.allocator, input, "done", "hello")) {
        // Only a JSON object with a string `type` can continue a turn.
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, input, .{});
        defer parsed.deinit();
        try testing.expect(parsed.value.object.get("type").? == .string);
    }
    var sum = try stop_scan.synthesizeStopFailureSummary(testing.allocator, input);
    defer sum.deinit(testing.allocator);
    try testing.expect(sum.is_error);
    try testing.expect(sum.final_text.len > 0);
    try testing.expectEqual(@as(u32, 1), sum.num_turns);

    try testing.expect(stop_scan.finalTextMatchesStop(input, null));
    try testing.expect(stop_scan.finalTextMatchesStop(input, "  \t\r\n"));
    try testing.expect(stop_scan.finalTextMatchesStop(input, input));

    if (!stop_scan.finalTextMatchesStop(sum.final_text, "authoritative-stop")) {
        try stop_scan.preferStopText(testing.allocator, &sum, "authoritative-stop");
        try testing.expectEqualStrings("authoritative-stop", sum.final_text);
        try testing.expect(!sum.is_error);
    }
}

test "fuzz: stop_scan preserves continuation, StopFailure, and preferStopText invariants" {
    try raw_fuzz.run({}, fuzzStopScan, .{
        .corpus = &.{
            "{\"ok\":true}",
            "{\"type\":\"tool_use\"}",
            "{\"type\":\"user\",\"message\":{\"content\":\"hello\"}}",
            "{\"type\":\"system\",\"subtype\":\"stop_hook_summary\",\"preventedContinuation\":true}",
            "{\"type\":\"system\",\"subtype\":\"stop_hook_summary\",\"preventedContinuation\":false}",
            "{\"error\":\"overloaded\",\"session_id\":\"s\"}",
        },
    });
}

test "prop: isContinuationRecord classifies tool_use and stop_hook_summary deterministically" {
    try testing.expect(try stop_scan.isContinuationRecord(testing.allocator, "{\"type\":\"tool_use\"}", "done", "hi"));
    try testing.expect(try stop_scan.isContinuationRecord(
        testing.allocator,
        "{\"type\":\"system\",\"subtype\":\"stop_hook_summary\",\"preventedContinuation\":true}",
        "done",
        "hi",
    ));
    try testing.expect(!try stop_scan.isContinuationRecord(
        testing.allocator,
        "{\"type\":\"system\",\"subtype\":\"stop_hook_summary\",\"preventedContinuation\":false}",
        "done",
        "hi",
    ));
    try testing.expect(!try stop_scan.isContinuationRecord(
        testing.allocator,
        "{\"type\":\"user\",\"message\":{\"content\":\"hi\"}}",
        "done",
        "hi",
    ));
}
