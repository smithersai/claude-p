//! Allocation-failure injection and multi-threaded havoc fuzzer (`zig build fuzz-havoc`).
//!
//! Four phases, all deterministic from fixed seeds (`--seed=<u64>`, `--smoke`):
//!   1. OOM sweep: 20 allocating parsers, builders, emitters, daemon framing/queue,
//!      finalizer, stack-buffer heap-spill paths (>8 KiB JSON), and the on-disk
//!      hook harness run once per allocation site with that allocation failing.
//!      Each run must return `error.OutOfMemory`, free everything it allocated,
//!      and never report success after a failed allocation.
//!   2. Tailer resilience: `stream.Tailer` is retried after a single injected
//!      failure at every allocation site. The forwarded transcript must equal
//!      the failure-free run byte for byte (no lost or duplicated line).
//!   3. Havoc: worker threads mutate seed inputs (bit flips, splices,
//!      truncation, marker bytes) and run every target concurrently under a
//!      leak-checking allocator with differential checks.
//!   4. SharedState concurrent havoc: producer and consumer threads hammer
//!      `driver.runtime.SharedState` (`onZmuxEvent`, DEC queue drain, failure
//!      screen snapshots, `startup_done` transition) asserting exact byte counts
//!      and bounded rolling/ring buffer lengths.
const std = @import("std");
const claude_p = @import("claude_p");
const zmux = @import("zmux");
const platform = @import("platform");
const repeat = @import("repeat").bytes;

const Allocator = std.mem.Allocator;
const FailingAllocator = std.testing.FailingAllocator;
const paste_end = claude_p.driver.paste_end;

const default_seed: u64 = 0xc1a0de9f02200002;

const seeds = [_][]const u8{
    "{\"type\":\"system\",\"subtype\":\"init\",\"sessionId\":\"s1\",\"uuid\":\"u0\"}\n" ++
        "{\"type\":\"assistant\",\"uuid\":\"u1\",\"message\":{\"id\":\"m1\",\"content\":" ++
        "[{\"type\":\"text\",\"text\":\"hi\"}],\"usage\":{\"input_tokens\":5,\"output_tokens\":2}}}\n" ++
        "{\"type\":\"assistant\",\"uuid\":\"u1\",\"message\":{\"id\":\"m1\",\"content\":[]}}\n" ++
        "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"done\"}\n",
    "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"Run check\"}]}}",
    "\x1b[?2026h\x1b[2J\x1b[c\x1b[>0c\x1b[6n\x1b[>q\x1b[18t\x1b[38;2;217;119;87m\xe2\x9d\xaf\x1b[0m ready\r\n",
    "0123456789abcdef\tStop\t{\"session_id\":\"s1\",\"transcript_path\":\"/tmp/t.jsonl\"}\n",
    "caf\xc3\xa9 \x1b[201~ tail \x1b[201~~ \xe6\x97\xa5\xe6\x9c\xac \x1b[200~",
    "--model\nopus\n--output-format\njson\n--extra-hook\nStop=true\n--add-dir\n/tmp\nprompt text",
    "CLAUDECODE=1\nCLAUDE_CODE_SESSION_ID=x\nCLAUDE_CODE_OAUTH_TOKEN=t\nTERM=dumb\nPATH=/bin\nCLAUDE_P_FIFO=/f",
    "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"true\"}]}]},\"env\":{\"A\":\"1\"}}",
    "{\"k1\":1,\"k2\":2,\"k3\":3,\"k4\":4,\"k5\":5,\"k6\":6,\"k7\":7,\"k8\":8,\"k9\":9,\"k10\":10," ++
        "\"k11\":11,\"k12\":12,\"k13\":13,\"k14\":14,\"k15\":15,\"k16\":16,\"k17\":17,\"type\":\"assistant\"}",
    "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"a\"},{\"type\":\"text\",\"text\":\"b\"}]}}",
    "{\"error\":{\"message\":\"rate limited\"},\"session_id\":\"s-err\"}",
    "{\"type\":\"system\",\"subtype\":\"stop_hook_summary\",\"preventedContinuation\":true}",
};

const interesting = [_]u8{ 0x1b, '[', '~', '\n', '"', '{', '}', 0, 0xff, 0xc3, '=', '\t', '2', '0', '1', '\'' };

