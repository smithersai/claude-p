//! Standalone deterministic adversarial fuzzer for `zig build fuzz`.
//!
//! Fuzzes 12 targets with `DebugAllocator` leak detection enabled and
//! independent oracle / TigerStyle invariant assertions on every iteration:
//!   1. Bundled short `-p` flags and rejected flag spellings (`args.flags.isRejectedFlag`)
//!   2. CLI argument parsing (`claude_p.args.parse` + `driver.env.validateOptions`)
//!   3. Child environment sanitization (`driver.env.buildChildEnvFromMap`)
//!   4. Arbitrary JSONL transcript lines (`transcript.parse` / `parseWithOptions`)
//!   5. PTY DEC query chunk-boundary framing and hook FIFO nonce authentication
//!   6. Streaming JSONL classifier (`stream.isForwardable`) vs full `std.json.Value` oracle
//!   7. Daemon NDJSON `LineBuffer` chunk-split invariance and oversized recovery
//!   8. Daemon `PromptQueue` bounded FIFO vs independent reference queue oracle
//!   9. Startup dialog CSI stripping, classification, analysis, action & consent invariants
//!  10. Bounded UTF-8-safe failure screen rendering (`driver.runtime.diag.formatFailureScreen`)
//!  11. Transcript path validation, JSON nesting depth, and `hook.buildSettingsJson` round-trip
//!  12. Output formatters (`emitJson`/`emitStreamJson`), `stdin.composePrompt`, and `stop_scan`
//!
//! Zero crashes, zero panics, zero leaks. Supports `--iterations=<N>` and `--seed=<u64>`.
const std = @import("std");
const claude_p = @import("claude_p");
const platform = @import("platform");

const default_iterations: usize = 3000;
const default_seed: u64 = 0xc1a0de9f02200001;

fn randomByteSlice(rand: std.Random, buf: []u8, max_len: usize) []const u8 {
    std.debug.assert(max_len <= buf.len);
    const len = rand.uintAtMost(usize, max_len);
    rand.bytes(buf[0..len]);
    return buf[0..len];
}

fn randomAsciiSlice(rand: std.Random, buf: []u8, min_len: usize, max_len: usize) []const u8 {
    std.debug.assert(min_len <= max_len and max_len <= buf.len);
    const len = min_len + rand.uintAtMost(usize, max_len - min_len);
    for (buf[0..len]) |*b| {
        b.* = 0x21 + rand.uintLessThan(u8, 94);
    }
    return buf[0..len];
}

fn fuzzBundledAndRejectedFlags(allocator: std.mem.Allocator, rand: std.Random, iters: usize) !void {
    std.debug.assert(iters > 0);
    var val_buf: [64]u8 = undefined;
    for (claude_p.args.rejected_flags) |rf| {
        std.debug.assert(claude_p.args.flags.isRejectedFlag(rf));
        for (0..32) |_| {
            const suffix = randomByteSlice(rand, &val_buf, 32);
            const joined = try std.fmt.allocPrint(allocator, "{s}={s}", .{ rf, suffix });
            defer allocator.free(joined);
            std.debug.assert(claude_p.args.flags.isRejectedFlag(joined));
        }
    }

    var bundle_buf: [16]u8 = undefined;
    const alphabet = "abcdefghijklmnopqrstuvxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ";
    for (0..iters) |_| {
        const blen = 2 + rand.uintAtMost(usize, 10);
        bundle_buf[0] = '-';
        var has_p = false;
        for (1..blen + 1) |i| {
            const c = alphabet[rand.uintLessThan(usize, alphabet.len)];
            bundle_buf[i] = c;
            if (c == 'p') has_p = true;
        }
        const bare = bundle_buf[0 .. blen + 1];
        std.debug.assert(claude_p.args.flags.isRejectedFlag(bare) == has_p);

        const val = randomAsciiSlice(rand, &val_buf, 0, 16);
        const with_eq = try std.fmt.allocPrint(allocator, "{s}={s}", .{ bare, val });
        defer allocator.free(with_eq);
        std.debug.assert(claude_p.args.flags.isRejectedFlag(with_eq) == has_p);
    }
}

