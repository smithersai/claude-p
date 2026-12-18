//! Streaming zero-DOM JSONL forwardability classifier for `stream.zig`.
//!
//! Validates RFC 8259 JSON object syntax, rejects duplicate keys at every
//! nesting depth (matching `std.json.parseFromSlice(std.json.Value, ...)`),
//! and filters top-level `"type": "result"` envelopes without materializing
//! a DOM tree. Runs inside a 2 KiB stack-backed arena so typical transcript
//! lines perform zero heap allocations.
const std = @import("std");

const ContainerFrame = union(enum) {
    array,
    object: ObjectFrame,
};

const ObjectFrame = struct {
    key_start: usize,
    map: ?std.StringHashMapUnmanaged(void) = null,
};

fn consumeStringMatches(scanner: *std.json.Scanner, target: []const u8) !bool {
    std.debug.assert(target.len > 0);
    var idx: usize = 0;
    var matched = true;
    while (true) {
        const tok = try scanner.next();
        const piece: []const u8 = switch (tok) {
            .partial_string => |s| s,
            .partial_string_escaped_1 => |*b| b[0..],
            .partial_string_escaped_2 => |*b| b[0..],
            .partial_string_escaped_3 => |*b| b[0..],
            .partial_string_escaped_4 => |*b| b[0..],
            .string => |s| return matched and idx + s.len == target.len and std.mem.eql(u8, target[idx..], s),
            else => return error.UnexpectedToken,
        };
        if (matched) {
            if (piece.len <= target.len - idx and std.mem.eql(u8, target[idx .. idx + piece.len], piece)) {
                idx += piece.len;
            } else {
                matched = false;
            }
        }
    }
}

fn recordObjectKey(
    scratch: std.mem.Allocator,
    obj: *ObjectFrame,
    keys: *std.ArrayList([]const u8),
    key: []const u8,
) !bool {
    std.debug.assert(obj.key_start <= keys.items.len);
    const existing = keys.items[obj.key_start..];
    if (obj.map) |*map| {
        const gop = try map.getOrPut(scratch, key);
        return !gop.found_existing;
    }
    for (existing) |prev| if (std.mem.eql(u8, prev, key)) return false;
    if (existing.len >= 16) {
        var map: std.StringHashMapUnmanaged(void) = .empty;
        try map.ensureTotalCapacity(scratch, @intCast(existing.len + 1));
        for (existing) |prev| map.putAssumeCapacityNoClobber(prev, {});
        map.putAssumeCapacityNoClobber(key, {});
        obj.map = map;
        return true;
    }
    try keys.append(scratch, key);
    return true;
}

fn stepArrayFrame(
    scratch: std.mem.Allocator,
    scanner: *std.json.Scanner,
    frames: *std.ArrayList(ContainerFrame),
    keys: *const std.ArrayList([]const u8),
) !bool {
    std.debug.assert(frames.items.len > 0);
    switch (try scanner.peekNextTokenType()) {
        .array_end => {
            _ = try scanner.next();
            _ = frames.pop();
        },
        .object_begin => {
            _ = try scanner.next();
            try frames.append(scratch, .{ .object = .{ .key_start = keys.items.len } });
        },
        .array_begin => {
            _ = try scanner.next();
            try frames.append(scratch, .array);
        },
        .object_end, .end_of_document => return false,
        else => try scanner.skipValue(),
    }
    return true;
}