const Input = struct {
    buf: [4096]u8 = undefined,
    len: usize = 0,

    fn slice(self: *const Input) []const u8 {
        return self.buf[0..self.len];
    }

    fn set(self: *Input, bytes: []const u8) void {
        @memcpy(self.buf[0..bytes.len], bytes);
        self.len = bytes.len;
    }

    /// Insert a random range of `donor` at a random offset.
    fn splice(self: *Input, rand: std.Random, donor: []const u8) void {
        if (donor.len == 0 or self.len == self.buf.len) return;
        const from = rand.uintLessThan(usize, donor.len);
        const count = @min(1 + rand.uintLessThan(usize, donor.len - from), self.buf.len - self.len);
        var piece: [4096]u8 = undefined;
        @memcpy(piece[0..count], donor[from..][0..count]);
        const at = rand.uintAtMost(usize, self.len);
        std.mem.copyBackwards(u8, self.buf[at + count .. self.len + count], self.buf[at..self.len]);
        @memcpy(self.buf[at..][0..count], piece[0..count]);
        self.len += count;
    }

    /// Replace the input with a havoc-mutated copy of `seed`.
    fn mutate(self: *Input, rand: std.Random, seed: []const u8) void {
        self.set(seed);
        const rounds = 1 + rand.uintLessThan(usize, 8);
        for (0..rounds) |_| switch (rand.uintLessThan(u8, 5)) {
            0 => if (self.len > 0) {
                self.buf[rand.uintLessThan(usize, self.len)] ^= @as(u8, 1) << rand.int(u3);
            },
            1 => if (self.len > 0) {
                self.buf[rand.uintLessThan(usize, self.len)] = interesting[rand.uintLessThan(usize, interesting.len)];
            },
            2 => self.len = rand.uintAtMost(usize, self.len),
            3 => self.splice(rand, self.slice()),
            else => self.splice(rand, seeds[rand.uintLessThan(usize, seeds.len)]),
        };
    }
};

fn oomOnly(err: anyerror) anyerror!void {
    if (err == error.OutOfMemory) return err;
}

fn targetArgs(a: Allocator, input: []const u8) anyerror!void {
    var argv: [16][]const u8 = undefined;
    var count: usize = 0;
    var tokens = std.mem.splitScalar(u8, input, '\n');
    while (tokens.next()) |token| {
        if (count == argv.len) break;
        argv[count] = token;
        count += 1;
    }
    var opts = claude_p.args.parse(a, argv[0..count]) catch |err| return oomOnly(err);
    opts.deinit(a);
}

fn targetTranscript(a: Allocator, input: []const u8) anyerror!void {
    var summary = claude_p.transcript.parse(a, input) catch |err| return oomOnly(err);
    summary.deinit(a);
}

fn targetDaemonFrame(a: Allocator, input: []const u8) anyerror!void {
    const content = claude_p.daemon.parseUserMessageContent(a, input) catch |err| return oomOnly(err);
    if (content) |bytes| a.free(bytes);
}

fn targetDec(a: Allocator, input: []const u8) anyerror!void {
    var whole: claude_p.terminal.DecDecoder = .{ .rows = 40, .cols = 120 };
    var whole_out: std.ArrayList(u8) = .empty;
    defer whole_out.deinit(a);
    try whole.feed(a, input, &whole_out);
    var split: claude_p.terminal.DecDecoder = .{ .rows = 40, .cols = 120 };
    var split_out: std.ArrayList(u8) = .empty;
    defer split_out.deinit(a);
    const cut = input.len / 3;
    try split.feed(a, input[0..cut], &split_out);
    try split.feed(a, input[cut .. cut * 2], &split_out);
    try split.feed(a, input[cut * 2 ..], &split_out);
    if (!std.mem.eql(u8, whole_out.items, split_out.items)) return error.DecSplitMismatch;
}

/// Independent restatement of the nested-session marker list.
fn referenceStrip(name: []const u8) bool {
    const exact = "|CLAUDECODE|AI_AGENT|CLAUDE_CODE_ENTRYPOINT|CLAUDE_CODE_SSE_PORT" ++
        "|CLAUDE_CODE_CHILD_SESSION|CLAUDE_CODE_SESSION_ID|";
    var markers = std.mem.tokenizeScalar(u8, exact, '|');
    while (markers.next()) |marker| if (std.mem.eql(u8, name, marker)) return true;
    return std.mem.startsWith(u8, name, "CLAUDE_CODE_SESSION_") or
        std.mem.startsWith(u8, name, "CLAUDE_CODE_PARENT_") or
        std.mem.startsWith(u8, name, "CLAUDE_CODE_SUBAGENT_");
}