fn fuzzCliArgs(allocator: std.mem.Allocator, rand: std.Random, iters: usize) !void {
    std.debug.assert(iters > 0);
    const corpus = [_][]const u8{
        "claude-p",                       "daemon",
        "--model",                        "--model=opus",
        "--output-format",                "json",
        "stream-json",                    "--verbose",
        "--allowedTools",                 "--disallowed-tools",
        "--add-dir",                      "--mcp-config",
        "--extra-hook",                   "Stop=true",
        "--setting-json",                 "{}",
        "--timeout",                      "42",
        "-p",                             "-pc",
        "-cp",                            "--print",
        "--settings={}",                  "--bare",
        "--safe-mode",                    "--max-turns=3",
        "--fallback-model=haiku",         "--",
        "-r",                             "-c",
        "--dangerously-skip-permissions", "--cwd=/tmp",
        "prompt text",
    };

    var tok_storage: [16][48]u8 = undefined;
    var argv_buf: [16][]const u8 = undefined;

    for (0..iters) |_| {
        const count = rand.uintAtMost(usize, 15);
        for (0..count) |i| {
            if (rand.uintLessThan(u8, 4) < 3) {
                argv_buf[i] = corpus[rand.uintLessThan(usize, corpus.len)];
            } else {
                argv_buf[i] = randomByteSlice(rand, &tok_storage[i], 40);
            }
        }
        var opts = claude_p.args.parse(allocator, argv_buf[0..count]) catch continue;
        defer opts.deinit(allocator);

        const driver_opts: claude_p.Options = .{
            .prompt = opts.prompt orelse "fuzz",
            .max_turns = opts.max_turns,
            .fallback_model = opts.fallback_model,
            .extra_args = opts.passthrough.items,
        };
        std.debug.assert(opts.max_turns == null and opts.fallback_model == null);
        claude_p.driver.env.validateOptions(driver_opts) catch {};
    }
}

fn fuzzEnvSanitization(allocator: std.mem.Allocator, rand: std.Random, iters: usize) !void {
    std.debug.assert(iters > 0);
    const forbidden_exact = [_][]const u8{
        "CLAUDECODE",                "AI_AGENT",
        "CLAUDE_CODE_ENTRYPOINT",    "CLAUDE_CODE_SSE_PORT",
        "CLAUDE_CODE_CHILD_SESSION", "CLAUDE_CODE_SESSION_ID",
        "CLAUDE_P_FIFO",
    };
    const forbidden_prefixes = [_][]const u8{
        "CLAUDE_CODE_SESSION_",
        "CLAUDE_CODE_PARENT_",
        "CLAUDE_CODE_SUBAGENT_",
    };
    const safe_keys = [_][]const u8{
        "PATH",
        "HOME",
        "ANTHROPIC_API_KEY",
        "USER",
        "CLAUDE_CUSTOM_FLAG",
        "SMITHERS_RUN_ID",
    };

    var key_buf: [64]u8 = undefined;
    var val_buf: [64]u8 = undefined;

    for (0..iters) |_| {
        var env_map = std.process.Environ.Map.init(allocator);
        defer env_map.deinit();

        for (forbidden_exact) |k| {
            if (rand.boolean()) try env_map.put(k, randomAsciiSlice(rand, &val_buf, 1, 16));
        }
        for (forbidden_prefixes) |pre| {
            if (rand.boolean()) {
                const suffix = randomAsciiSlice(rand, &key_buf, 1, 12);
                for (key_buf[0..suffix.len]) |*c| {
                    if (c.* == '=') c.* = '_';
                }
                const full_k = try std.fmt.allocPrint(allocator, "{s}{s}", .{ pre, suffix });
                defer allocator.free(full_k);
                try env_map.put(full_k, "leaked");
            }
        }
        if (rand.boolean()) try env_map.put("TERM", randomAsciiSlice(rand, &val_buf, 1, 16));
        if (rand.boolean()) try env_map.put("CLAUDE_CODE_FORCE_SESSION_PERSISTENCE", "custom");

        var expected_safe: [safe_keys.len]bool = @splat(false);
        for (safe_keys, 0..) |k, idx| {
            if (rand.boolean()) {
                expected_safe[idx] = true;
                try env_map.put(k, "safe_val");
            }
        }

        var child = try claude_p.driver.env.buildChildEnvFromMap(allocator, &env_map, "/tmp/ignored.fifo");
        defer claude_p.driver.env.freeChildEnv(allocator, &child);

        var term_count: usize = 0;
        var persistence_count: usize = 0;
        var seen_safe: [safe_keys.len]bool = @splat(false);

        for (child.items) |entry| {
            const eq = std.mem.indexOfScalar(u8, entry, '=') orelse unreachable;
            const k = entry[0..eq];
            const v = entry[eq + 1 ..];

            std.debug.assert(!claude_p.driver.env.shouldStripChildEnv(k));
            std.debug.assert(!std.mem.eql(u8, k, "CLAUDE_P_FIFO"));

            if (std.mem.eql(u8, k, "TERM")) {
                std.debug.assert(std.mem.eql(u8, v, "xterm-256color"));
                term_count += 1;
            }
            if (std.mem.eql(u8, k, "CLAUDE_CODE_FORCE_SESSION_PERSISTENCE")) {
                persistence_count += 1;
            }
            for (safe_keys, 0..) |sk, idx| {
                if (std.mem.eql(u8, k, sk)) {
                    std.debug.assert(std.mem.eql(u8, v, "safe_val"));
                    seen_safe[idx] = true;
                }
            }
        }
        std.debug.assert(term_count == 1);
        std.debug.assert(persistence_count == 1);
        for (safe_keys, 0..) |_, idx| {
            std.debug.assert(seen_safe[idx] == expected_safe[idx]);
        }
    }
}

