//! End-to-end shell-fixture tests for the persistent multi-turn daemon.
const std = @import("std");
const claude_p = @import("claude_p");
const driver_mod = claude_p.driver;
const hook_mod = claude_p.hook;
const daemon = claude_p.daemon;
const Options = daemon.Options;
const TurnTranscript = daemon.turn.TurnTranscript;
const emitTurnResult = daemon.turn.emitTurnResult;
const pumpTranscript = daemon.turn.pumpTranscript;
const writeFailureExit = daemon.protocol.writeFailureExit;
const max_queued_prompts = daemon.protocol.max_queued_prompts;
const requestInterrupt = daemon.requestInterrupt;
const runWithIo = daemon.runWithIo;
const testing = std.testing;

fn monotonicNs() i64 {
    return @intCast(driver_mod.monotonicNs());
}

const fixture_relay =
    "stty raw -echo\n" ++
    "[ \"$1\" = --settings ]\n" ++
    "relay=$(python3 -c 'import json,shlex,sys; " ++
    "print(shlex.split(json.loads(sys.argv[1])[\"hooks\"][\"Stop\"][0][\"hooks\"][0][\"command\"])[0])' \"$2\")\n";

test "daemon reports spontaneous child exit before readiness, while idle, and during a turn" {
    const ready = fixture_relay ++
        \\printf '{"session_id":"fixture"}\n' | "$relay" SessionStart
        \\
    ;
    const busy = ready ++
        \\# Consume the bracketed paste markers, four prompt bytes, and Enter.
        \\dd bs=1 count=17 of=/dev/null 2>/dev/null
        \\printf '{"prompt":"test"}' | "$relay" UserPromptSubmit
        \\
    ;
    const cases = [_]struct { script: []const u8, input: []const u8 = "", ready: bool = true, stopped: bool = false }{
        .{ .script = "exit 7\n", .ready = false },
        .{ .script = ready ++ "exit 0\n" },
        .{ .script = busy, .input = "{\"type\":\"user\",\"content\":\"test\"}\n" },
        .{ .script = busy ++
            \\# Finish delivering Stop after the PTY owner exits.
            \\trap '' HUP
            \\(sleep 0.05; printf '{"last_assistant_message":"done"}\n' | "$relay" Stop) </dev/null >/dev/null 2>&1 &
            \\
        , .input = "{\"type\":\"user\",\"content\":\"test\"}\n", .stopped = true },
    };
    for (cases) |case| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        {
            const script = try tmp.dir.createFile(platform.io(), "child", .{ .permissions = .fromMode(0o700) });
            defer script.close(platform.io());
            try script.writeStreamingAll(platform.io(), "#!/bin/sh\nset -eu\n");
            try script.writeStreamingAll(platform.io(), case.script);
        }
        const path = try platform.realPathAlloc(tmp.dir, "child", testing.allocator);
        defer testing.allocator.free(path);
        const pipe = try platform.pipe();
        defer platform.close(pipe[0]);
        // Keep stdin live past the child exit. Bound the fixture even if an
        // idle daemon regresses to waiting indefinitely for the next frame.
        var finished = std.atomic.Value(bool).init(false);
        const closer = try std.Thread.spawn(.{}, struct {
            fn close(fd: std.posix.fd_t, done: *std.atomic.Value(bool)) void {
                defer platform.close(fd);
                for (0..500) |_| {
                    if (done.load(.seq_cst)) break;
                    platform.sleep(10 * std.time.ns_per_ms);
                }
            }
        }.close, .{ pipe[1], &finished });
        defer {
            finished.store(true, .seq_cst);
            closer.join();
        }
        if (case.input.len > 0) try (std.Io.File{ .handle = pipe[1], .flags = .{ .nonblocking = false } }).writeStreamingAll(platform.io(), case.input);
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        const code = try runWithIo(testing.allocator, .{
            .claude_path = path,
            .session_start_timeout_ms = 3000,
            .idle_progress_timeout_ms = 3000,
        }, pipe[0], &out.writer);
        try testing.expectEqual(@as(u8, 2), code);
        var lines = std.mem.tokenizeScalar(u8, out.written(), '\n');
        if (case.ready) try testing.expect(std.mem.indexOf(u8, lines.next() orelse return error.MissingInit, "\"subtype\":\"init\"") != null);
        if (case.stopped) try testing.expect(std.mem.indexOf(u8, lines.next() orelse return error.MissingStop, "\"result\":\"done\"") != null);
        try testing.expect(std.mem.indexOf(u8, lines.next() orelse return error.MissingExit, "\"error\":\"child_exited\"") != null);
        try testing.expect(lines.next() == null);
    }
}

