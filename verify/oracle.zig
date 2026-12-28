//! Production side of `verify/differential.py`.
//!
//! Prints one line per argument for the chosen mode so the Lean models in
//! `verify/lean/Oracle.lean` can be compared with the shipped Zig code across
//! all executable differential boundaries.
const std = @import("std");
const claude_p = @import("claude_p");

fn hexNibble(c: u8) u8 {
    return if (c <= '9') c - '0' else c - 'a' + 10;
}

fn decodeHexAlloc(allocator: std.mem.Allocator, hex: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, hex.len / 2);
    for (out, 0..) |*byte, i| byte.* = hexNibble(hex[2 * i]) * 16 + hexNibble(hex[2 * i + 1]);
    return out;
}

fn writeHex(out: *std.Io.Writer, bytes: []const u8) !void {
    for (bytes) |b| try out.print("{x:0>2}", .{b});
}

fn pasteLine(allocator: std.mem.Allocator, out: *std.Io.Writer, hex: []const u8) !void {
    const text = try decodeHexAlloc(allocator, hex);
    defer allocator.free(text);
    var chunker: claude_p.driver.PasteChunker = .{ .text = text };
    var chunk: [claude_p.driver.paste_chunk_bytes]u8 = undefined;
    while (chunker.next(&chunk)) |bytes| try writeHex(out, bytes);
    try out.writeByte('\n');
}

fn decLine(allocator: std.mem.Allocator, out: *std.Io.Writer, input: []const u8) !void {
    var it = std.mem.splitScalar(u8, input, ':');
    const rows = try std.fmt.parseInt(u16, it.next() orelse return error.BadInput, 10);
    const cols = try std.fmt.parseInt(u16, it.next() orelse return error.BadInput, 10);
    const hex = it.next() orelse return error.BadInput;
    const raw = try decodeHexAlloc(allocator, hex);
    defer allocator.free(raw);

    // Check whole-chunk and 1-byte streaming feed agree before printing.
    var whole: claude_p.terminal.DecDecoder = .{ .rows = rows, .cols = cols };
    var whole_out: std.ArrayList(u8) = .empty;
    defer whole_out.deinit(allocator);
    try whole.feed(allocator, raw, &whole_out);

    var step: claude_p.terminal.DecDecoder = .{ .rows = rows, .cols = cols };
    var step_out: std.ArrayList(u8) = .empty;
    defer step_out.deinit(allocator);
    for (raw) |b| try step.feed(allocator, &.{b}, &step_out);
    if (!std.mem.eql(u8, whole_out.items, step_out.items)) return error.DecSplitMismatch;

    const pending = whole.carry[0..whole.carry_len];
    if (!std.mem.eql(u8, pending, step.carry[0..step.carry_len])) return error.DecCarryMismatch;
    if (whole.rows != rows or step.rows != rows or whole.cols != cols or step.cols != cols) {
        return error.DecDimensionsChanged;
    }

    try writeHex(out, whole_out.items);
    try out.writeByte(':');
    try writeHex(out, pending);
    try out.writeByte('\n');
}

fn stripCsiLine(allocator: std.mem.Allocator, out: *std.Io.Writer, hex: []const u8) !void {
    const raw = try decodeHexAlloc(allocator, hex);
    defer allocator.free(raw);
    const stripped = try claude_p.driver.stripCsi(allocator, raw);
    defer allocator.free(stripped);
    try writeHex(out, stripped);
    try out.writeByte('\n');
}

fn kindOfInt(n: u8) claude_p.driver.DialogKind {
    return switch (n) {
        1 => .trust,
        2 => .bypass_permissions,
        3 => .dev_channels,
        else => .none,
    };
}