fn targetEnv(a: Allocator, input: []const u8) anyerror!void {
    var map = std.process.Environ.Map.init(a);
    defer map.deinit();
    var entries = std.mem.splitScalar(u8, input, '\n');
    while (entries.next()) |entry| {
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        if (eq == 0 or std.mem.indexOfScalar(u8, entry, 0) != null) continue;
        if (!std.unicode.utf8ValidateSlice(entry[0..eq])) continue; // EnvMap keys are WTF-8
        try map.put(entry[0..eq], entry[eq + 1 ..]);
    }
    var list = try claude_p.driver.buildChildEnvFromMap(a, &map, "/tmp/claude-p/events.fifo");
    defer claude_p.driver.freeChildEnv(a, &list);
    var term_count: usize = 0;
    for (list.items) |entry| {
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse return error.EnvEntryWithoutName;
        const name = entry[0..eq];
        if (referenceStrip(name) or std.mem.eql(u8, name, "CLAUDE_P_FIFO")) return error.EnvMarkerLeaked;
        if (!std.mem.eql(u8, name, "TERM")) continue;
        term_count += 1;
        if (!std.mem.eql(u8, entry, "TERM=xterm-256color")) return error.EnvTermNotPinned;
    }
    if (term_count != 1) return error.EnvTermNotPinned;
}

fn targetQuote(a: Allocator, input: []const u8) anyerror!void {
    const argv = [_][]const u8{ "claude", input };
    const quoted = try claude_p.driver.shellQuoteArgv(a, &argv);
    defer a.free(quoted);
    const word = try claude_p.hook.settings.shellSingleQuote(a, input);
    defer a.free(word);
    if (word.len < input.len + 2 or word[0] != '\'' or word[word.len - 1] != '\'') return error.QuoteShape;
    const stripped = try claude_p.driver.stripCsi(a, input);
    defer a.free(stripped);
    if (stripped.len > input.len) return error.StripGrew;
}

fn targetSettings(a: Allocator, input: []const u8) anyerror!void {
    const hooks = [_]claude_p.hook.ExtraHook{.{ .event = "Stop", .command = "true" }};
    const opts: claude_p.hook.CreateOptions = .{ .extra_hooks = &hooks, .extra_settings_json = input };
    const json = claude_p.hook.buildSettingsJson(a, "/tmp/claude-p-1/hook.sh", opts) catch |err| return oomOnly(err);
    defer a.free(json);
    const parsed = std.json.parseFromSlice(std.json.Value, a, json, .{}) catch |err| {
        if (err == error.OutOfMemory) return err;
        return error.SettingsNotJson;
    };
    parsed.deinit();
}

fn targetStreamForwardable(a: Allocator, input: []const u8) anyerror!void {
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |line| {
        _ = try claude_p.stream.isForwardable(a, line);
    }
}

fn targetEmit(a: Allocator, input: []const u8) anyerror!void {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const summary: claude_p.transcript.Summary = .{
        .session_id = @constCast("s-havoc"),
        .final_text = @constCast(input),
        .is_error = false,
        .total_cost_usd = 0.0,
        .jsonl_replay = @constCast(input),
    };
    claude_p.emit.emitJson(a, &out.writer, .{ .summary = &summary, .duration_ms = 42 }) catch |err| {
        if (err == error.WriteFailed) return error.OutOfMemory;
        return err;
    };
    out.clearRetainingCapacity();
    claude_p.emit.emitStreamJson(a, &out.writer, .{ .summary = &summary, .duration_ms = 42 }) catch |err| {
        if (err == error.WriteFailed) return error.OutOfMemory;
        return err;
    };
}

fn targetLineBuffer(a: Allocator, input: []const u8) anyerror!void {
    var lb: claude_p.daemon.protocol.LineBuffer = .{};
    defer lb.bytes.deinit(a);
    const cut = input.len / 2;
    var p1: []const u8 = input[0..cut];
    while (try lb.next(a, &p1, false)) |_| {}
    var p2: []const u8 = input[cut..];
    while (try lb.next(a, &p2, true)) |_| {}
}

fn targetPromptQueue(a: Allocator, input: []const u8) anyerror!void {
    var q: claude_p.daemon.queue.PromptQueue = .{};
    defer q.deinit(a);
    var sink: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer sink.deinit();
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const dup = try a.dupe(u8, line);
        _ = try q.push(a, &sink.writer, dup);
        count += 1;
        if (count % 3 == 0) {
            if (q.pop()) |item| a.free(item);
        }
    }
    while (q.pop()) |item| a.free(item);
}

fn targetReadInputFrame(a: Allocator, input: []const u8) anyerror!void {
    var sink: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer sink.deinit();
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |line| {
        sink.clearRetainingCapacity();
        if (try claude_p.daemon.protocol.readInputFrame(a, &sink.writer, line)) |frame| {
            switch (frame) {
                .user => |bytes| a.free(bytes),
                .ping, .interrupt => {},
            }
        }
    }
}