fn fuzzTranscriptJsonl(allocator: std.mem.Allocator, rand: std.Random, iters: usize) !void {
    std.debug.assert(iters > 0);
    const templates = [_][]const u8{
        "{\"type\":\"assistant\",\"uuid\":\"a1\",\"message\":{\"id\":\"m1\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}}",
        "{\"type\":\"assistant\",\"isApiErrorMessage\":true,\"message\":{\"model\":\"<synthetic>\",\"content\":[]}}",
        "{\"type\":\"result\",\"subtype\":\"error_max_turns\",\"errors\":[\"e1\",\"e2\"],\"total_cost_usd\":1e309}",
        "{\"type\":\"result\",\"is_error\":false,\"result\":\"done\",\"usage\":{\"input_tokens\":5,\"output_tokens\":2}}",
        "{\"type\":\"system\",\"sessionId\":\"s1\"}",
        "{\"broken\":",
        "[]",
        "null",
    };

    var raw_buf: [512]u8 = undefined;
    var doc: std.ArrayList(u8) = .empty;
    defer doc.deinit(allocator);

    for (0..iters) |_| {
        doc.clearRetainingCapacity();
        const line_count = 1 + rand.uintAtMost(usize, 6);
        for (0..line_count) |_| {
            if (rand.boolean()) {
                const tpl = templates[rand.uintLessThan(usize, templates.len)];
                try doc.appendSlice(allocator, tpl);
                if (rand.uintLessThan(u8, 3) == 0 and doc.items.len > 0) {
                    const pos = rand.uintLessThan(usize, doc.items.len);
                    doc.items[pos] = rand.int(u8);
                }
            } else {
                const noise = randomByteSlice(rand, &raw_buf, 160);
                try doc.appendSlice(allocator, noise);
            }
            try doc.append(allocator, '\n');
        }

        var summary = claude_p.transcript.parse(allocator, doc.items) catch continue;
        summary.deinit(allocator);

        var summary_opts = claude_p.transcript.parseWithOptions(allocator, doc.items, .{
            .keep_replay = rand.boolean(),
            .stop_text = if (rand.boolean()) "hi" else null,
        }) catch continue;
        summary_opts.deinit(allocator);
    }
}

