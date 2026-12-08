//! Live transcript tailing. Used by the driver to emit Claude's session
//! JSONL transcript to stdout as it grows, giving us per-message streaming
//! output (the same granularity `claude -p --output-format stream-json`
//! produces).
//!
//! The transcript file is being written by the child `claude` process while
//! we read from it. We use `pread` so we never disturb the file's own offset
//! (Claude appends; we read from our own cursor) and we buffer incomplete
//! trailing fragments until the newline arrives.
const std = @import("std");
const transcript = @import("transcript.zig");

/// Return true when `line` is a valid JSON object suitable for stream-json forwarding,
/// excluding upstream `type == "result"` envelopes that `claude-p` emits itself.
pub fn isForwardable(allocator: std.mem.Allocator, line: []const u8) !bool {
    if (line.len == 0) return false;
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, line, .{
        .parse_numbers = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    if (parsed.value.object.get("type")) |ty| {
        if (ty == .string and std.mem.eql(u8, ty.string, "result")) return false;
    }
    return true;
}

/// Default cap on a single unterminated JSONL line held in memory by `Tailer`.
pub const default_max_partial_bytes: usize = 16 * 1024 * 1024;

/// Incremental `pread`-based JSONL file tailer with bounded partial-line buffering.
pub const Tailer = struct {
    allocator: std.mem.Allocator,
    file: std.Io.File,
    pos: u64 = 0,
    /// Bytes read but not yet forwarded or discarded.
    partial: std.ArrayList(u8) = .empty,

    scanned: usize = 0, // Prefix of the partial line already searched for LF.
    max_partial_bytes: usize = default_max_partial_bytes,
    discarding_oversized: bool = false,

    /// Open a file path for tailing. Caller owns the returned Tailer and must
    /// call `deinit`.
    pub fn open(allocator: std.mem.Allocator, path: []const u8) !Tailer {
        std.debug.assert(path.len > 0);
        const file = try transcript.openTranscriptFile(path);
        return .{ .allocator = allocator, .file = file };
    }

    pub fn reopenAt(self: *Tailer, path: []const u8, offset: u64) !void {
        std.debug.assert(self.max_partial_bytes > 0);
        var next = try open(self.allocator, path);
        next.pos = offset;
        next.max_partial_bytes = self.max_partial_bytes;
        self.deinit();
        self.* = next;
    }

    pub fn deinit(self: *Tailer) void {
        self.file.close(platform.io());
        self.partial.deinit(self.allocator);
    }

    fn forwardComplete(self: *Tailer, writer: *std.Io.Writer) !usize {
        std.debug.assert(self.scanned <= self.partial.items.len);
        var consumed: usize = 0;
        defer if (consumed != 0) {
            std.debug.assert(consumed <= self.partial.items.len);
            const rest = self.partial.items[consumed..];
            std.mem.copyForwards(u8, self.partial.items[0..rest.len], rest);
            self.partial.shrinkRetainingCapacity(rest.len);
            self.scanned -= consumed;
        };
        var emitted: usize = 0;
        while (std.mem.indexOfScalarPos(u8, self.partial.items, self.scanned, '\n')) |nl| {
            const line = self.partial.items[consumed .. nl + 1];
            if (try isForwardable(self.allocator, line)) {
                try writer.writeAll(line);
                emitted += 1;
            }
            consumed = nl + 1;
            self.scanned = consumed;
        }
        self.scanned = self.partial.items.len;
        return emitted;
    }

    /// Forward complete JSON objects, omitting upstream result envelopes.
    /// Lines longer than `max_partial_bytes` without a newline are discarded
    /// through their terminating newline so unbounded transcript lines cannot
    /// exhaust memory.
    pub fn pump(self: *Tailer, writer: *std.Io.Writer) !usize {
        std.debug.assert(self.max_partial_bytes > 0);
        std.debug.assert(self.scanned <= self.partial.items.len);
        var buf: [4096]u8 = undefined;
        var emitted = try self.forwardComplete(writer);
        while (true) {
            const n = try self.file.readPositionalAll(platform.io(), &buf, self.pos);
            if (n == 0) break;
            var slice: []const u8 = buf[0..n];
            while (slice.len > 0) {
                if (self.discarding_oversized) {
                    if (std.mem.indexOfScalar(u8, slice, '\n')) |nl| {
                        self.discarding_oversized = false;
                        self.pos += nl + 1;
                        slice = slice[nl + 1 ..];
                    } else {
                        self.pos += slice.len;
                        break;
                    }
                    continue;
                }
                if (std.mem.indexOfScalar(u8, slice, '\n')) |nl| {
                    const line_tail = slice[0 .. nl + 1];
                    if (self.partial.items.len + line_tail.len > self.max_partial_bytes) {
                        self.partial.clearRetainingCapacity();
                        self.scanned = 0;
                        self.pos += line_tail.len;
                        slice = slice[nl + 1 ..];
                        continue;
                    }
                    try self.partial.appendSlice(self.allocator, line_tail);
                    self.pos += line_tail.len;
                    emitted += try self.forwardComplete(writer);
                    slice = slice[nl + 1 ..];
                } else {
                    if (self.partial.items.len + slice.len > self.max_partial_bytes) {
                        self.partial.clearRetainingCapacity();
                        self.scanned = 0;
                        self.discarding_oversized = true;
                        self.pos += slice.len;
                        break;
                    }
                    try self.partial.appendSlice(self.allocator, slice);
                    self.pos += slice.len;
                    self.scanned = self.partial.items.len;
                    break;
                }
            }
            if (n < buf.len) break;
        }
        if (emitted > 0) try writer.flush();
        return emitted;
    }

    /// At EOF, forward a valid unterminated object with its JSONL delimiter.
    pub fn flushPartial(self: *Tailer, writer: *std.Io.Writer) !void {
        std.debug.assert(self.scanned <= self.partial.items.len);
        if (self.discarding_oversized) {
            self.discarding_oversized = false;
            try writer.flush();
            return;
        }
        if (self.partial.items.len > 0) {
            if (!std.mem.endsWith(u8, self.partial.items, "\n")) try self.partial.append(self.allocator, '\n');
            _ = try self.forwardComplete(writer);
        }
        try writer.flush();
    }
};

// -------- tests --------

const testing = std.testing;

test "Tailer: emits a single line written before open" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "t.jsonl", .data = "{\"a\":1}\n" });
    const path = try platform.realPathAlloc(tmp.dir, "t.jsonl", testing.allocator);
    defer testing.allocator.free(path);
    var t = try Tailer.open(testing.allocator, path);
    defer t.deinit();
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try testing.expectEqual(@as(usize, 1), try t.pump(&aw.writer));
    try testing.expectEqualStrings("{\"a\":1}\n", aw.written());
}