fn targetStopScan(a: Allocator, input: []const u8) anyerror!void {
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |line| {
        _ = try claude_p.driver.watchdog.stop_scan.isContinuationRecord(a, line, "done", "Run check");
    }
    var sum = try claude_p.driver.watchdog.stop_scan.synthesizeStopFailureSummary(a, input);
    defer sum.deinit(a);
    if (!sum.is_error or sum.final_text.len == 0) return error.StopFailureInvariant;
}

fn targetStdinAndHookError(a: Allocator, input: []const u8) anyerror!void {
    const cut = input.len / 2;
    const composed = try claude_p.stdin.composePrompt(a, input[0..cut], input[cut..]);
    defer a.free(composed);
    if (!std.mem.endsWith(u8, composed, input[cut..])) return error.ComposePromptSuffix;
    if (try claude_p.hook.extractErrorMessageAlloc(a, input)) |msg| a.free(msg);
}

fn targetArgvAndShellCmd(a: Allocator, input: []const u8) anyerror!void {
    const extra = [_][]const u8{ "--verbose", input };
    const opts: claude_p.Options = .{
        .prompt = "p",
        .model = "opus",
        .allowed_tools = "Read",
        .skip_permissions = true,
        .extra_args = &extra,
    };
    var argv = try claude_p.driver.env.buildArgv(a, "/usr/local/bin/claude", "{\"hooks\":{}}", opts);
    defer argv.deinit(a);
    const cmd = try claude_p.driver.env.buildShellCommandInDir(a, argv.items, "/tmp");
    defer a.free(cmd);
    if (!std.mem.startsWith(u8, cmd, "cd ")) return error.ShellCmdShape;
}

fn targetFinalizerState(a: Allocator, input: []const u8) anyerror!void {
    var fin: claude_p.driver.finalizer.FinalizerState = .{ .allocator = a };
    defer fin.deinit();
    try fin.recordStop(false, "{\"session_id\":\"s-oom\",\"last_assistant_message\":\"answer\"}");
    var fallback = try fin.fallbackStopSummary();
    fallback.deinit(a);
    try fin.recordStop(false, input);
    try fin.recordStop(true, "{\"error\":\"rate limit\"}");
}

fn targetExtractSafePath(a: Allocator, input: []const u8) anyerror!void {
    if (try claude_p.driver.watchdog.stop_scan.extractSafeTranscriptPath(a, input)) |p| a.free(p);
    if (try claude_p.hook.extractTranscriptPath(a, "{\"transcript_path\":\"/tmp/t.jsonl\"}")) |p| a.free(p);
    if (try claude_p.hook.extractSessionId(a, "{\"session_id\":\"s-1\"}")) |s| a.free(s);
    if (try claude_p.hook.extractPrompt(a, "{\"prompt\":\"hello\"}")) |p| a.free(p);
}

const huge_json_pad = repeat("a", 9 * 1024);
const huge_user_frame =
    "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"" ++ huge_json_pad ++ "\"}}";
const huge_hook_payload =
    "{\"session_id\":\"s-big\",\"transcript_path\":\"/tmp/big.jsonl\",\"pad\":\"" ++ huge_json_pad ++ "\"}";
const huge_stop_line =
    "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"" ++ huge_json_pad ++ "\"}]}}";
const huge_extra_settings =
    "{\"env\":{\"BIG\":\"" ++ huge_json_pad ++ "\"}}";

/// Exercises >8 KiB JSON payloads that intentionally spill past every
/// `BufferFirstAllocator` stack buffer into the backing heap allocator.
fn targetStackSpillJson(a: Allocator, _: []const u8) anyerror!void {
    const content = (try claude_p.daemon.parseUserMessageContent(a, huge_user_frame)) orelse
        return error.HugeUserFrameFailed;
    a.free(content);
    const sid = (try claude_p.hook.extractSessionId(a, huge_hook_payload)) orelse
        return error.HugeHookFailed;
    a.free(sid);
    _ = try claude_p.driver.watchdog.stop_scan.isContinuationRecord(a, huge_stop_line, "done", "prompt");
    _ = try claude_p.stream.isForwardable(a, huge_stop_line);
}

fn targetStackSpillSettings(a: Allocator, _: []const u8) anyerror!void {
    const hooks = [_]claude_p.hook.ExtraHook{.{ .event = "Stop", .command = "true" }};
    const json = try claude_p.hook.buildSettingsJson(a, "/tmp/claude-p-big/hook.sh", .{
        .extra_hooks = &hooks,
        .extra_settings_json = huge_extra_settings,
    });
    a.free(json);
}

