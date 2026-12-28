//! Microbenchmark and allocation-profiling suite for `claude-p` hot paths.
//!
//! Covers small hot-path operations and 64 KiB scaling workloads across CLI
//! parsing, transcript JSONL parsing, streaming `isForwardable` validation,
//! PTY DEC query scanning, hook/daemon NDJSON framing, bracketed-paste
//! chunking, CSI stripping + startup dialog analysis + failure screens, and
//! settings/result JSON emission.
//!
//! Every workload checks its exact result on every operation (zero-tolerance
//! parity gate), records deterministic per-op heap allocation counts and bytes
//! via a counting allocator, and reports interleaved cold/warm arena samples
//! as mean, p50, p95, p99, IQR ns/op, ops/sec, and MiB/s.
//!
//! Run:
//!   zig build bench -Doptimize=ReleaseFast
//!   zig build bench -Doptimize=ReleaseFast -- --smoke --json
//!   zig build bench -Doptimize=ReleaseFast -- --filter=stream
const std = @import("std");
const claude_p = @import("claude_p");

const BenchStats = struct {
    total_ops: u64,
    mean_ns: f64,
    iqr_ns: f64,
    p50_ns: f64,
    p95_ns: f64,
    p99_ns: f64,
    ops_per_sec: f64,
    mib_per_sec: f64,
};

const BenchResult = struct {
    name: []const u8,
    bytes_per_op: usize,
    allocs_per_op: u64,
    alloc_bytes_per_op: u64,
    cold: BenchStats,
    warm: BenchStats,
};

const BenchConfig = struct {
    warmup_batches: usize,
    measure_batches: usize,
    ops_per_batch: usize,
};

