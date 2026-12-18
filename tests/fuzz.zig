//! Standalone deterministic adversarial fuzzer for `zig build fuzz`.
//!
//! Fuzzes:
//!   1. CLI argument parsing (`claude_p.args.parse` + `driver.env.validateOptions`)
//!   2. Bundled short `-p` flags and rejected flag spellings (`args.flags.isRejectedFlag`)
//!   3. Child environment sanitization (`driver.env.buildChildEnvFromMap`)
//!   4. Arbitrary JSONL transcript lines (`transcript.parse` / `parseWithOptions`)
//!   5. PTY DEC query chunk-boundary framing and hook FIFO nonce authentication
//!
//! Runs with `DebugAllocator` leak detection enabled and TigerStyle
//! invariant assertions on every iteration. Zero crashes, zero panics, zero leaks.
const std = @import("std");
const claude_p = @import("claude_p");

const default_iterations: usize = 3000;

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
    // Exhaustive check on all rejected flags (bare and `<flag>=<random>`).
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

    // Randomized bundled short flag invariant:
    // For `-<bundle>` (len >= 3, bundle[0] != '-', '=' not in bundle):
    // isRejectedFlag(flag) == (indexOf(bundle, 'p') != null).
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

        // Also test `<bundle>=<value>`.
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

        // Any accepted option set must satisfy driver option validation cleanly without panic.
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

        // Inject random subset of forbidden exact keys.
        for (forbidden_exact) |k| {
            if (rand.boolean()) try env_map.put(k, randomAsciiSlice(rand, &val_buf, 1, 16));
        }
        // Inject random forbidden prefix keys.
        for (forbidden_prefixes) |pre| {
            if (rand.boolean()) {
                const suffix = randomAsciiSlice(rand, &key_buf, 1, 12);
                const full_k = try std.fmt.allocPrint(allocator, "{s}{s}", .{ pre, suffix });
                defer allocator.free(full_k);
                if (std.process.Environ.Map.validateKeyForPut(full_k)) try env_map.put(full_k, "leaked");
            }
        }
        // Randomly set TERM and persistence override.
        if (rand.boolean()) try env_map.put("TERM", randomAsciiSlice(rand, &val_buf, 1, 16));
        if (rand.boolean()) try env_map.put("CLAUDE_CODE_FORCE_SESSION_PERSISTENCE", "custom");

        // Inject safe keys and record expectations.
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
                // Randomly mutate a byte inside the appended slice to test malformed JSON resilience.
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

        // Verify mismatched nonce is ALWAYS rejected by hook.parseLineWithNonce.
        const forged = try std.fmt.allocPrint(allocator, "{s}\tStop\t{s}", .{ bad_nonce, data });
        defer allocator.free(forged);
        std.debug.assert(claude_p.hook.parseLineWithNonce(forged, expected_nonce) == null);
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
    var arg_it = try init.minimal.args.iterateAllocator(allocator);
    defer arg_it.deinit();
    _ = arg_it.next();
    while (arg_it.next()) |arg| {
        if (std.mem.startsWith(u8, arg, "--iterations=")) {
            iters = try std.fmt.parseInt(usize, arg["--iterations=".len..], 10);
        }
    }
    std.debug.assert(iters > 0);

    var prng = std.Random.DefaultPrng.init(0xc1a0de9f02200001);
    const rand = prng.random();

    try fuzzBundledAndRejectedFlags(allocator, rand, iters);
    try fuzzCliArgs(allocator, rand, iters);
    try fuzzEnvSanitization(allocator, rand, @max(iters / 2, 1));
    try fuzzTranscriptJsonl(allocator, rand, iters);
    try fuzzPtyAndHookFraming(allocator, rand, @max(iters / 2, 1));

    var buf: [512]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writerStreaming(platform.io(), &buf);
    const out = &stdout_w.interface;
    try out.print(
        "claude-p fuzz: PASS (5 targets, {d} base iterations/target, 0 crashes, 0 leaks)\n",
        .{iters},
    );
    try out.flush();
}

const platform = @import("platform");
