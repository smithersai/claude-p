//! Property & fuzz tests for `transcript/file.zig` (path validation invariants).
const std = @import("std");
const claude_p = @import("claude_p");

const file_mod = claude_p.transcript.file;
const raw_fuzz = @import("../raw_fuzz.zig");
const testing = std.testing;

fn referenceValidatePath(path: []const u8) bool {
    if (path.len == 0 or path[0] != '/') return false;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

fn fuzzValidatePath(_: void, input: []const u8) anyerror!void {
    if (input.len == 0) return;
    const ok = file_mod.validateTranscriptPath(input);
    try testing.expectEqual(referenceValidatePath(input), ok);
    if (ok) {
        try testing.expect(input[0] == '/');
        try testing.expect(std.mem.indexOfScalar(u8, input, 0) == null);
    }
}

test "fuzz: validateTranscriptPath matches exact bijective oracle" {
    try raw_fuzz.run({}, fuzzValidatePath, .{
        .corpus = &.{
            "/tmp/a.jsonl",
            "/tmp/../etc/passwd",
            "/tmp/..",
            "/../a.jsonl",
            "/tmp/.../a..b.jsonl",
            "/a\x00b/c.jsonl",
            "relative/path.jsonl",
        },
    });
}

const platform = @import("platform");

/// The destination buffer is allocated after stat and before the first
/// read. Truncate the open file at that point to force the race without
/// sleeps, polling or a second thread.
const TruncateOnAlloc = struct {
    file: std.Io.File,
    size: u64,
    truncated: bool = false,

    fn allocator(self: *TruncateOnAlloc) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *TruncateOnAlloc = @ptrCast(@alignCast(ctx));
        if (!self.truncated) {
            self.file.setLength(platform.io(), self.size) catch return null;
            self.truncated = true;
        }
        return testing.allocator.rawAlloc(len, alignment, ra);
    }

    fn free(_: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ra: usize) void {
        testing.allocator.rawFree(mem, alignment, ra);
    }
};

test "transcript reader rechecks actual bytes after truncation during a resumed read" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(platform.io(), "turn.jsonl", .{ .read = true });
    defer file.close(platform.io());
    const input = "old\nnew\ntail\n";
    const offset = "old\n".len;
    for (0..input.len + 1) |size| {
        try platform.seekFile(file, 0);
        try file.writeStreamingAll(platform.io(), input);
        var race: TruncateOnAlloc = .{ .file = file, .size = size };
        const bytes = try file_mod.readOpenedSlice(race.allocator(), file, offset);
        defer if (bytes) |s| race.allocator().free(s);
        try testing.expect(race.truncated);
        if (size <= offset) {
            try testing.expect(bytes == null);
        } else {
            try testing.expectEqualStrings(input[offset..size], bytes orelse return error.MissingTail);
        }
    }
}

test "transcript reader limits the requested suffix before allocation" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(platform.io(), "sparse.jsonl", .{ .read = true });
    defer file.close(platform.io());
    try file.setLength(platform.io(), file_mod.max_transcript_file_bytes + 1);
    var empty = std.heap.FixedBufferAllocator.init(&.{});
    try testing.expectError(error.FileTooBig, file_mod.readOpenedSlice(empty.allocator(), file, 0));
    try testing.expectError(error.OutOfMemory, file_mod.readOpenedSlice(empty.allocator(), file, 1));
    const last = (try file_mod.readOpenedSlice(testing.allocator, file, file_mod.max_transcript_file_bytes)).?;
    defer testing.allocator.free(last);
    try testing.expectEqualSlices(u8, &.{0}, last);
}
