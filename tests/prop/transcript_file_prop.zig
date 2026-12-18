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