const Target = struct { name: []const u8, run: *const fn (Allocator, []const u8) anyerror!void };

const targets = [_]Target{
    .{ .name = "args.parse", .run = targetArgs },
    .{ .name = "transcript.parse", .run = targetTranscript },
    .{ .name = "daemon.parseUserMessageContent", .run = targetDaemonFrame },
    .{ .name = "terminal.DecDecoder.feed", .run = targetDec },
    .{ .name = "driver.buildChildEnvFromMap", .run = targetEnv },
    .{ .name = "shell quoting and stripCsi", .run = targetQuote },
    .{ .name = "hook.buildSettingsJson", .run = targetSettings },
    .{ .name = "stream.isForwardable", .run = targetStreamForwardable },
    .{ .name = "emit.emitJson+emitStreamJson", .run = targetEmit },
    .{ .name = "daemon.protocol.LineBuffer", .run = targetLineBuffer },
    .{ .name = "daemon.queue.PromptQueue", .run = targetPromptQueue },
    .{ .name = "daemon.protocol.readInputFrame", .run = targetReadInputFrame },
    .{ .name = "driver.stop_scan", .run = targetStopScan },
    .{ .name = "stdin.composePrompt+hook.error", .run = targetStdinAndHookError },
    .{ .name = "driver.env.buildArgv+shellCmd", .run = targetArgvAndShellCmd },
    .{ .name = "driver.FinalizerState", .run = targetFinalizerState },
    .{ .name = "hook+stop_scan.extractPaths", .run = targetExtractSafePath },
    .{ .name = "stack-spill JSON parsers (>8KiB)", .run = targetStackSpillJson },
    .{ .name = "stack-spill settings JSON (>8KiB)", .run = targetStackSpillSettings },
};

/// Harness directories this process left under the temporary root.
fn harnessLeftovers() !usize {
    var prefix_buf: [64]u8 = undefined;
    const prefix = try std.fmt.bufPrint(&prefix_buf, "claude-p-{d}-", .{std.c.getpid()});
    const tmpdir = platform.getenv("TMPDIR") orelse "";
    var dir = try std.Io.Dir.cwd().openDir(platform.io(), if (tmpdir.len == 0) "/tmp" else tmpdir, .{ .iterate = true });
    defer dir.close(platform.io());
    var count: usize = 0;
    var entries = dir.iterate();
    while (try entries.next(platform.io())) |entry| {
        if (std.mem.startsWith(u8, entry.name, prefix)) count += 1;
    }
    return count;
}

fn createHarness(a: Allocator, hooks: []const claude_p.hook.ExtraHook, input: []const u8) !claude_p.hook.HookHarness {
    const opts: claude_p.hook.CreateOptions = .{ .extra_hooks = hooks, .extra_settings_json = input };
    if (claude_p.hook.createWithOptions(a, opts)) |harness| {
        return harness;
    } else |err| {
        if (err != error.InvalidExtraSettings) return err;
    }
    // Rejected settings create nothing. Fall back so the files do get made.
    return claude_p.hook.createWithOptions(a, .{ .extra_hooks = hooks });
}

/// A failed or finished harness leaves no FIFO, script or directory behind.
/// Runs single-threaded only: it inspects the shared temporary root.
fn targetHarness(a: Allocator, input: []const u8) anyerror!void {
    const hooks = [_]claude_p.hook.ExtraHook{.{ .event = "Stop", .command = "true" }};
    var harness = createHarness(a, &hooks, input) catch |err| {
        if (try harnessLeftovers() != 0) return error.HarnessLeftOnDisk;
        return oomOnly(err);
    };
    harness.deinit();
    if (try harnessLeftovers() != 0) return error.HarnessLeftOnDisk;
}

const oom_targets = targets ++ [_]Target{.{ .name = "hook.createWithOptions", .run = targetHarness }};

/// The chunker must never emit `ESC [ 2 0 1 ~`, checked with an independent recognizer.
fn checkPaste(input: []const u8) !void {
    var chunker: claude_p.driver.PasteChunker = .{ .text = input };
    var chunk: [claude_p.driver.paste_chunk_bytes]u8 = undefined;
    var matched: usize = 0;
    var kept: usize = 0;
    while (chunker.next(&chunk)) |bytes| {
        if (bytes.len == 0 or bytes.len > chunk.len) return error.PasteChunkSize;
        for (bytes) |b| {
            matched = if (b == paste_end[matched]) matched + 1 else if (b == paste_end[0]) 1 else 0;
            if (matched == paste_end.len) return error.PasteMarkerEmitted;
        }
        kept += bytes.len;
    }
    if (kept > input.len) return error.PasteGrew;
    if (std.mem.indexOfScalar(u8, input, 0x1b) == null and kept != input.len) return error.PasteDroppedByte;
}

