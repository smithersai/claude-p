//! Scripted Codex and Gemini CLI stand-ins for the experimental `--backend` runs.
//! Each script reads the launch settings exactly where the real CLI does and sends
//! events through the real relay script.
const std = @import("std");
const claude_p = @import("claude_p");

const driver = claude_p.driver;
const testing = std.testing;
const RunError = driver.RunError;

const codex_head =
    \\#!/bin/sh
    \\set -eu
    \\stty raw -echo
    \\for arg; do last=$arg; case $arg in hooks=*) hooks=$arg ;; esac; done
    \\relay=$(printf '%s' "$hooks" | sed 's/^hooks={SessionStart=\[{hooks=\[{type="command",command="\([^" ]*\) SessionStart"}\]}\],.*/\1/')
    \\[ -x "$relay" ]
    \\hook() { "$relay" "$1"; }
    \\log="$PWD/rollout.jsonl"; : > "$log"
    \\emit() { printf '%s\n' "$1" >> "$log"; }
    \\printf '{"session_id":"s-1","transcript_path":"%s"}' "$log" | hook SessionStart
    \\printf '{"session_id":"s-1","turn_id":"t1","transcript_path":"%s","prompt":"x"}' "$log" | hook UserPromptSubmit
    \\
;

const gemini_head =
    \\#!/bin/sh
    \\set -eu
    \\stty raw -echo
    \\relay=$(python3 -c 'import json,os,shlex; print(shlex.split(json.load(open(os.environ["GEMINI_CLI_SYSTEM_DEFAULTS_PATH"]))["hooks"]["AfterAgent"][0]["hooks"][0]["command"])[0])')
    \\hook() { "$relay" "$1"; }
    \\log="$PWD/chat.jsonl"; : > "$log"
    \\emit() { printf '%s\n' "$1" >> "$log"; }
    \\printf '{"session_id":"g-1","transcript_path":"%s"}' "$log" | hook SessionStart
    \\printf '{"session_id":"g-1","transcript_path":"%s","prompt":"x"}' "$log" | hook UserPromptSubmit
    \\
;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    dir: []u8,
    script: []u8,

    fn init(body: []const u8) !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        {
            const f = try tmp.dir.createFile(platform.io(), "agent", .{ .permissions = .fromMode(0o700) });
            defer f.close(platform.io());
            try f.writeStreamingAll(platform.io(), body);
        }
        const dir = try platform.realPathAlloc(tmp.dir, ".", testing.allocator);
        errdefer testing.allocator.free(dir);
        return .{ .tmp = tmp, .dir = dir, .script = try platform.realPathAlloc(tmp.dir, "agent", testing.allocator) };
    }

    fn deinit(self: *Fixture) void {
        testing.allocator.free(self.script);
        testing.allocator.free(self.dir);
        self.tmp.cleanup();
    }

    fn run(self: *Fixture, backend: claude_p.args.Backend, prompt: []const u8, timeout_ms: u64) !driver.Result {
        // Keep generated Gemini settings out of the real home directory.
        const home = try testing.allocator.dupeSentinel(u8, self.dir, 0);
        defer testing.allocator.free(home);
        try testing.expectEqual(0, setenv("GEMINI_CLI_HOME", home, 1));
        defer _ = unsetenv("GEMINI_CLI_HOME");
        return driver.run(testing.allocator, .{
            .prompt = prompt,
            .backend = backend,
            .claude_path = self.script,
            .cwd = self.dir,
            .timeout_ms = timeout_ms,
        });
    }
};

test "codex backend: waits for task_complete after Stop and reports text, session, and usage" {
    var fx = try Fixture.init(codex_head ++
        \\printf '%s' "$last" > prompt.txt
        \\printf '{"last_assistant_message":"draft"}' | hook Stop
        \\sleep 0.5
        \\emit '{"type":"token_usage_record","payload":{"turn_id":"t1"}}'
        \\emit '{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":11,"cached_input_tokens":3,"output_tokens":5}}}}'
        \\emit '{"type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","last_agent_message":"final"}}'
        \\sleep 30
        \\
    );
    defer fx.deinit();
    const prompt = "-it's\na \"test\" $HOME `x`";
    var result = try fx.run(.codex, prompt, 20_000);
    defer result.deinit(testing.allocator);
    try testing.expectEqualStrings("final", result.summary.final_text);
    try testing.expectEqualStrings("s-1", result.summary.session_id);
    try testing.expect(!result.summary.is_error);
    try testing.expectEqual(@as(u64, 8), result.summary.usage.input_tokens);
    try testing.expectEqual(@as(u64, 3), result.summary.usage.cache_read_input_tokens);
    try testing.expectEqual(@as(u64, 5), result.summary.usage.output_tokens);
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings(prompt, try fx.tmp.dir.readFile(platform.io(), "prompt.txt", &buf));
}

test "codex backend: a failed request without a Stop hook returns an error result" {
    var fx = try Fixture.init(codex_head ++
        \\emit '{"type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","last_agent_message":null,"error":{"message":"refused"}}}'
        \\sleep 30
        \\
    );
    defer fx.deinit();
    var result = try fx.run(.codex, "hi", 20_000);
    defer result.deinit(testing.allocator);
    try testing.expect(result.summary.is_error);
    try testing.expectEqualStrings("refused", result.summary.final_text);
    try testing.expectEqual(@as(u8, 1), result.exitCode());
}

