//! Property & fuzz tests for `driver/diag.zig` (bounded UTF-8-safe failure screen rendering
//! and privacy-safe hook trace formatting).
const std = @import("std");
const claude_p = @import("claude_p");

const diag = claude_p.driver.runtime.diag;
const raw_fuzz = @import("../raw_fuzz.zig");
const repeat = @import("repeat").bytes;
const testing = std.testing;

fn fuzzFailureScreen(_: void, input: []const u8) anyerror!void {
    if (input.len == 0) return;
    var out: [diag.failure_screen_max_bytes]u8 = undefined;
    const screen = diag.formatFailureScreen(&out, input);
    try testing.expect(screen.len <= diag.failure_screen_max_bytes);
    try testing.expect(std.mem.count(u8, screen, "\n") < diag.failure_screen_max_lines);
    for (screen) |b| {
        if (b != '\n') try testing.expect(b >= 0x20 and b != 0x7f);
    }
    if (std.unicode.utf8ValidateSlice(input)) {
        try testing.expect(std.unicode.utf8ValidateSlice(screen));
    }
    var out2: [diag.failure_screen_max_bytes]u8 = undefined;
    const screen2 = diag.formatFailureScreen(&out2, screen);
    try testing.expectEqualStrings(screen, screen2);

    var trace_buf: [128]u8 = undefined;
    const trace = diag.formatHookTrace(&trace_buf, .stop, input.len);
    try testing.expect(std.mem.indexOf(u8, trace, "stop") != null);
    var len_buf: [32]u8 = undefined;
    const len_str = try std.fmt.bufPrint(&len_buf, "{d}", .{input.len});
    try testing.expect(std.mem.indexOf(u8, trace, len_str) != null);
}

test "fuzz: formatFailureScreen bounds, UTF-8 safety, idempotence, and hook trace privacy" {
    try raw_fuzz.run({}, fuzzFailureScreen, .{
        .corpus = &.{
            "\x1b[31merr\x1b[0m\r\n",
            repeat("a\n", 30),
            repeat("é", 600),
            "SECRET_TOKEN_XYZ_9876543210",
            "\x1b]0;window title\x07line1\r\n\r\nline2\n",
        },
    });
}
