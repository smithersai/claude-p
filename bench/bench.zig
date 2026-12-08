//! Microbenchmark suite for `claude-p` hot paths.
//!
//! Measures CLI flag parsing, JSONL transcript parsing, PTY DEC/XTerm query
//! framing, hook/daemon event framing, and bracketed-paste chunking. Each
//! workload checks its exact result on every operation (zero-tolerance parity
//! gate) and reports interleaved cold/warm arena samples as mean, p50, p95,
//! p99 and IQR ns/op plus ops/sec.
//!
//! Run:
//!   zig build bench -Doptimize=ReleaseFast
//!   zig build bench -- --smoke
const std = @import("std");
const claude_p = @import("claude_p");

const BenchResult = struct {
    name: []const u8,
    total_ops: u64,
    mean_ns: f64,
    iqr_ns: f64,
    p50_ns: f64,
    p95_ns: f64,
    p99_ns: f64,
    ops_per_sec: f64,
};

const BenchConfig = struct {
    warmup_batches: usize,
    measure_batches: usize,
    ops_per_batch: usize,
};

const sample_argv = [_][]const u8{
    "--output-format",
    "stream-json",
    "--verbose",
    "--model=claude-sonnet-4-5",
    "--permission-mode",
    "acceptEdits",
    "--allowedTools",
    "Read",
    "Grep",
    "--disallowed-tools=Bash(rm*)",
    "--add-dir",
    "/tmp/workspace",
    "--mcp-config",
    "mcp.json",
    "--extra-hook",
    "PostToolUse=env A=1 true",
    "--setting-json",
    "{\"cleanupPeriodDays\":7}",
    "--timeout=120",
    "--",
    "Audit the parser and summarize invariants.",
};

const sample_transcript =
    "{\"type\":\"system\",\"subtype\":\"init\",\"sessionId\":\"sess-bench-001\",\"uuid\":\"u0\"}\n" ++
    "{\"type\":\"user\",\"uuid\":\"u1\",\"message\":{\"role\":\"user\",\"content\":\"Audit src/\"}}\n" ++
    "{\"type\":\"assistant\",\"uuid\":\"u2\",\"message\":{\"id\":\"msg_01\",\"model\":\"claude-sonnet-4-5\"," ++
    "\"content\":[{\"type\":\"thinking\",\"thinking\":\"Inspecting modules\"}," ++
    "{\"type\":\"text\",\"text\":\"Inspecting CLI flags and PTY framing.\"}]," ++
    "\"usage\":{\"input_tokens\":1200,\"output_tokens\":45,\"cache_read_input_tokens\":800}}}\n" ++
    "{\"type\":\"assistant\",\"uuid\":\"u2\",\"message\":{\"id\":\"msg_01\",\"model\":\"claude-sonnet-4-5\"," ++
    "\"content\":[{\"type\":\"text\",\"text\":\"Duplicate UUID should be skipped.\"}]}}\n" ++
    "{\"type\":\"assistant\",\"uuid\":\"u3\",\"message\":{\"id\":\"msg_02\",\"model\":\"claude-sonnet-4-5\"," ++
    "\"content\":[{\"type\":\"text\",\"text\":\"All 3 invariants hold with zero regressions.\"}]," ++
    "\"usage\":{\"input_tokens\":1350,\"output_tokens\":62,\"cache_creation_input_tokens\":120}}}\n" ++
    "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"num_turns\":2," ++
    "\"total_cost_usd\":0.0124,\"duration_api_ms\":842," ++
    "\"result\":\"All 3 invariants hold with zero regressions.\"}\n";

const sample_pty_stream =
    "\x1b[?2026h\x1b[2J\x1b[HWelcome to Claude Code\r\n" ++
    "\x1b[c\x1b[>0c\x1b[6n\x1b[>q\x1b[18t" ++
    "\x1b[38;2;217;119;87m❯\x1b[0m Ready for prompt\r\n" ++
    "\x1b[0c\x1b[>c\x1b[6n\x1b[>0q\x1b[18t\x1b[?2026l";

const sample_nonce = "0123456789abcdef";
const sample_hook_line =
    sample_nonce ++ "\tStop\t{\"session_id\":\"sess-bench-001\",\"transcript_path\":\"/tmp/t.jsonl\"," ++
    "\"last_assistant_message\":\"All 3 invariants hold.\"}";
const sample_daemon_line =
    "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"Run check\"}]}}";

fn percentile(sorted: []const f64, pct: f64) f64 {
    std.debug.assert(sorted.len > 0);
    std.debug.assert(pct >= 0.0 and pct <= 100.0);
    const max_idx: f64 = @floatFromInt(sorted.len - 1);
    const idx: usize = @intFromFloat(@round((pct / 100.0) * max_idx));
    return sorted[@min(idx, sorted.len - 1)];
}