/// Transparent allocator wrapper that counts exact heap allocations and bytes
/// during the untimed profiling pass so timed batches incur zero overhead.
const CountingAllocator = struct {
    backing: std.mem.Allocator,
    allocs: u64 = 0,
    frees: u64 = 0,
    bytes_allocated: u64 = 0,

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.allocs += 1;
        self.bytes_allocated += len;
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (!self.backing.rawResize(memory, alignment, new_len, ret_addr)) return false;
        if (new_len > memory.len) self.bytes_allocated += new_len - memory.len;
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.backing.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        if (new_len > memory.len) self.bytes_allocated += new_len - memory.len;
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.frees += 1;
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

// ---------------------------------------------------------------------------
// Benchmark fixtures (small hot-path + 64 KiB scaling payloads)
// ---------------------------------------------------------------------------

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

const sample_paste = repeat("refactor caf\xc3\xa9 \x1b[201~ then run \xe6\x97\xa5\xe6\x9c\xac tests\n", 64);

const ScalingPayloads = struct {
    transcript_16: []u8,
    transcript_16_turns: u32,
    transcript_256: []u8,
    stream_lines_4k: [][]const u8,
    stream_4k_bytes: usize,
    stream_4k_expected_fwd: usize,
    stream_lines: [][]const u8,
    stream_total_bytes: usize,
    stream_expected_fwd: usize,
    pty_4k: []u8,
    pty_4k_expected_replies: []u8,
    pty_64k: []u8,
    pty_64k_expected_replies: []u8,
    ndjson_64k: []u8,
    ndjson_expected_lines: usize,
    paste_4k: []u8,
    paste_4k_markers: usize,
    paste_64k: []u8,
    paste_64k_markers: usize,
    dialog_8k: []u8,

    fn buildTranscript(allocator: std.mem.Allocator, assistant_count: usize) !struct { buf: []u8, turns: u32 } {
        var t_buf: std.Io.Writer.Allocating = .init(allocator);
        errdefer t_buf.deinit();
        try t_buf.writer.writeAll(
            "{\"type\":\"system\",\"subtype\":\"init\",\"sessionId\":\"sess-scale\",\"uuid\":\"sys-0\"}\n",
        );
        var unique_turns: u32 = 0;
        for (0..assistant_count) |i| {
            if (i % 8 == 7) {
                try t_buf.writer.print(
                    "{{\"type\":\"assistant\",\"uuid\":\"u-{d}\",\"message\":{{\"id\":\"m-{d}\"," ++
                        "\"content\":[{{\"type\":\"text\",\"text\":\"dup\"}}]}}}}\n",
                    .{ i - 1, i - 1 },
                );
            } else {
                unique_turns += 1;
                try t_buf.writer.print(
                    "{{\"type\":\"assistant\",\"uuid\":\"u-{d}\",\"message\":{{\"id\":\"m-{d}\"," ++
                        "\"model\":\"claude-sonnet-4-5\",\"content\":[{{\"type\":\"thinking\"," ++
                        "\"thinking\":\"step {d} analysis\"}},{{\"type\":\"text\",\"text\":" ++
                        "\"Turn {d}: verified parser, PTY framing, and queue bounds cleanly.\"}}]," ++
                        "\"usage\":{{\"input_tokens\":{d},\"output_tokens\":{d},\"cache_read_input_tokens\":64}}}}}}\n",
                    .{ i, i, i, i, 100 + i, 20 + (i % 17) },
                );
            }
        }
        try t_buf.writer.print(
            "{{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"num_turns\":{d}," ++
                "\"total_cost_usd\":0.184,\"duration_api_ms\":9420,\"result\":\"Scale complete.\"}}\n",
            .{unique_turns},
        );
        return .{ .buf = try t_buf.toOwnedSlice(), .turns = unique_turns };
    }

    fn splitStreamLines(allocator: std.mem.Allocator, transcript: []const u8) !struct {
        lines: [][]const u8,
        total_bytes: usize,
        expected_fwd: usize,
    } {
        var line_list: std.ArrayList([]const u8) = .empty;
        errdefer line_list.deinit(allocator);
        var total_bytes: usize = 0;
        var expected_fwd: usize = 0;
        var it = std.mem.tokenizeScalar(u8, transcript, '\n');
        while (it.next()) |ln| {
            try line_list.append(allocator, ln);
            total_bytes += ln.len;
            if (std.mem.indexOf(u8, ln, "\"type\":\"result\"") == null) expected_fwd += 1;
        }
        return .{
            .lines = try line_list.toOwnedSlice(allocator),
            .total_bytes = total_bytes,
            .expected_fwd = expected_fwd,
        };
    }

    fn buildPtyStream(allocator: std.mem.Allocator, target_bytes: usize) !struct { buf: []u8, replies: []u8 } {
        var pty_buf: std.ArrayList(u8) = .empty;
        errdefer pty_buf.deinit(allocator);
        var exp_replies: std.ArrayList(u8) = .empty;
        errdefer exp_replies.deinit(allocator);
        const pty_plain =
            "  src/driver/runtime.zig:42: flushed pending DEC replies to zmux NativeSession PTY cleanly.\r\n" ++
            "\x1b[38;2;217;119;87m❯\x1b[0m Reading transcript JSONL events and verifying invariants...\r\n";
        while (pty_buf.items.len < target_bytes) {
            try pty_buf.appendSlice(allocator, pty_plain);
            if ((pty_buf.items.len / pty_plain.len) % 16 == 0) {
                try pty_buf.appendSlice(allocator, "\x1b[6n\x1b[18t");
                try exp_replies.appendSlice(allocator, "\x1b[1;1R\x1b[8;40;120t");
            }
        }
        const buf = try pty_buf.toOwnedSlice(allocator);
        errdefer allocator.free(buf);
        const replies = try exp_replies.toOwnedSlice(allocator);
        return .{ .buf = buf, .replies = replies };
    }

    fn buildPastePayload(allocator: std.mem.Allocator, target_bytes: usize) !struct { buf: []u8, markers: usize } {
        var paste_buf: std.ArrayList(u8) = .empty;
        errdefer paste_buf.deinit(allocator);
        var markers: usize = 0;
        const paste_unit = "Review caf\xc3\xa9 parser & \xe6\x97\xa5\xe6\x9c\xac UTF-8 boundaries safely.\n";
        while (paste_buf.items.len < target_bytes) {
            try paste_buf.appendSlice(allocator, paste_unit);
            if ((paste_buf.items.len / paste_unit.len) % 8 == 0) {
                try paste_buf.appendSlice(allocator, "\x1b[201~");
                markers += 1;
            }
        }
        return .{ .buf = try paste_buf.toOwnedSlice(allocator), .markers = markers };
    }

    fn init(allocator: std.mem.Allocator) !ScalingPayloads {
        const t16 = try buildTranscript(allocator, 14);
        errdefer allocator.free(t16.buf);
        const t256 = try buildTranscript(allocator, 254);
        errdefer allocator.free(t256.buf);

        const s4k = try splitStreamLines(allocator, t16.buf);
        errdefer allocator.free(s4k.lines);
        const s64k = try splitStreamLines(allocator, t256.buf);
        errdefer allocator.free(s64k.lines);

        const pty4 = try buildPtyStream(allocator, 4 * 1024);
        errdefer {
            allocator.free(pty4.buf);
            allocator.free(pty4.replies);
        }
        const pty64 = try buildPtyStream(allocator, 64 * 1024);
        errdefer {
            allocator.free(pty64.buf);
            allocator.free(pty64.replies);
        }

        // 64 KiB NDJSON stream for daemon LineBuffer framing.
        var nd_buf: std.Io.Writer.Allocating = .init(allocator);
        errdefer nd_buf.deinit();
        var nd_lines: usize = 0;
        while (nd_buf.written().len < 64 * 1024) {
            try nd_buf.writer.print(
                "{{\"type\":\"user\",\"message\":{{\"role\":\"user\",\"content\":" ++
                    "\"Turn {d}: verify formal invariants, benchmarks, and fuzz corpora across src/.\"}}}}\n",
                .{nd_lines},
            );
            nd_lines += 1;
        }
        const ndjson_64k = try nd_buf.toOwnedSlice();
        errdefer allocator.free(ndjson_64k);

        const paste4 = try buildPastePayload(allocator, 4 * 1024);
        errdefer allocator.free(paste4.buf);
        const paste64 = try buildPastePayload(allocator, 64 * 1024);
        errdefer allocator.free(paste64.buf);

        // 8 KiB ANSI-heavy startup dialog screen for stripCsiInto + classify/analyze + formatFailureScreen.
        var dlg_buf: std.ArrayList(u8) = .empty;
        errdefer dlg_buf.deinit(allocator);
        const ansi_banner =
            "\x1b[38;5;214mClaude Code v2.1\x1b[0m \x1b]0;claude-p\x07\x1b[2K" ++
            "Initializing workspace and checking hook configuration...\r\n";
        while (dlg_buf.items.len + 256 < claude_p.driver.recent_capacity) {
            try dlg_buf.appendSlice(allocator, ansi_banner);
        }
        try dlg_buf.appendSlice(
            allocator,
            "\x1b[1mDo you trust this folder?\x1b[0m\r\n" ++
                "\x1b[36m❯\x1b[0m No, exit\r\n" ++
                "  Yes, I trust this folder\r\n",
        );
        const dialog_8k = try dlg_buf.toOwnedSlice(allocator);
        errdefer allocator.free(dialog_8k);

        return .{
            .transcript_16 = t16.buf,
            .transcript_16_turns = t16.turns,
            .transcript_256 = t256.buf,
            .stream_lines_4k = s4k.lines,
            .stream_4k_bytes = s4k.total_bytes,
            .stream_4k_expected_fwd = s4k.expected_fwd,
            .stream_lines = s64k.lines,
            .stream_total_bytes = s64k.total_bytes,
            .stream_expected_fwd = s64k.expected_fwd,
            .pty_4k = pty4.buf,
            .pty_4k_expected_replies = pty4.replies,
            .pty_64k = pty64.buf,
            .pty_64k_expected_replies = pty64.replies,
            .ndjson_64k = ndjson_64k,
            .ndjson_expected_lines = nd_lines,
            .paste_4k = paste4.buf,
            .paste_4k_markers = paste4.markers,
            .paste_64k = paste64.buf,
            .paste_64k_markers = paste64.markers,
            .dialog_8k = dialog_8k,
        };
    }

    fn deinit(self: *ScalingPayloads, allocator: std.mem.Allocator) void {
        allocator.free(self.transcript_16);
        allocator.free(self.transcript_256);
        allocator.free(self.stream_lines_4k);
        allocator.free(self.stream_lines);
        allocator.free(self.pty_4k);
        allocator.free(self.pty_4k_expected_replies);
        allocator.free(self.pty_64k);
        allocator.free(self.pty_64k_expected_replies);
        allocator.free(self.ndjson_64k);
        allocator.free(self.paste_4k);
        allocator.free(self.paste_64k);
        allocator.free(self.dialog_8k);
    }
};

// ---------------------------------------------------------------------------
// Harness engine
// ---------------------------------------------------------------------------

fn percentile(sorted: []const f64, pct: f64) f64 {
    std.debug.assert(sorted.len > 0);
    std.debug.assert(pct >= 0.0 and pct <= 100.0);
    const max_idx: f64 = @floatFromInt(sorted.len - 1);
    const idx: usize = @intFromFloat(@round((pct / 100.0) * max_idx));
    return sorted[@min(idx, sorted.len - 1)];
}

fn summarize(samples: []f64, total_ns: u64, bytes_per_op: usize, cfg: BenchConfig) BenchStats {
    std.mem.sort(f64, samples, {}, std.sort.asc(f64));
    const total_ops: u64 = @as(u64, cfg.measure_batches) * @as(u64, cfg.ops_per_batch);
    const mean_ns = @as(f64, @floatFromInt(total_ns)) / @as(f64, @floatFromInt(total_ops));
    const ops_per_sec = if (mean_ns > 0.0) 1_000_000_000.0 / mean_ns else 0.0;
    const p50 = percentile(samples, 50.0);
    const mib_per_sec = if (bytes_per_op > 0 and p50 > 0.0)
        (@as(f64, @floatFromInt(bytes_per_op)) * 1_000_000_000.0) / (p50 * 1024.0 * 1024.0)
    else
        0.0;

    return .{
        .total_ops = total_ops,
        .mean_ns = mean_ns,
        .p50_ns = p50,
        .p95_ns = percentile(samples, 95.0),
        .iqr_ns = percentile(samples, 75.0) - percentile(samples, 25.0),
        .p99_ns = percentile(samples, 99.0),
        .ops_per_sec = ops_per_sec,
        .mib_per_sec = mib_per_sec,
    };
}

fn runBench(
    allocator: std.mem.Allocator,
    name: []const u8,
    bytes_per_op: usize,
    cfg: BenchConfig,
    ctx: *const ScalingPayloads,
    body: *const fn (std.mem.Allocator, *const ScalingPayloads) anyerror!usize,
) !BenchResult {
    // Untimed exact allocation profile using a fresh CountingAllocator directly.
    var counter: CountingAllocator = .{ .backing = allocator };
    std.mem.doNotOptimizeAway(try body(counter.allocator(), ctx));
    // Not an assert: ReleaseFast, the mode benchmarks use, compiles those out.
    if (counter.allocs != counter.frees) return error.BenchLeak;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    for (0..cfg.warmup_batches * cfg.ops_per_batch) |_| {
        std.mem.doNotOptimizeAway(try body(arena.allocator(), ctx));
        _ = arena.reset(.retain_capacity);
    }

    const samples = try allocator.alloc(f64, cfg.measure_batches * 2);
    defer allocator.free(samples);
    var totals = [_]u64{ 0, 0 };
    for (0..cfg.measure_batches) |batch| {
        for (0..2) |offset| {
            const mode = (batch + offset) % 2;
            _ = arena.reset(.free_all);
            if (mode == 1) {
                std.mem.doNotOptimizeAway(try body(arena.allocator(), ctx));
                _ = arena.reset(.retain_capacity);
            }
            const started = std.Io.Clock.awake.now(platform.io());
            for (0..cfg.ops_per_batch) |_| {
                std.mem.doNotOptimizeAway(try body(arena.allocator(), ctx));
                _ = arena.reset(if (mode == 0) .free_all else .retain_capacity);
            }
            const elapsed: u64 = @intCast(started.durationTo(std.Io.Clock.awake.now(platform.io())).toNanoseconds());
            totals[mode] += elapsed;
            samples[mode * cfg.measure_batches + batch] =
                @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(cfg.ops_per_batch));
        }
    }
    return .{
        .name = name,
        .bytes_per_op = bytes_per_op,
        .allocs_per_op = counter.allocs,
        .alloc_bytes_per_op = counter.bytes_allocated,
        .cold = summarize(samples[0..cfg.measure_batches], totals[0], bytes_per_op, cfg),
        .warm = summarize(samples[cfg.measure_batches..], totals[1], bytes_per_op, cfg),
    };
}