/// Only a line that starts with the expected nonce may parse.
fn checkHook(input: []const u8) !void {
    const nonce = "0123456789abcdef";
    const line = claude_p.hook.parseLineWithNonce(input, nonce) orelse return;
    if (!std.mem.startsWith(u8, input, nonce ++ "\t")) return error.HookNonceBypass;
    if (line.payload.len > input.len) return error.HookPayloadBounds;
}

const Stats = struct { inputs: u64 = 0, runs: u64 = 0, injected: u64 = 0 };

/// Fail each allocation of `target` in turn until a run completes without one.
fn sweep(backing: Allocator, target: Target, input: []const u8, stats: *Stats) !void {
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = FailingAllocator.init(backing, .{ .fail_index = fail_index });
        const result = target.run(failing.allocator(), input);
        stats.runs += 1;
        if (failing.allocations != failing.deallocations) return error.LeakUnderOom;
        if (!failing.has_induced_failure) return result;
        if (result) |_| {
            return error.SwallowedOutOfMemory;
        } else |err| {
            if (err != error.OutOfMemory) return err;
        }
        stats.injected += 1;
    }
}

fn runOomSweep(a: Allocator, rand: std.Random, inputs: usize, stats: *Stats) !void {
    var input: Input = .{};
    for (0..inputs) |i| {
        if (i < seeds.len) input.set(seeds[i]) else input.mutate(rand, seeds[rand.uintLessThan(usize, seeds.len)]);
        for (oom_targets) |target| sweep(a, target, input.slice(), stats) catch |err| {
            std.debug.print("oom sweep: {s}: {s} on {x}\n", .{ target.name, @errorName(err), input.slice() });
            return err;
        };
        stats.inputs += 1;
    }
}

/// Allocator that fails exactly one allocation, so callers can retry.
const FailOnce = struct {
    backing: Allocator,
    fail_at: usize,
    index: usize = 0,
    failed: bool = false,

    fn allocator(self: *FailOnce) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *FailOnce = @ptrCast(@alignCast(ctx));
        defer self.index += 1;
        if (self.index == self.fail_at) {
            self.failed = true;
            return null;
        }
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *FailOnce = @ptrCast(@alignCast(ctx));
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *FailOnce = @ptrCast(@alignCast(ctx));
        return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *FailOnce = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

/// Tail `path` to EOF, retrying each step after `error.OutOfMemory`.
fn tailerOutput(a: Allocator, out_allocator: Allocator, path: []const u8, cap: usize, retries: *u64) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(out_allocator);
    defer out.deinit();
    var tailer = try claude_p.stream.Tailer.open(a, path);
    defer tailer.deinit();
    tailer.max_partial_bytes = cap;
    while (true) {
        _ = tailer.pump(&out.writer) catch |err| {
            if (err != error.OutOfMemory) return err;
            retries.* += 1;
            continue;
        };
        break;
    }
    while (true) {
        tailer.flushPartial(&out.writer) catch |err| {
            if (err != error.OutOfMemory) return err;
            retries.* += 1;
            continue;
        };
        break;
    }
    return out.toOwnedSlice();
}

fn tailerCase(a: Allocator, path: []const u8, cap: usize, stats: *Stats) !void {
    var clean_retries: u64 = 0;
    const want = try tailerOutput(a, a, path, cap, &clean_retries);
    defer a.free(want);
    var fail_at: usize = 0;
    while (true) : (fail_at += 1) {
        var once: FailOnce = .{ .backing = a, .fail_at = fail_at };
        const got = try tailerOutput(once.allocator(), a, path, cap, &stats.injected);
        defer a.free(got);
        stats.runs += 1;
        if (!std.mem.eql(u8, want, got)) return error.TailerLostOrDuplicatedLine;
        if (!once.failed) return;
    }
}