fn runBench(
    allocator: std.mem.Allocator,
    name: []const u8,
    cfg: BenchConfig,
    comptime body: fn (std.mem.Allocator) anyerror!usize,
) ![2]BenchResult {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    for (0..cfg.warmup_batches * cfg.ops_per_batch) |_| {
        std.mem.doNotOptimizeAway(try body(arena.allocator()));
        _ = arena.reset(.retain_capacity);
    }

    const samples = try allocator.alloc(f64, cfg.measure_batches * 2);
    defer allocator.free(samples);
    var totals = [_]u64{ 0, 0 };
    for (0..cfg.measure_batches) |batch| {
        for (0..2) |offset| {
            // Alternate pair order. Cold starts with empty allocator storage,
            // warm reuses capacity primed by an untimed operation.
            const mode = (batch + offset) % 2;
            _ = arena.reset(.free_all);
            if (mode == 1) {
                std.mem.doNotOptimizeAway(try body(arena.allocator()));
                _ = arena.reset(.retain_capacity);
            }
            const started = std.Io.Clock.awake.now(platform.io());
            for (0..cfg.ops_per_batch) |_| {
                std.mem.doNotOptimizeAway(try body(arena.allocator()));
                _ = arena.reset(if (mode == 0) .free_all else .retain_capacity);
            }
            const elapsed: u64 = @intCast(started.durationTo(std.Io.Clock.awake.now(platform.io())).toNanoseconds());
            totals[mode] += elapsed;
            samples[mode * cfg.measure_batches + batch] =
                @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(cfg.ops_per_batch));
        }
    }
    return .{
        summarize(name, samples[0..cfg.measure_batches], totals[0], cfg),
        summarize(name, samples[cfg.measure_batches..], totals[1], cfg),
    };
}

fn summarize(name: []const u8, samples: []f64, total_ns: u64, cfg: BenchConfig) BenchResult {
    std.mem.sort(f64, samples, {}, std.sort.asc(f64));
    const total_ops: u64 = @as(u64, cfg.measure_batches) * @as(u64, cfg.ops_per_batch);
    const mean_ns = @as(f64, @floatFromInt(total_ns)) / @as(f64, @floatFromInt(total_ops));
    const ops_per_sec = if (mean_ns > 0.0) 1_000_000_000.0 / mean_ns else 0.0;

    return .{
        .name = name,
        .total_ops = total_ops,
        .mean_ns = mean_ns,
        .p50_ns = percentile(samples, 50.0),
        .p95_ns = percentile(samples, 95.0),
        .iqr_ns = percentile(samples, 75) - percentile(samples, 25),
        .p99_ns = percentile(samples, 99.0),
        .ops_per_sec = ops_per_sec,
    };
}

fn benchCliFlagParsing(allocator: std.mem.Allocator) !usize {
    var opts = try claude_p.args.parse(allocator, &sample_argv);
    defer opts.deinit(allocator);
    const rejected = claude_p.args.flags.isRejectedFlag("-pc") and
        claude_p.args.flags.isRejectedFlag("--settings={}") and
        !claude_p.args.flags.isRejectedFlag("--model=opus");
    if (!rejected or opts.passthrough.items.len != 6 or opts.add_dirs.items.len != 1 or
        opts.extra_hooks.items.len != 1) return error.CliParity;
    return opts.passthrough.items.len + opts.add_dirs.items.len + opts.extra_hooks.items.len;
}

fn benchTranscriptJsonlParse(allocator: std.mem.Allocator) !usize {
    var summary = try claude_p.transcript.parse(allocator, sample_transcript);
    defer summary.deinit(allocator);
    if (summary.is_error or !std.mem.eql(u8, summary.final_text, "All 3 invariants hold with zero regressions.")) return error.TranscriptParity;
    return summary.final_text.len + @as(usize, @intCast(summary.usage.input_tokens));
}

fn benchPtyDecFraming(allocator: std.mem.Allocator) !usize {
    var dec: claude_p.terminal.DecDecoder = .{ .rows = 40, .cols = 120 };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    // Feed in realistic 17-byte PTY read chunks to exercise split-CSI carry paths.
    var pos: usize = 0;
    while (pos < sample_pty_stream.len) {
        const end = @min(pos + 17, sample_pty_stream.len);
        try dec.feed(allocator, sample_pty_stream[pos..end], &out);
        pos = end;
    }
    const replies = "\x1b[?1;2c\x1b[>0;0;0c\x1b[1;1R\x1bP>|claude-p\x1b\\\x1b[8;40;120t";
    if (!std.mem.eql(u8, out.items, repeat(replies, 2))) return error.PtyParity;
    return out.items.len;
}