// ---------------------------------------------------------------------------
// 12 Workloads with zero-tolerance parity checks
// ---------------------------------------------------------------------------

fn benchCliFlagParsing(allocator: std.mem.Allocator, _: *const ScalingPayloads) !usize {
    var opts = try claude_p.args.parse(allocator, &sample_argv);
    defer opts.deinit(allocator);
    const rejected = claude_p.args.flags.isRejectedFlag("-pc") and
        claude_p.args.flags.isRejectedFlag("--settings={}") and
        !claude_p.args.flags.isRejectedFlag("--model=opus");
    if (!rejected or opts.passthrough.items.len != 6 or opts.add_dirs.items.len != 1 or
        opts.extra_hooks.items.len != 1) return error.CliParity;
    return opts.passthrough.items.len + opts.add_dirs.items.len + opts.extra_hooks.items.len;
}

fn benchTranscriptJsonlParse(allocator: std.mem.Allocator, _: *const ScalingPayloads) !usize {
    var summary = try claude_p.transcript.parse(allocator, sample_transcript);
    defer summary.deinit(allocator);
    if (summary.is_error or !std.mem.eql(u8, summary.final_text, "All 3 invariants hold with zero regressions.")) {
        return error.TranscriptParity;
    }
    return summary.final_text.len + @as(usize, @intCast(summary.usage.input_tokens));
}

