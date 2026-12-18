//! Property & fuzz tests for `driver/spawn.zig` (shell quoting round-trip and child env stripping).
const std = @import("std");
const claude_p = @import("claude_p");

const spawn_mod = claude_p.driver.env.spawn;
const raw_fuzz = @import("../raw_fuzz.zig");
const testing = std.testing;

fn unquoteSinglePosix(allocator: std.mem.Allocator, quoted: []const u8) ![]u8 {
    try testing.expect(quoted.len >= 2 and quoted[0] == '\'' and quoted[quoted.len - 1] == '\'');
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 1;
    const end = quoted.len - 1;
    while (i < end) {
        if (quoted[i] == '\'') {
            try testing.expect(i + 3 <= end and std.mem.eql(u8, quoted[i .. i + 4], "'\\''"));
            try out.append(allocator, '\'');
            i += 4;
        } else {
            try out.append(allocator, quoted[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

fn referenceShouldStrip(name: []const u8) bool {
    const exact = [_][]const u8{
        "CLAUDECODE",
        "AI_AGENT",
        "CLAUDE_CODE_ENTRYPOINT",
        "CLAUDE_CODE_SSE_PORT",
        "CLAUDE_CODE_CHILD_SESSION",
        "CLAUDE_CODE_SESSION_ID",
    };
    for (exact) |e| if (std.mem.eql(u8, name, e)) return true;
    return std.mem.startsWith(u8, name, "CLAUDE_CODE_SESSION_") or
        std.mem.startsWith(u8, name, "CLAUDE_CODE_PARENT_") or
        std.mem.startsWith(u8, name, "CLAUDE_CODE_SUBAGENT_");
}

fn fuzzShellQuoteAndStrip(_: void, input: []const u8) anyerror!void {
    if (input.len == 0) return;
    const quoted = try spawn_mod.shellQuoteArgv(testing.allocator, &.{input});
    defer testing.allocator.free(quoted);
    const decoded = try unquoteSinglePosix(testing.allocator, quoted);
    defer testing.allocator.free(decoded);
    try testing.expectEqualStrings(input, decoded);
    try testing.expectEqual(referenceShouldStrip(input), spawn_mod.shouldStripChildEnv(input));
}

test "fuzz: spawn.shellQuoteArgv round-trips and shouldStripChildEnv matches oracle" {
    try raw_fuzz.run({}, fuzzShellQuoteAndStrip, .{
        .corpus = &.{
            "it's a 'test'!",
            "''''",
            "CLAUDECODE",
            "CLAUDE_CODE_SESSION_1",
            "CLAUDE_CODE_PARENT_PID",
            "CLAUDE_CODE_SUBAGENT_ID",
            "CLAUDE_CODE_OAUTH_TOKEN",
            "ANTHROPIC_API_KEY",
        },
    });
}