fn dialogActionLine(out: *std.Io.Writer, input: []const u8) !void {
    var it = std.mem.splitScalar(u8, input, ':');
    const kind = kindOfInt(try std.fmt.parseInt(u8, it.next() orelse return error.BadInput, 10));
    const sel_n = try std.fmt.parseInt(u8, it.next() orelse return error.BadInput, 10);
    const dig_n = try std.fmt.parseInt(u8, it.next() orelse return error.BadInput, 10);
    const below_n = try std.fmt.parseInt(u8, it.next() orelse return error.BadInput, 10);
    const last_n = try std.fmt.parseInt(u8, it.next() orelse return error.BadInput, 10);

    const analysis: claude_p.driver.DialogAnalysis = .{
        .selection = switch (sel_n) {
            0 => .affirmative,
            1 => .negative,
            else => .unknown,
        },
        .affirmative_digit = if (dig_n == 0) null else dig_n,
        .affirmative_below = below_n != 0,
    };
    const last: claude_p.driver.DialogAction = switch (last_n) {
        1 => .confirm,
        2 => .move_up,
        3 => .move_down,
        4 => .{ .digit = '2' },
        5 => .settled,
        else => .none,
    };
    switch (claude_p.driver.chooseDialogAction(kind, analysis, last)) {
        .none => try out.writeAll("none\n"),
        .confirm => try out.writeAll("confirm\n"),
        .move_up => try out.writeAll("move_up\n"),
        .move_down => try out.writeAll("move_down\n"),
        .digit => |d| try out.print("digit:{d}\n", .{d}),
        .settled => try out.writeAll("settled\n"),
    }
}

fn dialogConfirmLine(allocator: std.mem.Allocator, out: *std.Io.Writer, input: []const u8) !void {
    var it = std.mem.splitScalar(u8, input, ':');
    const kind = kindOfInt(try std.fmt.parseInt(u8, it.next() orelse return error.BadInput, 10));
    const skip = std.mem.eql(u8, it.next() orelse return error.BadInput, "1");
    const mode_hex = it.next() orelse return error.BadInput;
    const args_hex = it.next() orelse return error.BadInput;

    const mode_owned: ?[]u8 = if (std.mem.eql(u8, mode_hex, "-")) null else try decodeHexAlloc(allocator, mode_hex);
    defer if (mode_owned) |m| allocator.free(m);

    var extra_owned: std.ArrayList([]u8) = .empty;
    defer {
        for (extra_owned.items) |s| allocator.free(s);
        extra_owned.deinit(allocator);
    }
    var extra_slices: std.ArrayList([]const u8) = .empty;
    defer extra_slices.deinit(allocator);
    if (!std.mem.eql(u8, args_hex, "-")) {
        var ait = std.mem.splitScalar(u8, args_hex, ',');
        while (ait.next()) |tok_hex| {
            const decoded = try decodeHexAlloc(allocator, tok_hex);
            try extra_owned.append(allocator, decoded);
            try extra_slices.append(allocator, decoded);
        }
    }
    const opts: claude_p.Options = .{
        .prompt = "p",
        .permission_mode = mode_owned,
        .skip_permissions = skip,
        .extra_args = extra_slices.items,
    };
    try out.writeAll(if (claude_p.driver.dialogConfirmAllowed(opts, kind)) "1\n" else "0\n");
}

fn hookNonceLine(allocator: std.mem.Allocator, out: *std.Io.Writer, input: []const u8) !void {
    var it = std.mem.splitScalar(u8, input, ':');
    const nonce = try decodeHexAlloc(allocator, it.next() orelse return error.BadInput);
    defer allocator.free(nonce);
    const raw = try decodeHexAlloc(allocator, it.next() orelse return error.BadInput);
    defer allocator.free(raw);
    if (claude_p.hook.parseLineWithNonce(raw, nonce)) |hl| {
        try out.print("{s}:", .{@tagName(hl.event)});
        try writeHex(out, hl.payload);
        try out.writeByte('\n');
    } else {
        try out.writeAll("none\n");
    }
}

fn jsonDepthLine(allocator: std.mem.Allocator, out: *std.Io.Writer, hex: []const u8) !void {
    const raw = try decodeHexAlloc(allocator, hex);
    defer allocator.free(raw);
    try out.print("{d}\n", .{claude_p.hook.settings.jsonNestingDepth(raw)});
}

fn transcriptPathLine(allocator: std.mem.Allocator, out: *std.Io.Writer, hex: []const u8) !void {
    const raw = try decodeHexAlloc(allocator, hex);
    defer allocator.free(raw);
    try out.writeAll(if (claude_p.transcript.validateTranscriptPath(raw)) "1\n" else "0\n");
}