fn benchTranscriptSmall16(allocator: std.mem.Allocator, p: *const ScalingPayloads) !usize {
    var summary = try claude_p.transcript.parseWithOptions(allocator, p.transcript_16, .{ .keep_replay = false });
    defer summary.deinit(allocator);
    if (summary.is_error or summary.num_turns != p.transcript_16_turns or !std.mem.eql(u8, summary.final_text, "Scale complete.")) {
        return error.TranscriptSmallParity;
    }
    return summary.final_text.len + @as(usize, @intCast(summary.usage.input_tokens));
}

fn benchTranscriptLarge256(allocator: std.mem.Allocator, p: *const ScalingPayloads) !usize {
    var summary = try claude_p.transcript.parseWithOptions(allocator, p.transcript_256, .{ .keep_replay = false });
    defer summary.deinit(allocator);
    if (summary.is_error or summary.num_turns != 223 or !std.mem.eql(u8, summary.final_text, "Scale complete.")) {
        return error.TranscriptLargeParity;
    }
    return summary.final_text.len + @as(usize, @intCast(summary.usage.input_tokens));
}

fn benchStreamForwardable4k(allocator: std.mem.Allocator, p: *const ScalingPayloads) !usize {
    var forwarded: usize = 0;
    for (p.stream_lines_4k) |ln| {
        if (try claude_p.stream.isForwardable(allocator, ln)) forwarded += 1;
    }
    if (forwarded != p.stream_4k_expected_fwd) return error.StreamForwardable4kParity;
    return forwarded;
}