const fixture_input = "{\"type\":\"user\",\"content\":\"test\"}\n";
const fixture_ready = fixture_relay ++
    \\file="$PWD/transcript"
    \\: > "$file"
    \\printf '{"session_id":"first","transcript_path":"%s"}' "$file" | "$relay" SessionStart
    \\dd bs=1 count=17 of=/dev/null 2>/dev/null
    \\printf '{"prompt":"test"}' | "$relay" UserPromptSubmit
    \\
;

fn fixtureRun(script: []const u8, input: []const u8, writer: *std.Io.Writer) !u8 {
    return fixtureRunWithOptions(script, input, writer, .{});
}

fn fixtureRunWithOptions(script: []const u8, input: []const u8, writer: *std.Io.Writer, options: Options) !u8 {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const exe = try tmp.dir.createFile(platform.io(), "child", .{ .permissions = .fromMode(0o700) });
        defer exe.close(platform.io());
        try exe.writeStreamingAll(platform.io(), "#!/bin/sh\nset -eu\n");
        try exe.writeStreamingAll(platform.io(), script);
    }
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "stdin", .data = input });
    const stdin = try tmp.dir.openFile(platform.io(), "stdin", .{});
    defer stdin.close(platform.io());
    const exe = try platform.realPathAlloc(tmp.dir, "child", testing.allocator);
    defer testing.allocator.free(exe);
    var opts = options;
    opts.claude_path = exe;
    opts.cwd = std.fs.path.dirname(exe);
    opts.session_start_timeout_ms = 10_000;
    opts.idle_progress_timeout_ms = 10_000;
    return runWithIo(testing.allocator, opts, stdin.handle, writer);
}

test "daemon responds to ping within 500 ms and cancels a 64 KiB paste before Enter" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // The child doubles as the hub. A FIFO lets it send the control frames
    // immediately after observing that the daemon has begun the paste.
    const script = try tmp.dir.createFile(platform.io(), "child", .{ .permissions = .fromMode(0o700) });
    {
        defer script.close(platform.io());
        try script.writeStreamingAll(platform.io(), "#!/bin/sh\nset -eu\n" ++ fixture_relay ++
            \\exec 3>frames
            \\printf '{"session_id":"fixture"}' | "$relay" SessionStart
            \\exec python3 -c '
            \\import json, os, time
            \\with os.fdopen(3, "wb", buffering=0) as hub:
            \\    hub.write(json.dumps({"type":"user","content":"x"*65536}).encode() + b"\n")
            \\    first = os.read(0, 512)
            \\    assert first.startswith(b"\x1b[200~")
            \\    with open("sent_ms", "w") as stamp: stamp.write(str(time.time_ns() // 1000000))
            \\    hub.write(b"{\"type\":\"ping\"}\n{\"type\":\"interrupt\"}\n")
            \\    data = first
            \\    while b"\x15" not in data and b"\r" not in data: data += os.read(0, 1024)
            \\    assert data.endswith(b"\x1b[201~\x15") and b"\r" not in data
            \\    open("cancelled", "w").close(platform.io())'
        );
    }
    const exe = try platform.realPathAlloc(tmp.dir, "child", testing.allocator);
    defer testing.allocator.free(exe);
    const cwd = std.fs.path.dirname(exe).?;
    const fifo = try std.fs.path.joinZ(testing.allocator, &.{ cwd, "frames" });
    defer testing.allocator.free(fifo);
    const c = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: c_uint) c_int;
    };
    try testing.expectEqual(0, c.mkfifo(fifo, 0o600));
    // Keep the hub side open through child exit on both Darwin and Linux.
    const input = try std.posix.openatZ(std.c.AT.FDCWD, fifo, .{ .ACCMODE = .RDWR, .NONBLOCK = true, .CLOEXEC = true }, 0);
    defer platform.close(input);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const code = try runWithIo(testing.allocator, .{
        .claude_path = exe,
        .cwd = cwd,
        .session_start_timeout_ms = 3000,
        .idle_progress_timeout_ms = 3000,
    }, input, &out.writer);
    try testing.expectEqual(2, code);
    try tmp.dir.access(platform.io(), "cancelled", .{});
    const sent = try tmp.dir.readFileAlloc(platform.io(), "sent_ms", testing.allocator, .limited(32));
    defer testing.allocator.free(sent);
    var lines = std.mem.tokenizeScalar(u8, out.written(), '\n');
    _ = lines.next() orelse return error.MissingInit;
    const pong = try std.json.parseFromSlice(std.json.Value, testing.allocator, lines.next() orelse return error.MissingPong, .{});
    defer pong.deinit();
    try testing.expectEqualStrings("pong", pong.value.object.get("type").?.string);
    const latency = pong.value.object.get("ts").?.integer - try std.fmt.parseInt(i64, sent, 10);
    try testing.expect(latency >= 0 and latency < 500);
    try testing.expect(std.mem.indexOf(u8, lines.next() orelse return error.MissingInterrupt, "\"error\":\"interrupted\"") != null);
    try testing.expect(std.mem.indexOf(u8, lines.next() orelse return error.MissingExit, "\"error\":\"child_exited\"") != null);
}