test "Tailer: tails appended lines across multiple pumps" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var f = try tmp.dir.createFile(platform.io(), "t.jsonl", .{ .read = true, .truncate = true });
    defer f.close(platform.io());
    try f.writeStreamingAll(platform.io(), "{\"n\":1}\n");
    const path = try platform.realPathAlloc(tmp.dir, "t.jsonl", testing.allocator);
    defer testing.allocator.free(path);
    var t = try Tailer.open(testing.allocator, path);
    defer t.deinit();
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    _ = try t.pump(&aw.writer);
    try testing.expectEqualStrings("{\"n\":1}\n", aw.written());
    try f.writeStreamingAll(platform.io(), "{\"n\":2}\n");
    _ = try t.pump(&aw.writer);
    try testing.expectEqualStrings("{\"n\":1}\n{\"n\":2}\n", aw.written());
}

test "Tailer: holds back partial line until newline arrives" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var f = try tmp.dir.createFile(platform.io(), "t.jsonl", .{ .read = true, .truncate = true });
    defer f.close(platform.io());
    try f.writeStreamingAll(platform.io(), "{\"text\":\"hello, ");
    const path = try platform.realPathAlloc(tmp.dir, "t.jsonl", testing.allocator);
    defer testing.allocator.free(path);
    var t = try Tailer.open(testing.allocator, path);
    defer t.deinit();
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try testing.expectEqual(@as(usize, 0), try t.pump(&aw.writer));
    try f.writeStreamingAll(platform.io(), "world!\"}\n");
    try testing.expectEqual(@as(usize, 1), try t.pump(&aw.writer));
    try testing.expectEqualStrings("{\"text\":\"hello, world!\"}\n", aw.written());
}