fn benchStreamForwardable64k(allocator: std.mem.Allocator, p: *const ScalingPayloads) !usize {
    var forwarded: usize = 0;
    for (p.stream_lines) |ln| {
        if (try claude_p.stream.isForwardable(allocator, ln)) forwarded += 1;
    }
    if (forwarded != p.stream_expected_fwd) return error.StreamForwardableParity;
    return forwarded;
}

fn benchPtyDecFraming(allocator: std.mem.Allocator, _: *const ScalingPayloads) !usize {
    var dec: claude_p.terminal.DecDecoder = .{ .rows = 40, .cols = 120 };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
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

fn benchPtyDec4kStream(allocator: std.mem.Allocator, p: *const ScalingPayloads) !usize {
    var dec: claude_p.terminal.DecDecoder = .{ .rows = 40, .cols = 120 };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try dec.feed(allocator, p.pty_4k, &out);
    if (!std.mem.eql(u8, out.items, p.pty_4k_expected_replies)) return error.Pty4kParity;
    return out.items.len;
}

fn benchPtyDec64kStream(allocator: std.mem.Allocator, p: *const ScalingPayloads) !usize {
    var dec: claude_p.terminal.DecDecoder = .{ .rows = 40, .cols = 120 };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var pos: usize = 0;
    while (pos < p.pty_64k.len) {
        const end = @min(pos + 4096, p.pty_64k.len);
        try dec.feed(allocator, p.pty_64k[pos..end], &out);
        pos = end;
    }
    if (!std.mem.eql(u8, out.items, p.pty_64k_expected_replies)) return error.Pty64kParity;
    return out.items.len;
}

fn benchHookAndDaemonFraming(allocator: std.mem.Allocator, _: *const ScalingPayloads) !usize {
    const ev = claude_p.hook.parseLineWithNonce(sample_hook_line, sample_nonce) orelse
        return error.HookParseFailed;
    const msg = (try claude_p.daemon.protocol.parseUserMessageContent(allocator, sample_daemon_line)) orelse
        return error.DaemonParseFailed;
    defer allocator.free(msg);
    if (ev.event != .stop or !std.mem.eql(u8, msg, "Run check")) return error.FrameParity;
    return ev.payload.len + msg.len;
}

fn benchDaemonLineBuffer64k(allocator: std.mem.Allocator, p: *const ScalingPayloads) !usize {
    var lb: claude_p.daemon.protocol.LineBuffer = .{};
    defer lb.bytes.deinit(allocator);
    var pos: usize = 0;
    var count: usize = 0;
    while (pos < p.ndjson_64k.len) {
        const end = @min(pos + 1024, p.ndjson_64k.len);
        var pending: []const u8 = p.ndjson_64k[pos..end];
        pos = end;
        while (try lb.next(allocator, &pending, false)) |ev| switch (ev) {
            .line => count += 1,
            .oversized => return error.LineBufferOversized,
        };
    }
    if (count != p.ndjson_expected_lines) return error.LineBufferParity;
    return count;
}

fn benchPasteChunker(_: std.mem.Allocator, _: *const ScalingPayloads) !usize {
    var chunker: claude_p.driver.PasteChunker = .{ .text = sample_paste };
    var chunk: [claude_p.driver.paste_chunk_bytes]u8 = undefined;
    var emitted: usize = 0;
    var tildes: usize = 0;
    while (chunker.next(&chunk)) |bytes| {
        emitted += bytes.len;
        tildes += std.mem.count(u8, bytes, "~");
    }
    if (emitted != sample_paste.len - 64 or tildes != 0) return error.PasteParity;
    return emitted;
}

fn benchPasteChunk4k(_: std.mem.Allocator, p: *const ScalingPayloads) !usize {
    var chunker: claude_p.driver.PasteChunker = .{ .text = p.paste_4k };
    var chunk: [claude_p.driver.paste_chunk_bytes]u8 = undefined;
    var emitted: usize = 0;
    while (chunker.next(&chunk)) |bytes| emitted += bytes.len;
    if (emitted != p.paste_4k.len - p.paste_4k_markers) return error.Paste4kParity;
    return emitted;
}

fn benchPasteChunk64k(_: std.mem.Allocator, p: *const ScalingPayloads) !usize {
    var chunker: claude_p.driver.PasteChunker = .{ .text = p.paste_64k };
    var chunk: [claude_p.driver.paste_chunk_bytes]u8 = undefined;
    var emitted: usize = 0;
    while (chunker.next(&chunk)) |bytes| emitted += bytes.len;
    if (emitted != p.paste_64k.len - p.paste_64k_markers) return error.Paste64kParity;
    return emitted;
}

fn benchDialogStripAndClassify(_: std.mem.Allocator, p: *const ScalingPayloads) !usize {
    var stripped_buf: [claude_p.driver.recent_capacity]u8 = undefined;
    const stripped = claude_p.driver.stripCsiInto(&stripped_buf, p.dialog_8k);
    const kind = claude_p.driver.classifyDialog(stripped);
    const analysis = claude_p.driver.analyzeDialog(kind, stripped);
    const action = claude_p.driver.chooseDialogAction(kind, analysis, .none);
    var screen_buf: [claude_p.driver.failure_screen_max_bytes]u8 = undefined;
    const screen = claude_p.driver.formatFailureScreen(&screen_buf, p.dialog_8k);
    if (kind != .trust or action != .move_down or screen.len == 0) return error.DialogParity;
    return stripped.len + screen.len;
}

fn benchEmitAndSettingsJson(allocator: std.mem.Allocator, _: *const ScalingPayloads) !usize {
    const extra = [_]claude_p.hook.ExtraHook{.{ .event = "PostToolUse", .command = "echo ok" }};
    const settings = try claude_p.hook.buildSettingsJson(allocator, "/tmp/claude-p/hook.sh", .{
        .extra_hooks = &extra,
        .extra_settings_json = "{\"cleanupPeriodDays\":7,\"env\":{\"A\":\"1\"}}",
    });
    defer allocator.free(settings);

    const summary: claude_p.transcript.Summary = .{
        .final_text = @constCast("All invariants verified cleanly."),
        .session_id = @constCast("sess-bench-001"),
        .is_error = false,
        .num_turns = 2,
        .total_cost_usd = 0.0124,
        .duration_api_ms = 842,
        .usage = .{ .input_tokens = 2550, .output_tokens = 107, .cache_read_input_tokens = 800 },
        .jsonl_replay = @constCast(sample_transcript),
    };
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try claude_p.emit.emitStreamJson(allocator, &aw.writer, .{ .summary = &summary, .duration_ms = 1200 });
    const written = aw.written();
    if (std.mem.count(u8, written, "\n") != 6 or std.mem.indexOf(u8, settings, "PostToolUse") == null) {
        return error.EmitSettingsParity;
    }
    return settings.len + written.len;
}

fn benchStopScanContinuation(allocator: std.mem.Allocator, _: *const ScalingPayloads) !usize {
    const stop_scan = claude_p.driver.watchdog.stop_scan;
    const l_user = "{\"type\":\"user\",\"message\":{\"content\":\"Audit parser invariants\"}}";
    const l_asst = "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"All 3 invariants hold.\"}]}}";
    const l_hook = "{\"type\":\"system\",\"subtype\":\"stop_hook_summary\",\"preventedContinuation\":true}";
    const c1 = try stop_scan.isContinuationRecord(allocator, l_user, "All 3 invariants hold.", "Audit   parser\ninvariants");
    const c2 = try stop_scan.isContinuationRecord(allocator, l_asst, "All 3 invariants hold.", "Audit parser invariants");
    const c3 = try stop_scan.isContinuationRecord(allocator, l_hook, "All 3 invariants hold.", "Audit parser invariants");
    if (c1 or c2 or !c3) return error.StopScanParity;
    return l_user.len + l_asst.len + l_hook.len;
}

// ---------------------------------------------------------------------------
// Output formatters
// ---------------------------------------------------------------------------

fn printTable(out: *std.Io.Writer, smoke: bool, results: []const BenchResult) !void {
    try out.print(
        "claude-p benchmarks (mode={s}, workloads={d})\n" ++
            "-------------------------------------------------------------------------------------------------------------------------------\n" ++
            "{s:<28} {s:<5} {s:>8} {s:>11} {s:>11} {s:>11} {s:>11} {s:>10} {s:>9} {s:>8} {s:>10}\n" ++
            "-------------------------------------------------------------------------------------------------------------------------------\n",
        .{
            if (smoke) "smoke" else "full",
            results.len,
            "benchmark",
            "arena",
            "ops",
            "mean ns/op",
            "p50 ns/op",
            "p95 ns/op",
            "p99 ns/op",
            "IQR ns/op",
            "MiB/s",
            "allocs",
            "alloc B",
        },
    );
    for (results) |r| {
        inline for (.{ .{ "cold", r.cold }, .{ "warm", r.warm } }) |entry| {
            const label = entry[0];
            const s = entry[1];
            try out.print(
                "{s:<28} {s:<5} {d:>8} {d:>11.1} {d:>11.1} {d:>11.1} {d:>11.1} {d:>10.1} {d:>9.1} {d:>8} {d:>10}\n",
                .{
                    r.name,
                    label,
                    s.total_ops,
                    s.mean_ns,
                    s.p50_ns,
                    s.p95_ns,
                    s.p99_ns,
                    s.iqr_ns,
                    s.mib_per_sec,
                    r.allocs_per_op,
                    r.alloc_bytes_per_op,
                },
            );
        }
    }
}

fn printJson(out: *std.Io.Writer, smoke: bool, results: []const BenchResult) !void {
    var jw = std.json.Stringify{ .writer = out, .options = .{ .whitespace = .indent_2 } };
    try jw.beginObject();
    try jw.objectField("mode");
    try jw.write(if (smoke) "smoke" else "full");
    try jw.objectField("workloads");
    try jw.beginArray();
    for (results) |r| {
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(r.name);
        try jw.objectField("bytes_per_op");
        try jw.write(r.bytes_per_op);
        try jw.objectField("allocs_per_op");
        try jw.write(r.allocs_per_op);
        try jw.objectField("alloc_bytes_per_op");
        try jw.write(r.alloc_bytes_per_op);
        try jw.objectField("cold");
        try jw.write(r.cold);
        try jw.objectField("warm");
        try jw.write(r.warm);
        try jw.endObject();
    }
    try jw.endArray();
    try jw.endObject();
    try out.writeByte('\n');
}

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer {
        const leak = gpa.deinit();
        std.debug.assert(leak == .ok);
    }
    const allocator = gpa.allocator();

    var smoke = false;
    var json_out = false;
    var filter: ?[]const u8 = null;
    var arg_it = try init.minimal.args.iterateAllocator(allocator);
    defer arg_it.deinit();
    _ = arg_it.next();
    while (arg_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--smoke")) {
            smoke = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            json_out = true;
        } else if (std.mem.startsWith(u8, arg, "--filter=")) {
            filter = arg["--filter=".len..];
        }
    }

    var payloads = try ScalingPayloads.init(allocator);
    defer payloads.deinit(allocator);

    const fast_cfg: BenchConfig = if (smoke)
        .{ .warmup_batches = 2, .measure_batches = 8, .ops_per_batch = 50 }
    else
        .{ .warmup_batches = 5, .measure_batches = 30, .ops_per_batch = 250 };

    const med_cfg: BenchConfig = if (smoke)
        .{ .warmup_batches = 2, .measure_batches = 8, .ops_per_batch = 15 }
    else
        .{ .warmup_batches = 4, .measure_batches = 30, .ops_per_batch = 80 };

    const scale_cfg: BenchConfig = if (smoke)
        .{ .warmup_batches = 1, .measure_batches = 6, .ops_per_batch = 4 }
    else
        .{ .warmup_batches = 3, .measure_batches = 20, .ops_per_batch = 12 };

    const pty_cfg: BenchConfig = if (smoke)
        .{ .warmup_batches = 2, .measure_batches = 8, .ops_per_batch = 80 }
    else
        .{ .warmup_batches = 5, .measure_batches = 30, .ops_per_batch = 600 };

    const Workload = struct {
        name: []const u8,
        bytes: usize,
        cfg: BenchConfig,
        run: *const fn (std.mem.Allocator, *const ScalingPayloads) anyerror!usize,
    };

    const workloads = [_]Workload{
        .{ .name = "cli_flag_parsing", .bytes = 240, .cfg = fast_cfg, .run = benchCliFlagParsing },
        .{ .name = "transcript_jsonl_parse", .bytes = sample_transcript.len, .cfg = med_cfg, .run = benchTranscriptJsonlParse },
        .{ .name = "transcript_small_16", .bytes = payloads.transcript_16.len, .cfg = med_cfg, .run = benchTranscriptSmall16 },
        .{ .name = "transcript_large_256", .bytes = payloads.transcript_256.len, .cfg = scale_cfg, .run = benchTranscriptLarge256 },
        .{ .name = "stream_forwardable_4k", .bytes = payloads.stream_4k_bytes, .cfg = med_cfg, .run = benchStreamForwardable4k },
        .{ .name = "stream_forwardable_64k", .bytes = payloads.stream_total_bytes, .cfg = scale_cfg, .run = benchStreamForwardable64k },
        .{ .name = "pty_dec_query_framing", .bytes = sample_pty_stream.len, .cfg = pty_cfg, .run = benchPtyDecFraming },
        .{ .name = "pty_dec_4k_stream", .bytes = payloads.pty_4k.len, .cfg = pty_cfg, .run = benchPtyDec4kStream },
        .{ .name = "pty_dec_64k_stream", .bytes = payloads.pty_64k.len, .cfg = med_cfg, .run = benchPtyDec64kStream },
        .{ .name = "hook_daemon_event_framing", .bytes = sample_hook_line.len + sample_daemon_line.len, .cfg = fast_cfg, .run = benchHookAndDaemonFraming },
        .{ .name = "daemon_line_buffer_64k", .bytes = payloads.ndjson_64k.len, .cfg = med_cfg, .run = benchDaemonLineBuffer64k },
        .{ .name = "paste_chunk_neutralize", .bytes = sample_paste.len, .cfg = pty_cfg, .run = benchPasteChunker },
        .{ .name = "paste_chunk_4k", .bytes = payloads.paste_4k.len, .cfg = pty_cfg, .run = benchPasteChunk4k },
        .{ .name = "paste_chunk_64k", .bytes = payloads.paste_64k.len, .cfg = med_cfg, .run = benchPasteChunk64k },
        .{ .name = "dialog_strip_and_classify", .bytes = payloads.dialog_8k.len, .cfg = med_cfg, .run = benchDialogStripAndClassify },
        .{ .name = "emit_and_settings_json", .bytes = sample_transcript.len, .cfg = med_cfg, .run = benchEmitAndSettingsJson },
        .{ .name = "stop_scan_continuation", .bytes = 247, .cfg = fast_cfg, .run = benchStopScanContinuation },
    };

    var results: std.ArrayList(BenchResult) = .empty;
    defer results.deinit(allocator);
    for (workloads) |w| {
        if (filter == null or std.mem.indexOf(u8, w.name, filter.?) != null) {
            try results.append(allocator, try runBench(allocator, w.name, w.bytes, w.cfg, &payloads, w.run));
        }
    }

    var buf: [8192]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writerStreaming(platform.io(), &buf);
    const out = &stdout_w.interface;
    if (json_out) {
        try printJson(out, smoke, results.items);
    } else {
        try printTable(out, smoke, results.items);
    }
    try out.flush();
}

const repeat = @import("repeat").bytes;

const platform = @import("platform");