test "daemon reports a textless final message as success and a pending tool call as unavailable" {
    const call = fixture_ready ++
        \\printf '%s\n' '{"type":"assistant","message":{"id":"m1","content":[{"type":"tool_use"}],"usage":{"output_tokens":7}}}' >> "$file"
        \\
    ;
    const end =
        \\printf '%s\n' '{"type":"assistant","message":{"id":"m2","content":[],"usage":{"output_tokens":2}}}' >> "$file"
        \\
    ;
    const stop =
        \\printf '{}' | "$relay" Stop
        \\exec sleep 20
        \\
    ;
    const same_message =
        \\printf '%s\n' '{"type":"assistant","message":{"id":"m1","content":"draft"}}' >> "$file"
        \\
    ;
    const unavailable = "\"error\":\"result_unavailable\"";
    const expected = [_][]const u8{ "\"subtype\":\"success\"", unavailable, unavailable };
    const scripts = [_][]const u8{ call ++ end ++ stop, call ++ stop, call ++ same_message ++ stop };
    for (scripts, expected, [_][]const u8{ "9", "0", "0" }) |script, status, tokens| {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try testing.expectEqual(0, try fixtureRun(script, fixture_input, &out.writer));
        const at = std.mem.indexOf(u8, out.written(), "{\"type\":\"result\"") orelse return error.MissingResult;
        const frame = out.written()[at..];
        try testing.expect(std.mem.indexOf(u8, frame, status) != null);
        try testing.expect(std.mem.indexOf(u8, frame, "\"result\":\"\"") != null);
        try testing.expect(std.mem.indexOf(u8, frame, "\"session_id\":\"first\"") != null);
        const usage = std.mem.indexOf(u8, frame, "\"output_tokens\":") orelse return error.MissingUsage;
        try testing.expect(std.mem.startsWith(u8, frame[usage + "\"output_tokens\":".len ..], tokens));
    }
}

test "daemon startup EOF and invalid frames complete without waiting for SessionStart" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqual(0, try fixtureRun("exec sleep 20", "\n\r\n   \t\r\n", &out.writer));
    try testing.expectEqualStrings("", out.written());
    try testing.expectEqual(0, try fixtureRun("exec sleep 20", "{", &out.writer));
    try testing.expectEqualStrings("{\"type\":\"error\",\"error\":\"invalid_json\"}\n", out.written());
}

test "daemon missing claude emits one session error with exit 2" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqual(2, try runWithIo(testing.allocator, .{ .claude_path = "/nonexistent/claude-p/claude" }, -1, &out.writer));
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out.written(), .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("result", parsed.value.object.get("type").?.string);
    try testing.expectEqualStrings("error", parsed.value.object.get("subtype").?.string);
    try testing.expectEqualStrings("claude_not_found", parsed.value.object.get("error").?.string);
}