fn runTailerResilience(a: Allocator, rand: std.Random, inputs: usize, stats: *Stats) !void {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = std.mem.trimEnd(u8, platform.getenv("TMPDIR") orelse "/tmp", "/");
    const path = try std.fmt.bufPrint(&path_buf, "{s}/claude-p-havoc-{d}.jsonl", .{ dir, std.c.getpid() });
    defer std.Io.Dir.deleteFileAbsolute(platform.io(), path) catch |err| std.debug.print("cleanup {s}: {s}\n", .{ path, @errorName(err) });
    var input: Input = .{};
    for (0..inputs) |i| {
        if (i == 0) input.set(seeds[0]) else input.mutate(rand, seeds[0]);
        {
            const file = try std.Io.Dir.createFileAbsolute(platform.io(), path, .{ .truncate = true });
            defer file.close(platform.io());
            // Repeat the document so some cases span several 4096-byte reads.
            for (0..1 + (i % 4) * 4) |_| try file.writeStreamingAll(platform.io(), input.slice());
        }
        for ([_]usize{ claude_p.stream.default_max_partial_bytes, 48 }) |cap| {
            tailerCase(a, path, cap, stats) catch |err| {
                std.debug.print("tailer: {s} with cap {d} on {x}\n", .{ @errorName(err), cap, input.slice() });
                return err;
            };
        }
        stats.inputs += 1;
    }
}

const Shared = struct {
    failed: std.atomic.Value(bool) = .init(false),
    executions: std.atomic.Value(u64) = .init(0),
};

fn havocLoop(shared: *Shared, seed: u64, iterations: usize) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer if (gpa.deinit() != .ok) shared.failed.store(true, .seq_cst);
    const a = gpa.allocator();
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    var input: Input = .{};
    for (0..iterations) |_| {
        input.mutate(rand, seeds[rand.uintLessThan(usize, seeds.len)]);
        const bytes = input.slice();
        for (targets) |target| target.run(a, bytes) catch |err| {
            std.debug.print("havoc: {s} failed with {s} on {x}\n", .{ target.name, @errorName(err), bytes });
            return err;
        };
        checkPaste(bytes) catch |err| {
            std.debug.print("havoc: paste failed with {s} on {x}\n", .{ @errorName(err), bytes });
            return err;
        };
        try checkHook(bytes);
        _ = shared.executions.fetchAdd(targets.len + 2, .monotonic);
    }
}

fn havocWorker(shared: *Shared, seed: u64, iterations: usize) void {
    havocLoop(shared, seed, iterations) catch |err| {
        std.debug.print("havoc worker {d}: {s}\n", .{ seed, @errorName(err) });
        shared.failed.store(true, .seq_cst);
    };
}

fn runHavoc(shared: *Shared, comptime thread_count: usize, seed_base: u64, iterations: usize) !void {
    var threads: [thread_count]std.Thread = undefined;
    var started: usize = 0;
    defer for (threads[0..started]) |thread| thread.join();
    for (&threads, 0..) |*thread, i| {
        thread.* = try std.Thread.spawn(.{}, havocWorker, .{ shared, seed_base +% i, iterations });
        started += 1;
    }
}

const StateHavocCtx = struct {
    state: *claude_p.driver.runtime.SharedState,
    failed: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    produced_bytes: std.atomic.Value(u64) = .init(0),
    ops: std.atomic.Value(u64) = .init(0),
};

fn stateProducer(ctx: *StateHavocCtx, seed: u64, rounds: usize, flip_startup: bool) void {
    const chunks = [_][]const u8{
        "\x1b[6n\x1b[c\x1b[>0c\x1b[18t",
        "\x1b[32mQuick safety check: Is this a project you created?\x1b[0m\r\n",
        "ordinary output line with unicode caf\xc3\xa9 and numbers 12345\r\n",
        "\x1b[>q" ++ repeat("X", 400),
    };
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    for (0..rounds) |i| {
        if (flip_startup and i == rounds / 2) ctx.state.startup_done.store(true, .seq_cst);
        const chunk = chunks[rand.uintLessThan(usize, chunks.len)];
        claude_p.driver.runtime.onZmuxEvent(@ptrCast(ctx.state), .{
            .pane_output = .{ .pane_id = "0", .data = chunk, .offset = 0, .generation = 0 },
        });
        _ = ctx.produced_bytes.fetchAdd(chunk.len, .seq_cst);
        _ = ctx.ops.fetchAdd(1, .monotonic);
    }
}

