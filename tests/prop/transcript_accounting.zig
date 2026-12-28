//! Structured input for the JSONL parser fuzzer. The reference scans
//! accepted records backwards instead of maintaining partial usage maps.
const std = @import("std");
const t = std.testing;
const transcript = @import("claude_p").transcript;

const fields = [_][]const u8{
    "input_tokens", "output_tokens", "cache_read_input_tokens", "cache_creation_input_tokens",
};

const Row = struct {
    uuid: u8,
    kind: enum(u2) { first, second, anonymous, result },
    values: [4]?u64,

    fn fromByte(code: u8) Row {
        var values: [4]?u64 = undefined;
        for (&values, 0..) |*v, i| {
            // Vary the fields independently of which records survive.
            const n = ((code & 15) + i * 5) % 16;
            v.* = switch (n) {
                13 => null,
                14 => std.math.maxInt(u64) - 1,
                15 => std.math.maxInt(u64),
                else => n,
            };
        }
        return .{ .uuid = code >> 6, .kind = @fromBackingInt(@truncate(code >> 4)), .values = values };
    }

    fn write(self: Row, out: *std.Io.Writer) !void {
        try out.writeByte('{');
        if (self.uuid != 0) try out.print("\"uuid\":\"{d}\",", .{self.uuid});
        if (self.kind == .result) {
            try out.writeAll("\"type\":\"result\",\"result\":\"\",");
        } else {
            try out.writeAll("\"type\":\"assistant\",\"message\":{");
            if (self.kind != .anonymous) try out.print("\"id\":\"{s}\",", .{@tagName(self.kind)});
        }
        try out.writeAll("\"usage\":{");
        var comma = false;
        for (fields, self.values) |name, value| {
            const n = value orelse continue;
            if (comma) try out.writeByte(',');
            try out.print("\"{s}\":{d}", .{ name, n });
            comma = true;
        }
        try out.writeAll(if (self.kind == .result) "}}\n" else "}}}\n");
    }
};

fn amount(rows: []const Row, field: usize) u64 {
    const last = rows[rows.len - 1];
    if (last.kind == .result) {
        if (last.values[field]) |override| return override;
    }
    var total: u128 = 0;
    var counted = [_]bool{ false, false };
    var i = rows.len;
    while (i > 0) {
        i -= 1;
        const row = rows[i];
        const value = row.values[field] orelse continue;
        if (row.kind == .result or value == 0) continue;
        if (row.kind != .anonymous) {
            const slot = @backingInt(row.kind);
            if (counted[slot]) continue;
            counted[slot] = true;
        }
        total += value;
    }
    return @intCast(@min(total, std.math.maxInt(u64)));
}

/// Check UUID filtering, partial snapshots, terminal overrides and turns.
/// Limit the structured projection, leaving raw JSONL fuzzing uncapped.
pub fn check(bytes: []const u8) !void {
    if (bytes.len == 0) return;
    var data: [8192]u8 = undefined;
    var out = std.Io.Writer.fixed(&data);
    var accepted: [24]Row = undefined;
    var len: usize = 0;
    var turns: u32 = 0;
    for (bytes[0..@min(bytes.len, accepted.len)]) |code| {
        const row = Row.fromByte(code);
        try row.write(&out);
        var new_id = true;
        for (accepted[0..len]) |prior| {
            if (row.uuid != 0 and prior.uuid == row.uuid) break;
            if (row.kind == prior.kind) new_id = false;
        } else {
            if (row.kind == .anonymous or (row.kind != .result and new_id)) turns += 1;
            accepted[len] = row;
            len += 1;
        }
    }
    var storage: [65536]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    const a = fixed.allocator();
    var summary = try transcript.parse(a, out.buffered());
    defer summary.deinit(a);
    try t.expectEqual(turns, summary.num_turns);
    inline for (fields, 0..) |name, i| {
        try t.expectEqual(amount(accepted[0..len], i), @field(summary.usage, name));
    }
    // The replay preserves even records ignored for accounting.
    try t.expectEqualSlices(u8, out.buffered(), summary.jsonl_replay);
}

test "transcript accounting across interleaved snapshots, UUID collisions and overrides" {
    const records = [_]u8{ 0, 1, 13, 15, 17, 31, 33, 47, 48, 51, 61, 65, 81, 95, 112, 130 };
    for (records) |x| {
        for (records) |y| {
            for (records) |z| try check(&.{ x, y, z });
        }
    }
}

test "transcript accounting survives a resumed file read and stream-json emission" {
    const platform = @import("platform");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(platform.io(), "session.jsonl", .{});
    defer file.close(platform.io());
    const path = try platform.realPathAlloc(tmp.dir, "session.jsonl", t.allocator);
    defer t.allocator.free(path);

    const old = "{\"type\":\"assistant\",\"uuid\":\"1\",\"sessionId\":\"old\"}\n";
    const first = "{\"type\":\"assistant\",\"uuid\":\"1\",\"sessionId\":\"new\",\"message\":" ++
        "{\"id\":\"m\",\"usage\":{\"input_tokens\":4,\"output_tokens\":9}}}\n";
    const next = "{\"type\":\"assistant\",\"uuid\":\"2\",\"message\":" ++
        "{\"id\":\"m\",\"usage\":{\"input_tokens\":0,\"output_tokens\":5}}}\n";
    const result = "{\"type\":\"result\",\"usage\":{\"output_tokens\":0},\"result\":\"ok\"}\n";
    const replay = "{\"type\":\"assistant\",\"uuid\":\"1\",\"message\":{\"usage\":{\"input_tokens\":99}}}\n";
    try file.writeStreamingAll(platform.io(), old);
    const start = (try file.stat(platform.io())).size;
    try file.writeStreamingAll(platform.io(), first ++ next ++ result ++ replay);

    var summary = try transcript.parseFileFromOffset(t.allocator, path, start);
    defer summary.deinit(t.allocator);
    var buffer: [2048]u8 = undefined;
    var stream = std.Io.Writer.fixed(&buffer);
    try @import("claude_p").emit.emitStreamJson(t.allocator, &stream, .{ .summary = &summary, .duration_ms = 1 });
    // Preserve the input assistant records, replace the upstream result once,
    // and never charge a duplicate record or resurrect a cleared counter.
    const prefix = first ++ next ++ replay;
    try t.expect(std.mem.startsWith(u8, stream.buffered(), prefix));
    const line = stream.buffered()[prefix.len..];
    try t.expectEqual(1, std.mem.count(u8, line, "\n"));
    const Envelope = struct {
        type: []const u8,
        result: []const u8,
        session_id: []const u8,
        num_turns: u32,
        usage: transcript.Usage,
    };
    var parsed = try std.json.parseFromSlice(Envelope, t.allocator, line, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try t.expectEqualStrings("result", parsed.value.type);
    try t.expectEqualStrings("new", parsed.value.session_id);
    try t.expectEqualStrings("ok", parsed.value.result);
    try t.expectEqual(1, parsed.value.num_turns);
    try t.expectEqual(transcript.Usage{ .input_tokens = 4 }, parsed.value.usage);
}