test "daemon sends ESC for permission and ignores abandoned Stop before next acknowledgment" {
    const script = fixture_ready ++
        \\printf '{"tool_name":"Bash"}' | "$relay" PermissionRequest
        \\[ "$(dd bs=1 count=1 2>/dev/null | od -An -tu1 | tr -d ' ')" = 27 ]
        \\# Ctrl-U, paste markers, four prompt bytes, Enter.
        \\dd bs=1 count=18 of=/dev/null 2>/dev/null
        \\printf '%s\n' '{"type":"assistant","message":{"content":"abandoned record"}}' >> "$file"
        \\printf '{"last_assistant_message":"abandoned"}' | "$relay" Stop
        \\sleep 0.25
        \\printf '{"session_id":"second"}' | "$relay" SessionStart
        \\printf '{"prompt":"next"}' | "$relay" UserPromptSubmit
        \\printf '{"last_assistant_message":"accepted"}' | "$relay" Stop
        \\exec sleep 5
    ;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqual(0, try fixtureRun(script, fixture_input ++ "{\"type\":\"user\",\"content\":\"next\"}\n", &out.writer));
    var lines = std.mem.tokenizeScalar(u8, out.written(), '\n');
    _ = lines.next().?;
    const denied = try std.json.parseFromSlice(std.json.Value, testing.allocator, lines.next().?, .{});
    defer denied.deinit();
    const obj = denied.value.object;
    try testing.expectEqualStrings("result", obj.get("type").?.string);
    try testing.expectEqualStrings("error_during_execution", obj.get("subtype").?.string);
    try testing.expectEqualStrings("permission_prompt_blocked", obj.get("error").?.string);
    try testing.expectEqualStrings("Bash", obj.get("message").?.string);
    const next = try std.json.parseFromSlice(std.json.Value, testing.allocator, lines.next().?, .{});
    defer next.deinit();
    try testing.expectEqualStrings("accepted", next.value.object.get("result").?.string);
    try testing.expectEqualStrings("second", next.value.object.get("session_id").?.string);
    try testing.expect(lines.next() == null);
}

test "daemon waits for configured PermissionRequest and slow blocking Stop hooks" {
    const script = fixture_ready ++
        \\printf '{}' | "$relay" PermissionRequest
        \\printf '{"last_assistant_message":"draft"}' | "$relay" Stop
        \\sleep 0.5
        \\printf '%s\n' '{"type":"system","subtype":"stop_hook_summary","preventedContinuation":true}' >> "$file"
        \\sleep 1.65
        \\printf '%s\n' '{"type":"assistant","message":{"content":[{"type":"text","text":"final"}],"usage":{"output_tokens":3}}}' >> "$file"
        \\printf '{"last_assistant_message":"final"}' | "$relay" Stop
        \\sleep 0.05
        \\printf '%s\n' '{"type":"system","subtype":"stop_hook_summary"}' >> "$file"
        \\# A daemon still waiting on the fallback would consume this later failure.
        \\sleep 0.7
        \\printf '{"error":"late failure"}' | "$relay" StopFailure
        \\exec sleep 5
    ;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqual(0, try fixtureRunWithOptions(script, fixture_input, &out.writer, .{ .extra_hooks = &.{
        .{ .event = "Stop", .command = "sleep 0.5" }, .{ .event = "PermissionRequest", .command = "true" },
    } }));
    try testing.expectEqual(1, std.mem.count(u8, out.written(), "\"type\":\"result\""));
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"result\":\"final\"") != null);
}

test "daemon assistant continuation supersedes provisional Stop past the confirmation deadline" {
    const script = fixture_ready ++
        \\printf '{"last_assistant_message":"provisional"}' | "$relay" Stop
        \\sleep 0.04
        \\printf '%s\n' '{"type":"assistant","message":{"content":[{"type":"tool_use"}]}}' >> "$file"
        \\sleep 0.3
        \\printf '%s\n' '{"type":"assistant","message":{"content":"final","usage":{"output_tokens":9}}}' >> "$file"
        \\printf '{"last_assistant_message":"final","stop_hook_active":true}' | "$relay" Stop
        \\exec sleep 5
    ;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqual(0, try fixtureRun(script, fixture_input, &out.writer));
    try testing.expectEqual(1, std.mem.count(u8, out.written(), "\"type\":\"result\""));
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"result\":\"final\"") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "provisional") == null);
    try testing.expectEqual(2, std.mem.count(u8, out.written(), "\"output_tokens\":9"));
}