fn queueLine(allocator: std.mem.Allocator, out: *std.Io.Writer, input: []const u8) !void {
    var q: claude_p.daemon.queue.PromptQueue = .{};
    defer q.deinit(allocator);
    var sink: std.Io.Writer.Allocating = .init(allocator);
    defer sink.deinit();
    var first = true;
    if (!std.mem.eql(u8, input, "-")) {
        var it = std.mem.splitScalar(u8, input, ',');
        while (it.next()) |op| {
            if (!first) try out.writeByte(',');
            first = false;
            if (op.len > 0 and op[0] == '+') {
                const sz = try std.fmt.parseInt(usize, op[1..], 10);
                const buf = try allocator.alloc(u8, sz);
                @memset(buf, 'a');
                sink.clearRetainingCapacity();
                const ok = try q.push(allocator, &sink.writer, buf);
                try out.writeByte(if (ok) '1' else '0');
            } else if (op.len > 0 and op[0] == '-') {
                if (q.pop()) |buf| {
                    defer allocator.free(buf);
                    try out.print("{d}", .{buf.len});
                } else {
                    try out.writeAll("none");
                }
            }
        }
    }
    try out.print(":{d}:{d}\n", .{ q.len(), q.bytes });
}

fn parseUsageTuple(s: []const u8) !claude_p.transcript.Usage {
    var it = std.mem.splitScalar(u8, s, ',');
    return .{
        .input_tokens = try std.fmt.parseInt(u64, it.next() orelse return error.BadInput, 10),
        .output_tokens = try std.fmt.parseInt(u64, it.next() orelse return error.BadInput, 10),
        .cache_read_input_tokens = try std.fmt.parseInt(u64, it.next() orelse return error.BadInput, 10),
        .cache_creation_input_tokens = try std.fmt.parseInt(u64, it.next() orelse return error.BadInput, 10),
    };
}

fn usageLine(out: *std.Io.Writer, input: []const u8) !void {
    var it = std.mem.splitScalar(u8, input, ':');
    var a = try parseUsageTuple(it.next() orelse return error.BadInput);
    const b = try parseUsageTuple(it.next() orelse return error.BadInput);
    a.add(b);
    try out.print("{d},{d},{d},{d}\n", .{
        a.input_tokens,
        a.output_tokens,
        a.cache_read_input_tokens,
        a.cache_creation_input_tokens,
    });
}

fn dialogClassifyLine(allocator: std.mem.Allocator, out: *std.Io.Writer, hex: []const u8) !void {
    const raw = try decodeHexAlloc(allocator, hex);
    defer allocator.free(raw);
    try out.print("{s}\n", .{@tagName(claude_p.driver.classifyDialog(raw))});
}

fn stopMatchLine(allocator: std.mem.Allocator, out: *std.Io.Writer, input: []const u8) !void {
    var it = std.mem.splitScalar(u8, input, ':');
    const final_hex = it.next() orelse return error.BadInput;
    const stop_hex = it.next() orelse return error.BadInput;
    const final_text = try decodeHexAlloc(allocator, final_hex);
    defer allocator.free(final_text);
    const stop_owned: ?[]u8 = if (std.mem.eql(u8, stop_hex, "-")) null else try decodeHexAlloc(allocator, stop_hex);
    defer if (stop_owned) |s| allocator.free(s);
    const matched = claude_p.driver.watchdog.stop_scan.finalTextMatchesStop(final_text, stop_owned);
    try out.writeAll(if (matched) "1\n" else "0\n");
}

