//! Differential property & fuzz tests for `stream/json.zig` (`isForwardable`).
const std = @import("std");
const claude_p = @import("claude_p");

const stream_json = claude_p.stream.json;
const raw_fuzz = @import("../raw_fuzz.zig");
const testing = std.testing;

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

fn fuzzForwardableDiff(_: void, input: []const u8) anyerror!void {
    if (input.len == 0) return;
    const expected = try referenceIsForwardable(testing.allocator, input);
    const actual = try stream_json.isForwardable(testing.allocator, input);
    try testing.expectEqual(expected, actual);
}

test "fuzz: stream/json.isForwardable agrees identically with std.json.Value oracle" {
    try raw_fuzz.run({}, fuzzForwardableDiff, .{
        .corpus = &.{
            "{\"type\":\"assistant\",\"message\":{\"id\":\"m1\"}}",
            "{\"type\":\"result\",\"is_error\":false}",
            "{\"ty\\u0070e\":\"res\\u0075lt\"}",
            "{\"dup\":1,\"dup\":2}",
            "{\"nested\":{\"dup\":1,\"dup\":2}}",
            "{\"arr\":[{\"type\":\"result\"},1,true,null]}",
            "[1,2,3,4]",
            "not-json-at-all",
        },
    });
}