test "daemon confirms Stop after the current user and final assistant records flush late" {
    const script = fixture_ready ++
        \\printf '{"last_assistant_message":"PONG"}' | "$relay" Stop
        \\sleep 0.05
        \\printf '%s\n' '{"type":"user","message":{"content":[{"type":"text","text":"  test  "}]}}' >> "$file"
        \\printf '%s\n' '{"type":"assistant","message":{"content":[{"type":"text","text":"PONG"}],"usage":{"output_tokens":5}}}' >> "$file"
        \\printf '%s\n' '{"type":"system","subtype":"stop_hook_summary","preventedContinuation":false}' >> "$file"
        \\exec sleep 5
    ;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqual(0, try fixtureRun(script, fixture_input, &out.writer));
    try testing.expectEqual(1, std.mem.count(u8, out.written(), "\"type\":\"result\""));
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"result\":\"PONG\"") != null);
}

test "daemon StopFailure drains transcript before one error result and preserves usage" {
    const script = fixture_ready ++
        \\printf '%s\n' '{"type":"assistant","message":{"content":[{"type":"text","text":"partial"}],"usage":{"output_tokens":7}}}' >> "$file"
        \\printf '{"last_assistant_message":"quota reached","error":"generic"}' | "$relay" StopFailure
        \\exec sleep 5
    ;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqual(0, try fixtureRun(script, fixture_input, &out.writer));
    var lines = std.mem.tokenizeScalar(u8, out.written(), '\n');
    _ = lines.next().?;
    try testing.expect(std.mem.indexOf(u8, lines.next().?, "\"type\":\"assistant\"") != null);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, lines.next().?, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("result", obj.get("type").?.string);
    try testing.expect(obj.get("is_error").?.bool);
    try testing.expectEqualStrings("error_during_execution", obj.get("subtype").?.string);
    try testing.expectEqualStrings("stop_failure", obj.get("error").?.string);
    try testing.expectEqualStrings("quota reached", obj.get("result").?.string);
    try testing.expectEqual(7, obj.get("usage").?.object.get("output_tokens").?.integer);
    try testing.expect(lines.next() == null);
}

test "daemon StopFailure without hook text preserves transcript text" {
    const script = fixture_ready ++
        \\printf '%s\n' '{"type":"assistant","message":{"content":[{"type":"text","text":"partial answer"}]}}' >> "$file"
        \\printf '{}' | "$relay" StopFailure
        \\exec sleep 5
    ;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqual(0, try fixtureRun(script, fixture_input, &out.writer));
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"result\":\"partial answer\"") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"error\":\"stop_failure\"") != null);
}

test "daemon rejects queue overflow without completing a turn" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqual(2, try fixtureRun("sleep 0.2; exit 1", repeat(fixture_input, max_queued_prompts + 1), &out.writer));
    try testing.expectEqual(1, std.mem.count(u8, out.written(), "{\"type\":\"error\",\"error\":\"queue_full\"}"));
    try testing.expectEqual(1, std.mem.count(u8, out.written(), "\"type\":\"result\""));
}

test "daemon write failure exit distinguishes closed reader from storage errors" {
    try testing.expectEqual(0, writeFailureExit(error.BrokenPipe));
    try testing.expectEqual(2, writeFailureExit(error.NoSpaceLeft));
    try testing.expectEqual(2, writeFailureExit(error.InputOutput));
    try testing.expectEqual(2, writeFailureExit(null));
}

test "daemon consumes an entry interrupt before a subsequent run" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    requestInterrupt();
    try testing.expectEqual(130, try runWithIo(testing.allocator, .{}, -1, &out.writer));
    try testing.expect(!driver_mod.isInterrupted());
    try testing.expectEqual(0, out.written().len);
}