fn stepObjectFrame(
    scratch: std.mem.Allocator,
    scanner: *std.json.Scanner,
    frames: *std.ArrayList(ContainerFrame),
    keys: *std.ArrayList([]const u8),
    line_len: usize,
    root_is_result: *bool,
) !bool {
    std.debug.assert(frames.items.len > 0);
    const obj = &frames.items[frames.items.len - 1].object;
    const tt = try scanner.peekNextTokenType();
    if (tt == .object_end) {
        _ = try scanner.next();
        keys.shrinkRetainingCapacity(obj.key_start);
        _ = frames.pop();
        return true;
    }
    if (tt != .string) return false;
    const key_tok = try scanner.nextAllocMax(scratch, .alloc_if_needed, line_len);
    const key = switch (key_tok) {
        .string => |s| s,
        .allocated_string => |s| s,
        else => return false,
    };
    if (!try recordObjectKey(scratch, obj, keys, key)) return false;
    switch (try scanner.peekNextTokenType()) {
        .object_begin => {
            _ = try scanner.next();
            try frames.append(scratch, .{ .object = .{ .key_start = keys.items.len } });
        },
        .array_begin => {
            _ = try scanner.next();
            try frames.append(scratch, .array);
        },
        .object_end, .array_end, .end_of_document => return false,
        .string => if (frames.items.len == 1 and std.mem.eql(u8, key, "type")) {
            root_is_result.* = try consumeStringMatches(scanner, "result");
        } else try scanner.skipValue(),
        else => try scanner.skipValue(),
    }
    return true;
}

fn scanForwardable(scratch: std.mem.Allocator, line: []const u8) !bool {
    std.debug.assert(line.len > 0);
    var scanner = std.json.Scanner.initCompleteInput(scratch, line);
    if ((try scanner.next()) != .object_begin) return false;
    var frames: std.ArrayList(ContainerFrame) = .empty;
    var keys: std.ArrayList([]const u8) = .empty;
    try frames.append(scratch, .{ .object = .{ .key_start = 0 } });
    var root_is_result = false;
    while (frames.items.len > 0) {
        const ok = switch (frames.items[frames.items.len - 1]) {
            .array => try stepArrayFrame(scratch, &scanner, &frames, &keys),
            .object => try stepObjectFrame(scratch, &scanner, &frames, &keys, line.len, &root_is_result),
        };
        if (!ok) return false;
    }
    const at_end = (try scanner.next()) == .end_of_document;
    std.debug.assert(scanner.stackHeight() == 0);
    return at_end and !root_is_result;
}

/// Return true when `line` is a valid JSON object suitable for stream-json forwarding,
/// excluding upstream `type == "result"` envelopes that `claude-p` emits itself.
pub fn isForwardable(allocator: std.mem.Allocator, line: []const u8) !bool {
    if (line.len == 0) return false;
    var stack_buf: [2048]u8 = undefined;
    var bfa = std.heap.BufferFirstAllocator.init(&stack_buf, allocator);
    var arena = std.heap.ArenaAllocator.init(bfa.allocator());
    defer arena.deinit();
    return scanForwardable(arena.allocator(), line) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
}

// -------- tests --------

const testing = std.testing;

test "isForwardable: empty string is rejected" {
    try testing.expect(!try isForwardable(testing.allocator, ""));
}

test "isForwardable: whitespace-only is rejected" {
    try testing.expect(!try isForwardable(testing.allocator, "   \t\r\n  "));
}

test "isForwardable: empty object is accepted" {
    try testing.expect(try isForwardable(testing.allocator, "{}"));
}

test "isForwardable: array root is rejected" {
    try testing.expect(!try isForwardable(testing.allocator, "[1,2,3]"));
}

test "isForwardable: scalar roots are rejected" {
    try testing.expect(!try isForwardable(testing.allocator, "null"));
    try testing.expect(!try isForwardable(testing.allocator, "true"));
    try testing.expect(!try isForwardable(testing.allocator, "42"));
    try testing.expect(!try isForwardable(testing.allocator, "\"result\""));
}

test "isForwardable: top-level type result is rejected" {
    try testing.expect(!try isForwardable(testing.allocator, "{\"type\":\"result\",\"is_error\":false}"));
}

test "isForwardable: escaped top-level type key and result value are rejected" {
    try testing.expect(!try isForwardable(testing.allocator, "{\"ty\\u0070e\":\"res\\u0075lt\"}"));
}

test "isForwardable: top-level assistant and system objects are accepted" {
    try testing.expect(try isForwardable(testing.allocator, "{\"type\":\"assistant\",\"message\":{}}"));
    try testing.expect(try isForwardable(testing.allocator, "{\"type\":\"system\",\"subtype\":\"init\"}"));
}