test "Tailer: emits multiple lines in a single pump" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "t.jsonl", .data = "{\"a\":1}\n{\"b\":2}\n{\"c\":3}\n" });
    const path = try platform.realPathAlloc(tmp.dir, "t.jsonl", testing.allocator);
    defer testing.allocator.free(path);
    var t = try Tailer.open(testing.allocator, path);
    defer t.deinit();
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try testing.expectEqual(@as(usize, 3), try t.pump(&aw.writer));
    try testing.expectEqualStrings("{\"a\":1}\n{\"b\":2}\n{\"c\":3}\n", aw.written());
}

test "Tailer: flushPartial terminates a valid trailing object" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "t.jsonl", .data = "{\"done\":true}\n{\"final\":true}" });
    const path = try platform.realPathAlloc(tmp.dir, "t.jsonl", testing.allocator);
    defer testing.allocator.free(path);
    var t = try Tailer.open(testing.allocator, path);
    defer t.deinit();
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    _ = try t.pump(&aw.writer);
    try t.flushPartial(&aw.writer);
    try testing.expectEqualStrings("{\"done\":true}\n{\"final\":true}\n", aw.written());
}

test "Tailer: drops oversized partial line and resumes after newline" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "t.jsonl", .data = "{\"ok\":1}\n{\"big\":\"0123456789abcdefghijklmnopqrstuvwxyz\"}\n{\"ok\":2}\n" });
    const path = try platform.realPathAlloc(tmp.dir, "t.jsonl", testing.allocator);
    defer testing.allocator.free(path);
    var t = try Tailer.open(testing.allocator, path);
    defer t.deinit();
    t.max_partial_bytes = 32;
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try testing.expectEqual(@as(usize, 2), try t.pump(&aw.writer));
    try testing.expectEqualStrings("{\"ok\":1}\n{\"ok\":2}\n", aw.written());
    try testing.expect(!t.discarding_oversized);
}

test "isForwardable: rejects empty, non-JSON, arrays, primitives, and result envelopes" {
    try testing.expect(!(try isForwardable(testing.allocator, "")));
    try testing.expect(!(try isForwardable(testing.allocator, "not json\n")));
    try testing.expect(!(try isForwardable(testing.allocator, "[1,2,3]\n")));
    try testing.expect(!(try isForwardable(testing.allocator, "\"string\"\n")));
    try testing.expect(!(try isForwardable(testing.allocator, "42\n")));
    try testing.expect(!(try isForwardable(testing.allocator, "{\"type\":\"result\",\"result\":\"x\"}\n")));
}

test "isForwardable: accepts valid non-result objects and non-string type fields" {
    try testing.expect(try isForwardable(testing.allocator, "{\"type\":\"assistant\"}\n"));
    try testing.expect(try isForwardable(testing.allocator, "{\"type\":123}\n"));
    try testing.expect(try isForwardable(testing.allocator, "{}\n"));
}

test "Tailer: filters upstream result envelopes during pump" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "r.jsonl", .data = "{\"type\":\"assistant\"}\n{\"type\":\"result\"}\n{\"type\":\"system\"}\n" });
    const path = try platform.realPathAlloc(tmp.dir, "r.jsonl", testing.allocator);
    defer testing.allocator.free(path);
    var t = try Tailer.open(testing.allocator, path);
    defer t.deinit();
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try testing.expectEqual(@as(usize, 2), try t.pump(&aw.writer));
    try testing.expectEqualStrings("{\"type\":\"assistant\"}\n{\"type\":\"system\"}\n", aw.written());
}