test "daemon tails a new transcript from zero when a slash command was transformed" {
    const script = fixture_relay ++
        \\file="$PWD/transcript"
        \\printf '{"transcript_path":"%s"}' "$file" | "$relay" SessionStart
        \\dd bs=1 count=17 of=/dev/null 2>/dev/null
        \\printf '{"prompt":"/cmd"}' | "$relay" UserPromptSubmit
        \\printf '%s\n' '{"type":"user","message":{"content":"expanded command"}}' '{"type":"assistant","message":{"content":[{"type":"text","text":"done"}],"usage":{"output_tokens":7}}}' > "$file"
        \\printf '{"last_assistant_message":"done"}' | "$relay" Stop
        \\exec sleep 5
    ;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqual(0, try fixtureRun(script, "{\"type\":\"user\",\"content\":\"/cmd\"}\n", &out.writer));
    var lines = std.mem.tokenizeScalar(u8, out.written(), '\n');
    _ = lines.next().?;
    try testing.expect(std.mem.indexOf(u8, lines.next().?, "expanded command") != null);
    try testing.expect(std.mem.indexOf(u8, lines.next().?, "\"type\":\"assistant\"") != null);
    const result = lines.next().?;
    try testing.expect(std.mem.indexOf(u8, result, "\"output_tokens\":7") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\"result\":\"done\"") != null);
}

test "daemon growth watchdog observes resumed transcript before a boundary is known" {
    const script = fixture_relay ++
        \\file="$PWD/transcript"
        \\printf '{"transcript_path":"%s"}' "$file" | "$relay" SessionStart
        \\dd bs=1 count=17 of=/dev/null 2>/dev/null
        \\printf '{"prompt":"test"}' | "$relay" UserPromptSubmit
        \\for i in 1 2 3 4 5; do
        \\    printf '%s\n' '{"type":"assistant","message":{"content":"private history"}}' >> "$file"
        \\    sleep 0.1
        \\done
        \\printf '{"last_assistant_message":"done"}' | "$relay" Stop
        \\exec sleep 5
    ;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqual(0, try fixtureRunWithOptions(script, fixture_input, &out.writer, .{
        .cont = true,
        .transcript_idle_timeout_ms = 300,
    }));
    try testing.expect(std.mem.indexOf(u8, out.written(), "private history") == null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"result\":\"done\"") != null);
}

test "daemon recovers a matched turn on rotation or truncation and skips unmatched history" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try platform.realPathAlloc(tmp.dir, ".", a);
    defer a.free(path);
    var transcript: TurnTranscript = .{ .initial_resume = true };
    defer transcript.deinit(a);
    try transcript.observePath(a, "{\"transcript_path\":\"/tmp/invalid\\u0000tail\"}");
    try testing.expect(transcript.path == null);
    transcript.path = try std.fs.path.join(a, &.{ path, "log" });
    transcript.begin(a, false);
    try testing.expect(transcript.initial_resume and transcript.start == null);

    const history = "{\"type\":\"assistant\",\"message\":{\"content\":\"old secret\"}}\n";
    const user = "{\"type\":\"user\",\"message\":{\"content\":\"active\"}}\n";
    const answer = "{\"type\":\"assistant\",\"message\":{\"content\":\"answer\"}}\n";
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();

    // A late transcript with no matching user record may only supply Stop text.
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "log", .data = history });
    try emitTurnResult(a, &out.writer, &transcript, "active", "{\"last_assistant_message\":\"fallback\"}", false, monotonicNs(), "s");
    try testing.expect(std.mem.indexOf(u8, out.written(), "old secret") == null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"result\":\"fallback\"") != null);
    try testing.expect(transcript.initial_resume);

    // A repeated historical prompt on a replacement inode is insufficient.
    // Neither the previous scan position nor its provisional activity can carry over.
    transcript.scan.pos = history.len;
    transcript.scan.activity = true;
    const prior = repeat(history, 4) ++ user ++ answer;
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "replacement", .data = prior });
    try tmp.dir.rename("replacement", tmp.dir, "log", platform.io());
    transcript.refresh(a, "active", true);
    try testing.expect(transcript.start == null);
    try testing.expectEqual(@as(u64, 0), transcript.scan.pos);
    try testing.expect(!transcript.scan.activity);
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "log", .data = prior ++ user ++ answer });
    transcript.refresh(a, "active", true);
    try testing.expectEqual(@as(?u64, prior.len), transcript.start);
    try testing.expectEqual(@as(u64, prior.len), transcript.scan.pos);
    try testing.expect(!transcript.initial_resume);
    _ = try pumpTranscript(&transcript.tailer.?, &out.writer);
    const inode = transcript.inode;

    // Same inode, shorter file. A fresh cursor must begin at the new user entry.
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "log", .data = history });
    transcript.refresh(a, "active", true);
    try testing.expect(transcript.start == null);
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "log", .data = history ++ user ++ answer });
    transcript.refresh(a, "active", true);
    try testing.expectEqual(inode, transcript.inode);
    try testing.expectEqual(@as(?u64, history.len), transcript.start);
    _ = try pumpTranscript(&transcript.tailer.?, &out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "old secret") == null);

    // An in-turn path change invalidates that cursor even for equal-sized files.
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "changed", .data = history });
    const payload = try std.fmt.allocPrint(a, "{{\"transcript_path\":\"{s}/changed\"}}", .{path});
    defer a.free(payload);
    try transcript.observePath(a, payload);
    transcript.refresh(a, "active", true);
    try testing.expect(transcript.start == null and transcript.tailer == null);
}