test "isForwardable: non-string type field is accepted" {
    try testing.expect(try isForwardable(testing.allocator, "{\"type\":123}"));
    try testing.expect(try isForwardable(testing.allocator, "{\"type\":null}"));
    try testing.expect(try isForwardable(testing.allocator, "{\"type\":[\"result\"]}"));
}

test "isForwardable: nested type result does not suppress forwarding" {
    try testing.expect(try isForwardable(testing.allocator, "{\"type\":\"assistant\",\"nested\":{\"type\":\"result\"}}"));
    try testing.expect(try isForwardable(testing.allocator, "{\"items\":[{\"type\":\"result\"}]}"));
}

test "isForwardable: top-level duplicate keys are rejected" {
    try testing.expect(!try isForwardable(testing.allocator, "{\"a\":1,\"a\":2}"));
    try testing.expect(!try isForwardable(testing.allocator, "{\"type\":\"result\",\"type\":\"assistant\"}"));
}

test "isForwardable: escaped duplicate keys are rejected" {
    try testing.expect(!try isForwardable(testing.allocator, "{\"a\":1,\"\\u0061\":2}"));
}

test "isForwardable: nested duplicate keys are rejected" {
    try testing.expect(!try isForwardable(testing.allocator, "{\"x\":{\"dup\":1,\"dup\":2}}"));
    try testing.expect(!try isForwardable(testing.allocator, "{\"arr\":[{\"dup\":1,\"dup\":2}]}"));
}

test "isForwardable: sibling objects may reuse keys" {
    try testing.expect(try isForwardable(testing.allocator, "{\"a\":{\"k\":1},\"b\":{\"k\":2}}"));
}

test "isForwardable: objects exceeding 16 keys upgrade to hash map cleanly" {
    const big =
        "{\"k1\":1,\"k2\":2,\"k3\":3,\"k4\":4,\"k5\":5,\"k6\":6,\"k7\":7,\"k8\":8," ++
        "\"k9\":9,\"k10\":10,\"k11\":11,\"k12\":12,\"k13\":13,\"k14\":14,\"k15\":15," ++
        "\"k16\":16,\"k17\":17,\"k18\":18,\"type\":\"assistant\"}";
    try testing.expect(try isForwardable(testing.allocator, big));
}

test "isForwardable: duplicate key after 16-key hash-map upgrade is rejected" {
    const dup_big =
        "{\"k1\":1,\"k2\":2,\"k3\":3,\"k4\":4,\"k5\":5,\"k6\":6,\"k7\":7,\"k8\":8," ++
        "\"k9\":9,\"k10\":10,\"k11\":11,\"k12\":12,\"k13\":13,\"k14\":14,\"k15\":15," ++
        "\"k16\":16,\"k17\":17,\"k1\":99}";
    try testing.expect(!try isForwardable(testing.allocator, dup_big));
}

test "isForwardable: trailing tokens after root object are rejected" {
    try testing.expect(!try isForwardable(testing.allocator, "{\"a\":1} {\"b\":2}"));
    try testing.expect(!try isForwardable(testing.allocator, "{\"a\":1}x"));
}

test "isForwardable: malformed syntax and truncated inputs are rejected" {
    try testing.expect(!try isForwardable(testing.allocator, "{\"a\":"));
    try testing.expect(!try isForwardable(testing.allocator, "{\"a\":1,}"));
    try testing.expect(!try isForwardable(testing.allocator, "{unquoted:1}"));
}

test "isForwardable: oversized numbers are accepted without overflow" {
    try testing.expect(try isForwardable(testing.allocator, "{\"n\":1e999999,\"big\":99999999999999999999999999999}"));
}

test "isForwardable: prefix and superstring of result are accepted" {
    try testing.expect(try isForwardable(testing.allocator, "{\"type\":\"resul\"}"));
    try testing.expect(try isForwardable(testing.allocator, "{\"type\":\"results\"}"));
}
