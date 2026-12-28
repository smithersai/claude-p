//! Property & fuzz tests for `driver/session.zig` (`SessionRunner` hook/summary transitions).
const std = @import("std");
const claude_p = @import("claude_p");

const driver = claude_p.driver;
const hook = claude_p.hook;
const session_mod = driver.session;
const raw_fuzz = @import("../raw_fuzz.zig");
const testing = std.testing;

fn fuzzSessionHandleEvent(_: void, input: []const u8) anyerror!void {
    if (input.len == 0) return;
    var shared: driver.SharedState = .{ .session = undefined, .debug = false };
    defer shared.deinitBuffers();
    var runner = session_mod.SessionRunner.init(.{
        .allocator = testing.allocator,
        .opts = .{ .prompt = "hello world" },
        .shared = &shared,
    });
    defer runner.deinit();
    runner.state = .awaiting_stop;
    runner.prompt_injections = 1;

    const ev_kind: hook.HookEvent = switch (input[0] % 5) {
        0 => .user_prompt_submit,
        1 => .stop,
        2 => .stop_failure,
        3 => .permission_request,
        else => .unknown,
    };
    const payload = input[1..];
    const res = runner.handleHookEvent(.{ .event = ev_kind, .payload = payload });
    if (ev_kind == .permission_request) {
        try testing.expectError(error.PermissionPromptBlocked, res);
        return;
    }
    try res;
    if (ev_kind == .user_prompt_submit) try testing.expect(runner.prompt_accepted);
    if (ev_kind == .stop) {
        try testing.expect(runner.prompt_accepted);
        try testing.expect(runner.fin.stop_payload_owned != null);
        try testing.expect(!runner.fin.stop_failed);
    }
    if (ev_kind == .unknown) {
        try testing.expect(runner.state == .awaiting_stop);
        try testing.expect(runner.fin.stop_payload_owned == null);
    }
    if (ev_kind == .stop_failure) {
        try testing.expect(runner.fin.stop_payload_owned != null);
        try testing.expect(runner.fin.stop_failed);
    }
}

test "fuzz: SessionRunner.handleHookEvent enforces state transitions without leaks" {
    try raw_fuzz.run({}, fuzzSessionHandleEvent, .{
        .corpus = &.{
            "\x00{\"prompt\":\"hello world\"}",
            "\x00{\"prompt\":\"truncated\"}",
            "\x01{\"last_assistant_message\":\"done\"}",
            "\x02{\"error\":\"overloaded\"}",
            "\x03{\"tool_name\":\"Bash\"}",
            "\x04{\"ok\":true}",
            "\x01not-json",
        },
    });
}