fn benchHookAndDaemonFraming(allocator: std.mem.Allocator) !usize {
    const ev = claude_p.hook.parseLineWithNonce(sample_hook_line, sample_nonce) orelse
        return error.HookParseFailed;
    const msg = (try claude_p.daemon.protocol.parseUserMessageContent(allocator, sample_daemon_line)) orelse
        return error.DaemonParseFailed;
    defer allocator.free(msg);
    if (ev.event != .stop or !std.mem.eql(u8, msg, "Run check")) return error.FrameParity;
    return ev.payload.len + msg.len;
}

const sample_paste = repeat("refactor caf\xc3\xa9 \x1b[201~ then run \xe6\x97\xa5\xe6\x9c\xac tests\n", 64);

fn benchPasteChunker(allocator: std.mem.Allocator) !usize {
    _ = allocator;
    var chunker: claude_p.driver.PasteChunker = .{ .text = sample_paste };
    var chunk: [claude_p.driver.paste_chunk_bytes]u8 = undefined;
    var emitted: usize = 0;
    var tildes: usize = 0;
    while (chunker.next(&chunk)) |bytes| {
        emitted += bytes.len;
        tildes += std.mem.count(u8, bytes, "~");
    }
    // Parity: each of the 64 embedded end-of-paste markers loses its `~` and nothing else.
    if (emitted != sample_paste.len - 64 or tildes != 0) return error.PasteParity;
    return emitted;
}

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer {
        const leak = gpa.deinit();
        std.debug.assert(leak == .ok);
    }
    const allocator = gpa.allocator();

    var smoke = false;
    var arg_it = try init.minimal.args.iterateAllocator(allocator);
    defer arg_it.deinit();
    _ = arg_it.next();
    while (arg_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--smoke")) smoke = true;
    }

    const cli_cfg: BenchConfig = if (smoke)
        .{ .warmup_batches = 2, .measure_batches = 10, .ops_per_batch = 50 }
    else
        .{ .warmup_batches = 5, .measure_batches = 40, .ops_per_batch = 250 };

    const transcript_cfg: BenchConfig = if (smoke)
        .{ .warmup_batches = 2, .measure_batches = 10, .ops_per_batch = 20 }
    else
        .{ .warmup_batches = 5, .measure_batches = 40, .ops_per_batch = 100 };

    const pty_cfg: BenchConfig = if (smoke)
        .{ .warmup_batches = 2, .measure_batches = 10, .ops_per_batch = 100 }
    else
        .{ .warmup_batches = 5, .measure_batches = 40, .ops_per_batch = 1000 };

    const results = [_][2]BenchResult{
        try runBench(allocator, "cli_flag_parsing", cli_cfg, benchCliFlagParsing),
        try runBench(allocator, "transcript_jsonl_parse", transcript_cfg, benchTranscriptJsonlParse),
        try runBench(allocator, "pty_dec_query_framing", pty_cfg, benchPtyDecFraming),
        try runBench(allocator, "hook_daemon_event_framing", cli_cfg, benchHookAndDaemonFraming),
        try runBench(allocator, "paste_chunk_neutralize", pty_cfg, benchPasteChunker),
    };

    var buf: [4096]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writerStreaming(platform.io(), &buf);
    const out = &stdout_w.interface;
    try out.print(
        "claude-p benchmarks (mode={s})\n" ++
            "--------------------------------------------------------------------------------------------\n" ++
            "{s:<28} {s:<5} {s:>10} {s:>12} {s:>12} {s:>12} {s:>12} {s:>12} {s:>14}\n" ++
            "--------------------------------------------------------------------------------------------\n",
        .{ if (smoke) "smoke" else "full", "benchmark", "arena", "ops", "mean ns/op", "p50 ns/op", "p95 ns/op", "p99 ns/op", "IQR ns/op", "ops/sec" },
    );
    for (results) |pair| {
        for (pair, 0..) |r, mode| {
            try out.print(
                "{s:<28} {s:<5} {d:>10} {d:>12.1} {d:>12.1} {d:>12.1} {d:>12.1} {d:>12.1} {d:>14.0}\n",
                .{ r.name, if (mode == 0) "cold" else "warm", r.total_ops, r.mean_ns, r.p50_ns, r.p95_ns, r.p99_ns, r.iqr_ns, r.ops_per_sec },
            );
        }
    }
    try out.flush();
}

const repeat = @import("repeat").bytes;

const platform = @import("platform");