fn stateConsumer(ctx: *StateHavocCtx) void {
    var screen_buf: [claude_p.driver.runtime.failure_screen_max_bytes]u8 = undefined;
    var last_seen: u64 = 0;
    while (!ctx.done.load(.seq_cst)) {
        const seen = ctx.state.bytes_seen.load(.seq_cst);
        if (seen < last_seen) ctx.failed.store(true, .seq_cst);
        last_seen = seen;

        ctx.state.write_mutex.lock();
        ctx.state.pending_to_pty.clearRetainingCapacity();
        ctx.state.write_mutex.unlock();

        ctx.state.recent_mutex.lock();
        if (ctx.state.recent.items.len > claude_p.driver.runtime.recent_capacity or
            ctx.state.post_start_len > ctx.state.post_start.len)
        {
            ctx.failed.store(true, .seq_cst);
        }
        const src = if (ctx.state.post_start_len > 0)
            ctx.state.post_start[0..ctx.state.post_start_len]
        else
            ctx.state.recent.items;
        const formatted = claude_p.driver.runtime.formatFailureScreen(&screen_buf, src);
        if (formatted.len > screen_buf.len) ctx.failed.store(true, .seq_cst);
        ctx.state.recent_mutex.unlock();

        _ = ctx.ops.fetchAdd(1, .monotonic);
        std.Thread.yield() catch {};
    }
}

fn runSharedStateHavoc(seed: u64, rounds: usize) !u64 {
    var sh: claude_p.driver.runtime.SharedState = .{
        .session = undefined,
        .debug = false,
        .debug_screen = true,
    };
    defer sh.deinitBuffers();

    var ctx: StateHavocCtx = .{ .state = &sh };
    const consumer = try std.Thread.spawn(.{}, stateConsumer, .{&ctx});
    const p1 = try std.Thread.spawn(.{}, stateProducer, .{ &ctx, seed ^ 0x1111, rounds, true });
    const p2 = try std.Thread.spawn(.{}, stateProducer, .{ &ctx, seed ^ 0x2222, rounds, false });
    p1.join();
    p2.join();
    ctx.done.store(true, .seq_cst);
    consumer.join();

    if (ctx.failed.load(.seq_cst)) return error.SharedStateInvariantFailed;
    if (sh.bytes_seen.load(.seq_cst) != ctx.produced_bytes.load(.seq_cst)) return error.SharedStateByteCountMismatch;
    if (sh.recent.items.len > claude_p.driver.runtime.recent_capacity) return error.SharedStateRecentOverflow;
    if (sh.post_start_len > sh.post_start.len) return error.SharedStatePostStartOverflow;
    return ctx.ops.load(.seq_cst);
}

const havoc_threads = 4;

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer std.debug.assert(gpa.deinit() == .ok);
    const a = gpa.allocator();

    var smoke = false;
    var seed: u64 = default_seed;
    var arg_it = try init.minimal.args.iterateAllocator(a);
    defer arg_it.deinit();
    _ = arg_it.next();
    while (arg_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--smoke")) {
            smoke = true;
        } else if (std.mem.startsWith(u8, arg, "--seed=")) {
            seed = try std.fmt.parseInt(u64, arg["--seed=".len..], 0);
        }
    }
    const oom_inputs: usize = if (smoke) 24 else 128;
    const tailer_inputs: usize = if (smoke) 4 else 24;
    const havoc_iterations: usize = if (smoke) 500 else 10000;
    const state_rounds: usize = if (smoke) 300 else 2000;

    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    var oom: Stats = .{};
    try runOomSweep(a, rand, oom_inputs, &oom);
    var tailer: Stats = .{};
    try runTailerResilience(a, rand, tailer_inputs, &tailer);
    var shared: Shared = .{};
    try runHavoc(&shared, havoc_threads, seed ^ 0x4861766f63000000, havoc_iterations);
    if (shared.failed.load(.seq_cst)) return error.HavocFailed;
    const state_ops = try runSharedStateHavoc(seed ^ 0x5374617465000000, state_rounds);

    var buf: [1024]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writerStreaming(platform.io(), &buf);
    const out = &stdout_w.interface;
    try out.print(
        "claude-p havoc: PASS (seed=0x{x})\n" ++
            "  oom sweep: {d} inputs x {d} targets, {d} runs, {d} injected allocation failures, 0 leaks\n",
        .{ seed, oom.inputs, oom_targets.len, oom.runs, oom.injected },
    );
    try out.print(
        "  tailer resilience: {d} transcripts x 2 caps, {d} runs, {d} retried failures, 0 divergences\n",
        .{ tailer.inputs, tailer.runs, tailer.injected },
    );
    try out.print(
        "  havoc: {d} threads x {d} mutated inputs, {d} executions, 0 crashes, 0 leaks\n",
        .{ havoc_threads, havoc_iterations, shared.executions.load(.seq_cst) },
    );
    try out.print(
        "  shared-state concurrency: 3 threads x {d} rounds, {d} locked ops, 0 lost updates, 0 overflows\n",
        .{ state_rounds, state_ops },
    );
    try out.flush();
}