const repeat = @import("repeat").bytes;

const platform = @import("platform");

test "daemon consumes persisted blocking summary before the first Stop and waits for final" {
    const script = fixture_ready ++
        \\printf '%s\n' '{"type":"system","subtype":"stop_hook_summary","preventedContinuation":true}' >> "$file"
        \\printf '{"last_assistant_message":"draft"}' | "$relay" Stop
        \\sleep 2.15
        \\printf '%s\n' '{"type":"assistant","message":{"content":"final","usage":{"output_tokens":9}}}' >> "$file"
        \\printf '{"stop_hook_active":true}' | "$relay" Stop
        \\printf '%s\n' '{"type":"system","subtype":"stop_hook_summary","preventedContinuation":false}' >> "$file"
        \\exec sleep 5
    ;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqual(0, try fixtureRunWithOptions(script, fixture_input, &out.writer, .{
        .extra_hooks = &.{.{ .event = "Stop", .command = "true" }},
    }));
    try testing.expectEqual(1, std.mem.count(u8, out.written(), "\"type\":\"result\""));
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"result\":\"final\"") != null);
    try testing.expectEqual(2, std.mem.count(u8, out.written(), "\"output_tokens\":9"));
}

test "daemon delayed expanded command and earlier tool activity yield to confirming summary" {
    // A new sleep process can outlast the entire 150 ms Stop window on a
    // busy runner. Two successive cursor replies span a full daemon poll:
    // replies are flushed at the top of the loop, before FIFO and tail reads.
    const script = fixture_relay ++
        \\file="$PWD/transcript"
        \\: > "$file"
        \\printf '{"session_id":"first","transcript_path":"%s"}' "$file" | "$relay" SessionStart
        \\exec python3 -c '
        \\import json, os, subprocess, sys, time
        \\def poll():
        \\    for _ in range(2):
        \\        os.write(1, b"\x1b[6n")
        \\        assert sys.stdin.buffer.read(6) == b"\x1b[1;1R"
        \\def hook(event, payload):
        \\    subprocess.run([sys.argv[1], event], input=json.dumps(payload).encode(), check=True)
        \\assert sys.stdin.buffer.read(17) == b"\x1b[200~/cmd\x1b[201~\r"
        \\hook("UserPromptSubmit", {"prompt":"/cmd"})
        \\with open(sys.argv[2], "a") as log:
        \\    def record(**fields):
        \\        print(json.dumps(fields, separators=(",", ":")), file=log, flush=True)
        \\    hook("Stop", {"last_assistant_message":"done"})
        \\    poll()
        \\    record(type="user", message={"content":"expanded"})
        \\    record(type="tool_use")
        \\    poll()
        \\    record(type="assistant", message={"content":"done", "usage":{"output_tokens":7}})
        \\    record(type="system", subtype="stop_hook_summary", preventedContinuation=False)
        \\time.sleep(3)
        \\' "$relay" "$file"
    ;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqual(0, try fixtureRun(script, "{\"type\":\"user\",\"content\":\"/cmd\"}\n", &out.writer));
    try testing.expectEqual(2, std.mem.count(u8, out.written(), "\"output_tokens\":7"));
}

