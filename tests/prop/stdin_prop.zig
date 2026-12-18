//! Property & fuzz tests for `stdin.zig` (prompt composition and timeout budget invariants).
const std = @import("std");
const claude_p = @import("claude_p");

const stdin_mod = claude_p.stdin;
const raw_fuzz = @import("../raw_fuzz.zig");
const testing = std.testing;

fn fuzzComposePrompt(_: void, input: []const u8) anyerror!void {
    if (input.len == 0) return;
    const split = input.len / 2;
    const piped = input[0..split];
    const prompt = input[split..];
    const out = try stdin_mod.composePrompt(testing.allocator, piped, prompt);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.endsWith(u8, out, prompt));
    const trimmed = std.mem.trimEnd(u8, piped, "\r\n");
    if (trimmed.len == 0) {
        try testing.expectEqualStrings(prompt, out);
    } else {
        try testing.expect(std.mem.startsWith(u8, out, trimmed));
        try testing.expectEqualStrings("\n\n", out[trimmed.len .. trimmed.len + 2]);
        try testing.expectEqual(trimmed.len + 2 + prompt.len, out.len);
    }
}

test "fuzz: composePrompt preserves suffix and blank-line separator invariant" {
    try raw_fuzz.run({}, fuzzComposePrompt, .{
        .corpus = &.{ "\n\r\nhi", "diff\n\nsummarize", "a\nb\nc", "\r\n\r\n" },
    });
}

test "prop: remainingTimeoutMs is monotonic non-increasing, bounded, and >= 1" {
    const secs_list = [_]u32{ 0, 1, 10, 300, 3600, std.math.maxInt(u32) };
    for (secs_list) |secs| {
        const total = stdin_mod.timeoutMs(secs);
        var prev = total;
        const elapsed_list = [_]u64{
            0,
            1 * std.time.ns_per_ms,
            500 * std.time.ns_per_ms,
            1000 * std.time.ns_per_ms,
            500_000 * std.time.ns_per_ms,
            10_000_000_000 * std.time.ns_per_ms,
            std.math.maxInt(u64),
        };
        for (elapsed_list) |elapsed_ns| {
            const rem = stdin_mod.remainingTimeoutMs(total, elapsed_ns);
            try testing.expect(rem >= 1);
            try testing.expect(rem <= @max(total, @as(u64, 1)));
            try testing.expect(rem <= prev);
            prev = rem;
        }
    }
}