fn streamTypeMatchLine(allocator: std.mem.Allocator, out: *std.Io.Writer, input: []const u8) !void {
    var doc: std.ArrayList(u8) = .empty;
    defer doc.deinit(allocator);
    try doc.appendSlice(allocator, "{\"type\":\"");
    if (!std.mem.eql(u8, input, "-")) {
        var it = std.mem.splitScalar(u8, input, ',');
        var idx: usize = 0;
        while (it.next()) |piece_hex| : (idx += 1) {
            const bytes = try decodeHexAlloc(allocator, piece_hex);
            defer allocator.free(bytes);
            for (bytes) |b| {
                // Force Zig's JSON scanner through `.partial_string_escaped_1` on odd pieces
                // and raw ASCII on even pieces (always escaping control/quote/backslash).
                if ((idx % 2 == 1 and b < 0x80) or b < 0x20 or b == '"' or b == '\\') {
                    var esc: [6]u8 = undefined;
                    const s = std.fmt.bufPrint(&esc, "\\u{x:0>4}", .{b}) catch unreachable;
                    try doc.appendSlice(allocator, s);
                } else {
                    try doc.append(allocator, b);
                }
            }
        }
    }
    try doc.appendSlice(allocator, "\"}");
    const fwd = try claude_p.stream.isForwardable(allocator, doc.items);
    // Forwardable is false iff the escaped root "type" string matched "result".
    try out.writeAll(if (!fwd) "1\n" else "0\n");
}

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer std.debug.assert(gpa.deinit() == .ok);
    const allocator = gpa.allocator();
    var args = try init.minimal.args.iterateAllocator(allocator);
    defer args.deinit();
    _ = args.next();
    const mode = args.next() orelse return error.MissingMode;
    var buffer: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(platform.io(), &buffer);
    const out = &stdout.interface;
    while (args.next()) |input| {
        if (std.mem.eql(u8, mode, "flag")) {
            try out.writeAll(if (claude_p.args.flags.isRejectedFlag(input)) "1\n" else "0\n");
        } else if (std.mem.eql(u8, mode, "env")) {
            try out.writeAll(if (claude_p.driver.shouldStripChildEnv(input)) "1\n" else "0\n");
        } else if (std.mem.eql(u8, mode, "paste")) {
            try pasteLine(allocator, out, input);
        } else if (std.mem.eql(u8, mode, "dec")) {
            try decLine(allocator, out, input);
        } else if (std.mem.eql(u8, mode, "strip_csi")) {
            try stripCsiLine(allocator, out, input);
        } else if (std.mem.eql(u8, mode, "dialog_classify")) {
            try dialogClassifyLine(allocator, out, input);
        } else if (std.mem.eql(u8, mode, "dialog_action")) {
            try dialogActionLine(out, input);
        } else if (std.mem.eql(u8, mode, "dialog_confirm")) {
            try dialogConfirmLine(allocator, out, input);
        } else if (std.mem.eql(u8, mode, "hook_nonce")) {
            try hookNonceLine(allocator, out, input);
        } else if (std.mem.eql(u8, mode, "json_depth")) {
            try jsonDepthLine(allocator, out, input);
        } else if (std.mem.eql(u8, mode, "transcript_path")) {
            try transcriptPathLine(allocator, out, input);
        } else if (std.mem.eql(u8, mode, "queue")) {
            try queueLine(allocator, out, input);
        } else if (std.mem.eql(u8, mode, "stop_length")) {
            try stopLengthLine(allocator, out, input);
        } else if (std.mem.eql(u8, mode, "accounting")) {
            var summary = try claude_p.transcript.parse(allocator, input);
            defer summary.deinit(allocator);
            try out.print("{d},{d}\n", .{ summary.usage.input_tokens, summary.num_turns });
        } else if (std.mem.eql(u8, mode, "usage")) {
            try usageLine(out, input);
        } else if (std.mem.eql(u8, mode, "stop_match")) {
            try stopMatchLine(allocator, out, input);
        } else if (std.mem.eql(u8, mode, "stream_type_match")) {
            try streamTypeMatchLine(allocator, out, input);
        } else {
            return error.UnknownMode;
        }
    }
    try out.flush();
}

const platform = @import("platform");

fn stopLengthLine(a: std.mem.Allocator, out: *std.Io.Writer, input: []const u8) !void {
    var result = try claude_p.transcript.parseWithOptions(a, input, .{ .stop_text = " wanted " });
    defer result.deinit(a);
    const count = std.mem.count(u8, result.jsonl_replay, "\n");
    if (count != result.usage.input_tokens) return error.InconsistentStopMetadata;
    try out.print("{d}\n", .{count});
}