fn fuzzPtyAndHookFraming(allocator: std.mem.Allocator, rand: std.Random, iters: usize) !void {
    std.debug.assert(iters > 0);
    const expected_nonce = "0123456789abcdef";
    const bad_nonce = "fedcba9876543210";
    var stream_buf: [256]u8 = undefined;

    for (0..iters) |_| {
        const len = rand.uintAtMost(usize, 200);
        for (stream_buf[0..len]) |*b| {
            const pick = rand.uintLessThan(u8, 12);
            b.* = switch (pick) {
                0 => 0x1b,
                1 => '[',
                2 => '>',
                3 => 'c',
                4 => 'n',
                5 => 'q',
                6 => 't',
                7 => '0',
                8 => '6',
                9 => '1',
                10 => '8',
                else => rand.int(u8),
            };
        }
        const data = stream_buf[0..len];

        var whole_dec: claude_p.terminal.DecDecoder = .{ .rows = 40, .cols = 120 };
        var whole_out: std.ArrayList(u8) = .empty;
        defer whole_out.deinit(allocator);
        try whole_dec.feed(allocator, data, &whole_out);

        var split_dec: claude_p.terminal.DecDecoder = .{ .rows = 40, .cols = 120 };
        var split_out: std.ArrayList(u8) = .empty;
        defer split_out.deinit(allocator);
        var pos: usize = 0;
        while (pos < data.len) {
            const step = 1 + rand.uintAtMost(usize, 7);
            const end = @min(pos + step, data.len);
            try split_dec.feed(allocator, data[pos..end], &split_out);
            pos = end;
        }
        std.debug.assert(std.mem.eql(u8, whole_out.items, split_out.items));

        const forged = try std.fmt.allocPrint(allocator, "{s}\tStop\t{s}", .{ bad_nonce, data });
        defer allocator.free(forged);
        std.debug.assert(claude_p.hook.parseLineWithNonce(forged, expected_nonce) == null);
    }
}