test "Tailer: skips malformed lines without blocking subsequent valid JSON" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "m.jsonl", .data = "corrupt\n[1]\n{\"ok\":true}\n" });
    const path = try platform.realPathAlloc(tmp.dir, "m.jsonl", testing.allocator);
    defer testing.allocator.free(path);
    var t = try Tailer.open(testing.allocator, path);
    defer t.deinit();
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try testing.expectEqual(@as(usize, 1), try t.pump(&aw.writer));
    try testing.expectEqualStrings("{\"ok\":true}\n", aw.written());
}

test "Tailer: empty file pump emits zero lines" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "e.jsonl", .data = "" });
    const path = try platform.realPathAlloc(tmp.dir, "e.jsonl", testing.allocator);
    defer testing.allocator.free(path);
    var t = try Tailer.open(testing.allocator, path);
    defer t.deinit();
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try testing.expectEqual(@as(usize, 0), try t.pump(&aw.writer));
    try t.flushPartial(&aw.writer);
    try testing.expectEqual(@as(usize, 0), aw.written().len);
}

test "Tailer: reopenAt switches files and starts at given byte offset" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "a.jsonl", .data = "{\"n\":1}\n" });
    const skip = "{\"old\":0}\n";
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "b.jsonl", .data = skip ++ "{\"new\":2}\n" });
    const p1 = try platform.realPathAlloc(tmp.dir, "a.jsonl", testing.allocator);
    defer testing.allocator.free(p1);
    const p2 = try platform.realPathAlloc(tmp.dir, "b.jsonl", testing.allocator);
    defer testing.allocator.free(p2);
    var t = try Tailer.open(testing.allocator, p1);
    defer t.deinit();
    t.max_partial_bytes = 512;
    try t.reopenAt(p2, skip.len);
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try testing.expectEqual(@as(usize, 1), try t.pump(&aw.writer));
    try testing.expectEqualStrings("{\"new\":2}\n", aw.written());
}

test "Tailer: oversized unterminated line sets discarding_oversized across chunks" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var f = try tmp.dir.createFile(platform.io(), "ov.jsonl", .{ .read = true, .truncate = true });
    defer f.close(platform.io());
    try f.writeStreamingAll(platform.io(), "{\"a\":\"012345678901234567890123456789");
    const path = try platform.realPathAlloc(tmp.dir, "ov.jsonl", testing.allocator);
    defer testing.allocator.free(path);
    var t = try Tailer.open(testing.allocator, path);
    defer t.deinit();
    t.max_partial_bytes = 16;
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try testing.expectEqual(@as(usize, 0), try t.pump(&aw.writer));
    try testing.expect(t.discarding_oversized);
    try f.writeStreamingAll(platform.io(), "tail\"}\n{\"ok\":3}\n");
    try testing.expectEqual(@as(usize, 1), try t.pump(&aw.writer));
    try testing.expect(!t.discarding_oversized);
    try testing.expectEqualStrings("{\"ok\":3}\n", aw.written());
}

test "Tailer: flushPartial resets discarding_oversized without emitting" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "ov2.jsonl", .data = "{\"a\":\"01234567890123456789" });
    const path = try platform.realPathAlloc(tmp.dir, "ov2.jsonl", testing.allocator);
    defer testing.allocator.free(path);
    var t = try Tailer.open(testing.allocator, path);
    defer t.deinit();
    t.max_partial_bytes = 10;
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    _ = try t.pump(&aw.writer);
    try testing.expect(t.discarding_oversized);
    try t.flushPartial(&aw.writer);
    try testing.expect(!t.discarding_oversized);
    try testing.expectEqual(@as(usize, 0), aw.written().len);
}