test "daemon accepts a matching post-baseline user record without a submit relay" {
    const script = fixture_relay ++
        \\file="$PWD/transcript"
        \\printf '%s\n' '{"type":"user","message":{"content":"test"}}' > "$file"
        \\printf '{"transcript_path":"%s"}' "$file" | "$relay" SessionStart
        \\dd bs=1 count=17 of=/dev/null 2>/dev/null
        \\printf '%s\n' '{"type":"user","message":{"content":"test"}}' '{"type":"assistant","message":{"content":"ok"}}' >> "$file"
        \\printf '{}' | "$relay" Stop
        \\exec sleep 3
    ;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqual(0, try fixtureRun(script, fixture_input, &out.writer));
    try testing.expectEqual(1, std.mem.count(u8, out.written(), "\"type\":\"user\""));
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"result\":\"ok\"") != null);
}

test "daemon keeps DEC replies outside paste and cancels the first paste on permission" {
    const prefix = fixture_relay ++
        \\printf '{}' | "$relay" SessionStart
        \\dd bs=1 count=518 of=/dev/null 2>/dev/null
        \\
    ;
    const query = prefix ++
        \\printf '\033[6n'
        \\python3 -c 'import sys; assert sys.stdin.buffer.read(3597)==b"a"*3584+b"\033[201~\033[1;1R\r"'
        \\printf '{}' | "$relay" UserPromptSubmit
        \\printf '{"last_assistant_message":"ok"}' | "$relay" Stop
        \\exec sleep 3
    ;
    const denied = prefix ++
        \\printf '{}' | "$relay" PermissionRequest
        \\python3 -c 'import sys; s=sys.stdin.buffer; c=s.read(1)
        \\while c==b"a": c=s.read(1)
        \\assert c+s.read(7)==b"\033[201~\025\033"
        \\assert s.read(18)==b"\025\033[200~next\033[201~\r"'
        \\printf '{}' | "$relay" UserPromptSubmit
        \\printf '{"last_assistant_message":"ok"}' | "$relay" Stop
        \\exec sleep 3
    ;
    const input = "{\"type\":\"user\",\"content\":\"" ++ repeat("a", 4096) ++ "\"}\n";
    inline for (.{ query, denied }, 0..) |script, index| {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        const frames = if (index == 0) input else input ++ "{\"type\":\"user\",\"content\":\"next\"}\n";
        try testing.expectEqual(0, try fixtureRun(script, frames, &out.writer));
        try testing.expectEqual(index, std.mem.count(u8, out.written(), "permission_prompt_blocked"));
        try testing.expectEqual(1, std.mem.count(u8, out.written(), "\"result\":\"ok\""));
    }
}

test "daemon ignores abandoned records and accepts the next prompt without a submit relay" {
    const script = fixture_ready ++
        \\printf '%s\n' '{"type":"user","message":{"content":"next"}}' >> "$file"
        \\printf '{}' | "$relay" PermissionRequest
        \\dd bs=1 count=19 of=/dev/null 2>/dev/null
        \\printf '%s\n' '{"type":"assistant","message":{"content":"abandoned"}}' >> "$file"
        \\printf '{"last_assistant_message":"abandoned"}' | "$relay" Stop
        \\sleep 0.25
        \\printf '%s\n' '{"type":"user","message":{"content":"next"}}' '{"type":"assistant","message":{"content":"accepted"}}' >> "$file"
        \\printf '{}' | "$relay" Stop
        \\exec sleep 5
    ;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqual(0, try fixtureRun(script, fixture_input ++ "{\"type\":\"user\",\"content\":\"next\"}\n", &out.writer));
    try testing.expectEqual(2, std.mem.count(u8, out.written(), "\"type\":\"result\""));
    try testing.expect(std.mem.indexOf(u8, out.written(), "abandoned") == null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"result\":\"accepted\"") != null);
}