fn referenceIsForwardable(allocator: std.mem.Allocator, line: []const u8) !bool {
    if (line.len == 0) return false;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, line, .{
        .parse_numbers = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    if (parsed.value.object.get("type")) |tval| {
        if (tval == .string and std.mem.eql(u8, tval.string, "result")) return false;
    }
    return true;
}

fn fuzzStreamIsForwardable(allocator: std.mem.Allocator, rand: std.Random, iters: usize) !void {
    std.debug.assert(iters > 0);
    const keys = [_][]const u8{
        "type", "ty\\u0070e", "message", "a",   "b",   "c",      "d",   "e",
        "f",    "g",          "h",       "k1",  "k2",  "k3",     "k4",  "k5",
        "k6",   "k7",         "k8",      "k9",  "k10", "k11",    "k12", "k13",
        "k14",  "k15",        "k16",     "k17", "k18", "nested",
    };
    const vals = [_][]const u8{
        "\"assistant\"",
        "\"result\"",
        "\"res\\u0075lt\"",
        "\"user\"",
        "\"system\"",
        "123456789012345678901234567890",
        "true",
        "false",
        "null",
        "[1,{\"type\":\"result\"},\"x\"]",
        "{\"type\":\"result\",\"a\":1}",
        "{\"dup\":1,\"dup\":2}",
        "{\"x\":\"a\\nb\\u0041\"}",
    };

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var raw_buf: [128]u8 = undefined;

    for (0..iters) |_| {
        buf.clearRetainingCapacity();
        switch (rand.uintLessThan(u8, 4)) {
            0, 1 => {
                try buf.append(allocator, '{');
                const field_count = rand.uintAtMost(usize, 22);
                for (0..field_count) |fi| {
                    if (fi > 0) try buf.append(allocator, ',');
                    const k = keys[rand.uintLessThan(usize, keys.len)];
                    const v = vals[rand.uintLessThan(usize, vals.len)];
                    try buf.append(allocator, '"');
                    try buf.appendSlice(allocator, k);
                    try buf.appendSlice(allocator, "\":");
                    try buf.appendSlice(allocator, v);
                }
                try buf.append(allocator, '}');
                if (rand.uintLessThan(u8, 5) == 0 and buf.items.len > 0) {
                    const pos = rand.uintLessThan(usize, buf.items.len);
                    buf.items[pos] = rand.int(u8);
                }
            },
            2 => {
                const depth = 1 + rand.uintAtMost(usize, 10);
                for (0..depth) |_| try buf.appendSlice(allocator, "{\"k\":");
                try buf.appendSlice(allocator, "{\"type\":\"assistant\"}");
                for (0..depth) |_| try buf.append(allocator, '}');
            },
            else => {
                try buf.appendSlice(allocator, randomByteSlice(rand, &raw_buf, 96));
            },
        }
        const expected = try referenceIsForwardable(allocator, buf.items);
        const actual = try claude_p.stream.isForwardable(allocator, buf.items);
        std.debug.assert(actual == expected);
    }
}

fn fuzzDaemonLineBuffer(allocator: std.mem.Allocator, rand: std.Random, iters: usize) !void {
    std.debug.assert(iters > 0);
    var doc: std.ArrayList(u8) = .empty;
    defer doc.deinit(allocator);
    var got_lines: std.ArrayList([]u8) = .empty;
    defer {
        for (got_lines.items) |l| allocator.free(l);
        got_lines.deinit(allocator);
    }
    var ref_lines: std.ArrayList([]const u8) = .empty;
    defer ref_lines.deinit(allocator);

    for (0..iters) |_| {
        doc.clearRetainingCapacity();
        for (got_lines.items) |l| allocator.free(l);
        got_lines.clearRetainingCapacity();
        ref_lines.clearRetainingCapacity();

        const len = rand.uintAtMost(usize, 256);
        for (0..len) |_| {
            const b: u8 = if (rand.uintLessThan(u8, 12) == 0) '\n' else 'a' + rand.uintLessThan(u8, 26);
            try doc.append(allocator, b);
        }

        var start: usize = 0;
        for (doc.items, 0..) |b, idx| {
            if (b == '\n') {
                try ref_lines.append(allocator, doc.items[start..idx]);
                start = idx + 1;
            }
        }
        if (start < doc.items.len) try ref_lines.append(allocator, doc.items[start..]);

        var lb: claude_p.daemon.protocol.LineBuffer = .{};
        defer lb.bytes.deinit(allocator);
        var pos: usize = 0;
        while (pos < doc.items.len) {
            const step = 1 + rand.uintAtMost(usize, 19);
            const end = @min(pos + step, doc.items.len);
            var chunk: []const u8 = doc.items[pos..end];
            pos = end;
            while (try lb.next(allocator, &chunk, false)) |ev| {
                switch (ev) {
                    .line => |l| try got_lines.append(allocator, try allocator.dupe(u8, l)),
                    .oversized => unreachable,
                }
            }
        }
        var empty: []const u8 = "";
        while (try lb.next(allocator, &empty, true)) |ev| {
            switch (ev) {
                .line => |l| try got_lines.append(allocator, try allocator.dupe(u8, l)),
                .oversized => unreachable,
            }
        }

        std.debug.assert(got_lines.items.len == ref_lines.items.len);
        for (got_lines.items, ref_lines.items) |g, r| {
            std.debug.assert(std.mem.eql(u8, g, r));
        }
    }
}

fn fuzzDaemonPromptQueue(allocator: std.mem.Allocator, rand: std.Random, iters: usize) !void {
    std.debug.assert(iters > 0);
    const max_p = claude_p.daemon.protocol.max_queued_prompts;
    const max_b = claude_p.daemon.protocol.max_queued_bytes;

    var sink: std.Io.Writer.Allocating = .init(allocator);
    defer sink.deinit();

    var ref: std.ArrayList([]u8) = .empty;
    defer {
        for (ref.items) |b| allocator.free(b);
        ref.deinit(allocator);
    }

    const trials = @max(iters / 10, 1);
    for (0..trials) |_| {
        var q: claude_p.daemon.queue.PromptQueue = .{};
        defer q.deinit(allocator);
        for (ref.items) |b| allocator.free(b);
        ref.clearRetainingCapacity();
        var ref_bytes: usize = 0;

        const ops = 20 + rand.uintAtMost(usize, 120);
        for (0..ops) |_| {
            if (rand.uintLessThan(u8, 3) < 2) {
                const sz = 1 + rand.uintAtMost(usize, 96);
                const buf = try allocator.alloc(u8, sz);
                rand.bytes(buf);
                const copy = try allocator.dupe(u8, buf);

                const should_accept = ref.items.len < max_p and sz <= max_b - ref_bytes;
                sink.clearRetainingCapacity();
                const accepted = try q.push(allocator, &sink.writer, buf);
                std.debug.assert(accepted == should_accept);
                if (accepted) {
                    try ref.append(allocator, copy);
                    ref_bytes += sz;
                    std.debug.assert(sink.written().len == 0);
                } else {
                    allocator.free(copy);
                    std.debug.assert(std.mem.indexOf(u8, sink.written(), "queue_full") != null);
                }
            } else {
                const popped = q.pop();
                if (ref.items.len == 0) {
                    std.debug.assert(popped == null);
                } else {
                    const expected = ref.orderedRemove(0);
                    defer allocator.free(expected);
                    ref_bytes -= expected.len;
                    const actual = popped.?;
                    defer allocator.free(actual);
                    std.debug.assert(std.mem.eql(u8, actual, expected));
                }
            }
            std.debug.assert(q.len() == ref.items.len);
            std.debug.assert(q.bytes == ref_bytes);
            std.debug.assert(q.len() <= max_p);
            std.debug.assert(q.bytes <= max_b);
        }
    }
}

fn fuzzDialogPipeline(rand: std.Random, iters: usize) void {
    std.debug.assert(iters > 0);
    const dialog = claude_p.driver.dialog;
    const fragments = [_][]const u8{
        "\x1b[32m",                                                            "\x1b[0m",
        "\x1b]0;title\x07",                                                    "\x1bP1$r\x1b\\",
        "Quick safety check: Is this a project you created or one you trust?", "WARNING: Claude Code running in Bypass Permissions mode",
        "Loading development channels",                                        "\xe2\x9d\xaf 1. Yes, I trust this folder",
        "\xe2\x9d\xaf 2. No, exit",                                            "\xe2\x9d\xaf 1. No, exit\n2. Yes, I accept",
        "\xe2\x9d\xaf 1. I am using this for local development",               "2. Exit",
        "? for shortcuts",                                                     "plain text without escapes",
    };

    var raw_buf: [512]u8 = undefined;
    var strip1: [512]u8 = undefined;
    var strip2: [512]u8 = undefined;

    const default_opts: claude_p.Options = .{ .prompt = "fuzz" };
    std.debug.assert(dialog.dialogConfirmAllowed(default_opts, .trust));
    std.debug.assert(!dialog.dialogConfirmAllowed(default_opts, .bypass_permissions));
    std.debug.assert(!dialog.dialogConfirmAllowed(default_opts, .dev_channels));

    for (0..iters) |_| {
        var len: usize = 0;
        const pieces = 1 + rand.uintAtMost(usize, 5);
        for (0..pieces) |_| {
            const frag = fragments[rand.uintLessThan(usize, fragments.len)];
            if (len + frag.len + 1 > raw_buf.len) break;
            @memcpy(raw_buf[len..][0..frag.len], frag);
            len += frag.len;
            raw_buf[len] = '\n';
            len += 1;
        }
        const input = raw_buf[0..len];

        const s1 = dialog.stripCsiInto(&strip1, input);
        std.debug.assert(s1.len <= input.len);
        std.debug.assert(std.mem.indexOfScalar(u8, s1, 0x1b) == null);
        const s2 = dialog.stripCsiInto(&strip2, s1);
        std.debug.assert(std.mem.eql(u8, s1, s2));

        const kind = dialog.classifyDialog(input);
        const analysis = dialog.analyzeDialog(kind, input);
        const last_actions = [_]dialog.DialogAction{
            .none, .confirm, .move_up, .move_down, .{ .digit = '2' }, .settled,
        };
        const last = last_actions[rand.uintLessThan(usize, last_actions.len)];
        const act = dialog.chooseDialogAction(kind, analysis, last);
        if (kind == .none or analysis.selection == .unknown) std.debug.assert(act == .none);
        if (analysis.selection == .negative) std.debug.assert(act != .confirm);
        if (kind != .none and analysis.selection == .affirmative) std.debug.assert(act == .confirm);

        _ = dialog.decideDialog(kind, last, input, input, rand.uintAtMost(u64, 16), rand.intRangeAtMost(i64, 0, 3000));
    }
}

fn fuzzFailureScreen(rand: std.Random, iters: usize) void {
    std.debug.assert(iters > 0);
    const diag = claude_p.driver.runtime.diag;
    var raw_buf: [2048]u8 = undefined;
    var out_buf: [diag.failure_screen_max_bytes]u8 = undefined;

    for (0..iters) |_| {
        const len = rand.uintAtMost(usize, raw_buf.len);
        for (raw_buf[0..len]) |*b| {
            b.* = switch (rand.uintLessThan(u8, 10)) {
                0 => 0x1b,
                1 => '[',
                2 => '\n',
                3 => '\r',
                4 => '\t',
                5 => 0x00,
                6 => 0x7f,
                7 => 0xc3,
                8 => 0xa9,
                else => rand.int(u8),
            };
        }
        const screen = diag.formatFailureScreen(&out_buf, raw_buf[0..len]);
        std.debug.assert(screen.len <= diag.failure_screen_max_bytes);
        std.debug.assert(std.mem.count(u8, screen, "\n") < diag.failure_screen_max_lines);
        for (screen) |b| {
            if (b != '\n') std.debug.assert(b >= 0x20 and b != 0x7f);
        }
    }
}

fn referenceValidatePath(path: []const u8) bool {
    if (path.len == 0 or path[0] != '/') return false;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

fn fuzzPathAndSettings(allocator: std.mem.Allocator, rand: std.Random, iters: usize) !void {
    std.debug.assert(iters > 0);
    const segs = [_][]const u8{ "", "tmp", "a", "..", "...", ".hidden", "foo.jsonl", "a\x00b" };
    var pbuf: std.ArrayList(u8) = .empty;
    defer pbuf.deinit(allocator);

    for (0..iters) |_| {
        pbuf.clearRetainingCapacity();
        if (rand.boolean()) try pbuf.append(allocator, '/');
        const count = rand.uintAtMost(usize, 6);
        for (0..count) |i| {
            if (i > 0) try pbuf.append(allocator, '/');
            try pbuf.appendSlice(allocator, segs[rand.uintLessThan(usize, segs.len)]);
        }
        std.debug.assert(claude_p.transcript.validateTranscriptPath(pbuf.items) == referenceValidatePath(pbuf.items));
    }

    const extra_samples = [_]?[]const u8{
        null,
        "{}",
        "{\"env\":{\"FOO\":\"bar\"},\"model\":\"sonnet\"}",
        "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"echo hi\"}]}]}}",
        "{\"disableAllHooks\":true}",
        "{\"a\":[[[[[1]]]]]}",
        "not json",
    };
    const depth_alpha = "{}[]\"\\abc,: ";
    var dbuf: [128]u8 = undefined;
    for (0..@max(iters / 2, 1)) |_| {
        const dlen = rand.uintAtMost(usize, dbuf.len);
        for (dbuf[0..dlen]) |*b| b.* = depth_alpha[rand.uintLessThan(usize, depth_alpha.len)];
        std.debug.assert(claude_p.hook.settings.jsonNestingDepth(dbuf[0..dlen]) <= dlen);

        const sample = extra_samples[rand.uintLessThan(usize, extra_samples.len)];
        const extra_hooks = [_]claude_p.hook.ExtraHook{.{ .event = "Stop", .command = "true" }};
        const opts: claude_p.hook.CreateOptions = .{
            .extra_hooks = if (rand.boolean()) &extra_hooks else &.{},
            .extra_settings_json = sample,
        };
        const json = claude_p.hook.buildSettingsJson(allocator, "/tmp/claude-p-fuzz/hook.sh", opts) catch continue;
        defer allocator.free(json);
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
        defer parsed.deinit();
        std.debug.assert(parsed.value == .object);
        std.debug.assert(parsed.value.object.get("hooks") != null);
    }
}

fn fuzzEmitStdinStopScan(allocator: std.mem.Allocator, rand: std.Random, iters: usize) !void {
    std.debug.assert(iters > 0);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var text_buf: [96]u8 = undefined;
    var sid_buf: [32]u8 = undefined;

    for (0..@max(iters / 2, 1)) |_| {
        const text = randomAsciiSlice(rand, &text_buf, 0, 64);
        const sid = randomAsciiSlice(rand, &sid_buf, 0, 24);
        const cost: f64 = switch (rand.uintLessThan(u8, 4)) {
            0 => 0.0123,
            1 => std.math.nan(f64),
            2 => std.math.inf(f64),
            else => -std.math.inf(f64),
        };
        const summary: claude_p.transcript.Summary = .{
            .session_id = @constCast(sid),
            .final_text = @constCast(text),
            .is_error = rand.boolean(),
            .total_cost_usd = cost,
            .jsonl_replay = @constCast("{\"type\":\"assistant\",\"message\":{}}\n{\"type\":\"result\"}\n"),
        };

        out.clearRetainingCapacity();
        try claude_p.emit.emitJson(allocator, &out.writer, .{
            .summary = &summary,
            .duration_ms = rand.int(u32),
        });
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, out.written(), .{});
        defer parsed.deinit();
        std.debug.assert(parsed.value == .object);

        out.clearRetainingCapacity();
        try claude_p.emit.emitStreamJson(allocator, &out.writer, .{
            .summary = &summary,
            .duration_ms = rand.int(u32),
        });
        var lines = std.mem.tokenizeScalar(u8, out.written(), '\n');
        var line_count: usize = 0;
        while (lines.next()) |ln| {
            var lp = try std.json.parseFromSlice(std.json.Value, allocator, ln, .{});
            defer lp.deinit();
            std.debug.assert(lp.value == .object);
            line_count += 1;
        }
        std.debug.assert(line_count == 2);

        const composed = try claude_p.stdin.composePrompt(allocator, text, sid);
        defer allocator.free(composed);
        std.debug.assert(std.mem.endsWith(u8, composed, sid));

        _ = try claude_p.driver.watchdog.stop_scan.isContinuationRecord(allocator, text, "done", "prompt");
        var fail_sum = try claude_p.driver.watchdog.stop_scan.synthesizeStopFailureSummary(allocator, text);
        defer fail_sum.deinit(allocator);
        std.debug.assert(fail_sum.is_error and fail_sum.final_text.len > 0);
    }
}

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer {
        const leak = gpa.deinit();
        std.debug.assert(leak == .ok);
    }
    const allocator = gpa.allocator();

    var iters: usize = default_iterations;
    var seed: u64 = default_seed;
    var arg_it = try init.minimal.args.iterateAllocator(allocator);
    defer arg_it.deinit();
    _ = arg_it.next();
    while (arg_it.next()) |arg| {
        if (std.mem.startsWith(u8, arg, "--iterations=")) {
            iters = try std.fmt.parseInt(usize, arg["--iterations=".len..], 10);
        } else if (std.mem.startsWith(u8, arg, "--seed=")) {
            seed = try std.fmt.parseInt(u64, arg["--seed=".len..], 0);
        }
    }
    std.debug.assert(iters > 0);

    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();

    try fuzzBundledAndRejectedFlags(allocator, rand, iters);
    try fuzzCliArgs(allocator, rand, iters);
    try fuzzEnvSanitization(allocator, rand, @max(iters / 2, 1));
    try fuzzTranscriptJsonl(allocator, rand, iters);
    try fuzzPtyAndHookFraming(allocator, rand, @max(iters / 2, 1));
    try fuzzStreamIsForwardable(allocator, rand, iters);
    try fuzzDaemonLineBuffer(allocator, rand, @max(iters / 2, 1));
    try fuzzDaemonPromptQueue(allocator, rand, iters);
    fuzzDialogPipeline(rand, iters);
    fuzzFailureScreen(rand, @max(iters / 2, 1));
    try fuzzPathAndSettings(allocator, rand, iters);
    try fuzzEmitStdinStopScan(allocator, rand, iters);

    var buf: [512]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writerStreaming(platform.io(), &buf);
    const out = &stdout_w.interface;
    try out.print(
        "claude-p fuzz: PASS (12 targets, {d} base iterations/target, seed=0x{x}, 0 crashes, 0 leaks)\n",
        .{ iters, seed },
    );
    try out.flush();
}