test "codex backend: an approval prompt fails instead of waiting for the deadline" {
    var fx = try Fixture.init(codex_head ++
        \\printf '{"tool_name":"shell"}' | hook PermissionRequest
        \\sleep 30
        \\
    );
    defer fx.deinit();
    try testing.expectError(RunError.PermissionPromptBlocked, fx.run(.codex, "hi", 20_000));
}

test "codex backend: exits and timeouts are reported by phase" {
    var early = try Fixture.init("#!/bin/sh\nexit 3\n");
    defer early.deinit();
    try testing.expectError(RunError.SpawnFailed, early.run(.codex, "hi", 20_000));
    var silent = try Fixture.init("#!/bin/sh\nsleep 30\n");
    defer silent.deinit();
    try testing.expectError(RunError.SessionStartTimeout, silent.run(.codex, "hi", 700));
    var stuck = try Fixture.init(codex_head ++ "sleep 30\n");
    defer stuck.deinit();
    try testing.expectError(RunError.StopTimeout, stuck.run(.codex, "hi", 3_000));
    var died = try Fixture.init(codex_head ++ "exit 0\n");
    defer died.deinit();
    try testing.expectError(RunError.TranscriptUnavailable, died.run(.codex, "hi", 20_000));
}

test "gemini backend: returns the AfterAgent answer with session usage" {
    var fx = try Fixture.init(gemini_head ++
        \\emit '{"id":"a","type":"gemini","content":"done","tokens":{"input":13,"output":7,"cached":4,"thoughts":1}}'
        \\printf '{"prompt_response":"done"}' | hook Stop
        \\sleep 30
        \\
    );
    defer fx.deinit();
    var result = try fx.run(.gemini, "hi", 20_000);
    defer result.deinit(testing.allocator);
    try testing.expectEqualStrings("done", result.summary.final_text);
    try testing.expectEqualStrings("g-1", result.summary.session_id);
    try testing.expectEqual(@as(u64, 9), result.summary.usage.input_tokens);
    try testing.expectEqual(@as(u64, 8), result.summary.usage.output_tokens);
    var settings = try fx.tmp.dir.openDir(platform.io(), ".gemini", .{ .iterate = true });
    defer settings.close(platform.io());
    var left = settings.iterate();
    try testing.expect(try left.next(platform.io()) == null);
}

test "codex backend: hook review is dismissed with Escape so untrusted hooks stay off" {
    const head = comptime blk: {
        const at = std.mem.indexOf(u8, codex_head, "printf '{\"session_id\"").?;
        break :blk .{ codex_head[0..at], codex_head[at..] };
    };
    var fx = try Fixture.init(head[0] ++
        \\printf '\033[2;3HHooks\033[2;10Heed\033[4;3HTrust all and\033[4;17Hcontinue\033[5;3HContinue without trusting'
        \\key=$(dd bs=1 count=1 2>/dev/null | od -An -tx1 | tr -d ' ')
        \\[ "$key" = 1b ]
        \\
    ++ head[1] ++
        \\emit '{"type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","last_agent_message":"ok"}}'
        \\sleep 30
        \\
    );
    defer fx.deinit();
    var result = try fx.run(.codex, "hi", 20_000);
    defer result.deinit(testing.allocator);
    try testing.expectEqualStrings("ok", result.summary.final_text);
}

test "gemini backend: a failed request is an error although AfterAgent fired" {
    var fx = try Fixture.init(gemini_head ++
        \\emit '{"id":"e","type":"error","content":"[API Error: refused]"}'
        \\printf '{"prompt_response":"[no response text]"}' | hook Stop
        \\sleep 30
        \\
    );
    defer fx.deinit();
    var result = try fx.run(.gemini, "hi", 20_000);
    defer result.deinit(testing.allocator);
    try testing.expect(result.summary.is_error);
    try testing.expectEqualStrings("[API Error: refused]", result.summary.final_text);
}

test "other backends: Claude-only options and oversized prompts fail before spawning" {
    var fx = try Fixture.init("#!/bin/sh\n: > spawned\n");
    defer fx.deinit();
    try testing.expectError(RunError.InvalidOptions, driver.run(testing.allocator, .{
        .prompt = "hi",
        .backend = .codex,
        .claude_path = fx.script,
        .cwd = fx.dir,
        .cont = true,
    }));
    const long = try testing.allocator.alloc(u8, driver.backend.max_command_bytes);
    defer testing.allocator.free(long);
    @memset(long, 'x');
    try testing.expectError(RunError.InvalidOptions, fx.run(.codex, long, 20_000));
    try testing.expectError(error.FileNotFound, fx.tmp.dir.statFile(platform.io(), "spawned", .{}));
}

test "other backends: a working directory that is not UTF-8 is refused before spawning" {
    var fx = try Fixture.init("#!/bin/sh\n: > spawned\n");
    defer fx.deinit();
    // macOS file systems reject the name.
    fx.tmp.dir.createDir(platform.io(), "\xff", .default_dir) catch return error.SkipZigTest;
    const dir = try std.fmt.allocPrint(testing.allocator, "{s}/\xff", .{fx.dir});
    defer testing.allocator.free(dir);
    for ([_]claude_p.args.Backend{ .codex, .gemini }) |backend| {
        try testing.expectError(RunError.InvalidOptions, driver.run(testing.allocator, .{
            .prompt = "hi",
            .backend = backend,
            .claude_path = fx.script,
            .cwd = dir,
        }));
    }
    try testing.expectError(error.FileNotFound, fx.tmp.dir.statFile(platform.io(), "\xff/spawned", .{}));
}

const platform = @import("platform");