test "Tailer: flushPartial drops malformed trailing fragment" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "bad.jsonl", .data = "{\"truncated\":" });
    const path = try platform.realPathAlloc(tmp.dir, "bad.jsonl", testing.allocator);
    defer testing.allocator.free(path);
    var t = try Tailer.open(testing.allocator, path);
    defer t.deinit();
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    _ = try t.pump(&aw.writer);
    try t.flushPartial(&aw.writer);
    try testing.expectEqual(@as(usize, 0), aw.written().len);
}

test "Tailer: flushPartial filters trailing upstream result envelope" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "res.jsonl", .data = "{\"type\":\"result\",\"result\":\"hidden\"}" });
    const path = try platform.realPathAlloc(tmp.dir, "res.jsonl", testing.allocator);
    defer testing.allocator.free(path);
    var t = try Tailer.open(testing.allocator, path);
    defer t.deinit();
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    _ = try t.pump(&aw.writer);
    try t.flushPartial(&aw.writer);
    try testing.expectEqual(@as(usize, 0), aw.written().len);
}

test "Tailer: handles lines spanning the 4096-byte pread boundary" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "big.jsonl", .data = "{\"pad\":\"" ++ repeat("a", 5000) ++ "\"}\n" });
    const path = try platform.realPathAlloc(tmp.dir, "big.jsonl", testing.allocator);
    defer testing.allocator.free(path);
    var t = try Tailer.open(testing.allocator, path);
    defer t.deinit();
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try testing.expectEqual(@as(usize, 1), try t.pump(&aw.writer));
    try testing.expectEqual(@as(usize, 8 + 5000 + 3), aw.written().len);
}

test "Tailer: handles exact max_partial_bytes boundary inclusively" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const line = "{\"x\":1}\n";
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "exact.jsonl", .data = line });
    const path = try platform.realPathAlloc(tmp.dir, "exact.jsonl", testing.allocator);
    defer testing.allocator.free(path);
    var t = try Tailer.open(testing.allocator, path);
    defer t.deinit();
    t.max_partial_bytes = line.len;
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try testing.expectEqual(@as(usize, 1), try t.pump(&aw.writer));
    try testing.expectEqualStrings(line, aw.written());
}

test "Tailer: ignores blank lines between JSON objects" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "blanks.jsonl", .data = "\n\n{\"a\":1}\n\n{\"b\":2}\n\n" });
    const path = try platform.realPathAlloc(tmp.dir, "blanks.jsonl", testing.allocator);
    defer testing.allocator.free(path);
    var t = try Tailer.open(testing.allocator, path);
    defer t.deinit();
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try testing.expectEqual(@as(usize, 2), try t.pump(&aw.writer));
    try testing.expectEqualStrings("{\"a\":1}\n{\"b\":2}\n", aw.written());
}

test "Tailer: repeated pump at EOF is a no-op" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "eof.jsonl", .data = "{\"k\":1}\n" });
    const path = try platform.realPathAlloc(tmp.dir, "eof.jsonl", testing.allocator);
    defer testing.allocator.free(path);
    var t = try Tailer.open(testing.allocator, path);
    defer t.deinit();
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try testing.expectEqual(@as(usize, 1), try t.pump(&aw.writer));
    try testing.expectEqual(@as(usize, 0), try t.pump(&aw.writer));
    try testing.expectEqual(@as(u64, 8), t.pos);
}

test "Tailer: rejects symlink transcript path via openTranscriptFile" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "real.jsonl", .data = "" });
    try tmp.dir.symLink(platform.io(), "real.jsonl", "link.jsonl", .{});
    const base = try platform.realPathAlloc(tmp.dir, ".", testing.allocator);
    defer testing.allocator.free(base);
    const link_path = try std.fs.path.join(testing.allocator, &.{ base, "link.jsonl" });
    defer testing.allocator.free(link_path);
    try testing.expectError(error.SymLinkLoop, Tailer.open(testing.allocator, link_path));
}

const repeat = @import("repeat").bytes;

const platform = @import("platform");
