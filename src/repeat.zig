//! Compile-time byte-sequence repetition producing string-literal-compatible slices.
const std = @import("std");

/// Repeat a byte sequence at compile time, with a string-literal-compatible result.
pub fn bytes(comptime text: []const u8, comptime count: usize) *const [text.len * count:0]u8 {
    return comptime result: {
        @setEvalBranchQuota(100_000);
        var buffer: [text.len * count:0]u8 = undefined;
        for (0..count) |i| @memcpy(buffer[i * text.len ..][0..text.len], text);
        buffer[buffer.len] = 0;
        std.debug.assert(buffer.len == text.len * count and buffer[buffer.len] == 0);
        const repeated = buffer;
        break :result &repeated;
    };
}

// -------- tests --------
const testing = std.testing;

test "repeat.bytes: repeats literal exact count with NUL sentinel" {
    const out = bytes("ab", 3);
    try testing.expectEqualStrings("ababab", out);
    try testing.expectEqual(@as(u8, 0), out[out.len]);
}

test "repeat.bytes: handles zero count and empty input cleanly" {
    try testing.expectEqualStrings("", bytes("xyz", 0));
    try testing.expectEqualStrings("", bytes("", 10));
}

test "repeat.bytes: handles large compile-time buffers" {
    const big = bytes("z", 512);
    try testing.expectEqual(@as(usize, 512), big.len);
    try testing.expectEqual(@as(u8, 'z'), big[0]);
    try testing.expectEqual(@as(u8, 'z'), big[511]);
    try testing.expectEqual(@as(u8, 0), big[512]);
}

test "repeat.bytes: count 1 returns identical string" {
    try testing.expectEqualStrings("hello", bytes("hello", 1));
}

test "repeat.bytes: single-byte repeat matches expected length" {
    try testing.expectEqualStrings("aaaa", bytes("a", 4));
}

test "repeat.bytes: preserves UTF-8 multibyte sequences" {
    try testing.expectEqualStrings("caf\xc3\xa9caf\xc3\xa9", bytes("caf\xc3\xa9", 2));
}

test "repeat.bytes: preserves ANSI escape sequences" {
    try testing.expectEqualStrings("\x1b[201~\x1b[201~", bytes("\x1b[201~", 2));
}

test "repeat.bytes: preserves embedded NUL bytes before sentinel" {
    const out = bytes("a\x00", 2);
    try testing.expectEqualSlices(u8, "a\x00a\x00", out);
    try testing.expectEqual(@as(u8, 0), out[out.len]);
}

test "repeat.bytes: empty text with zero count is empty" {
    const out = bytes("", 0);
    try testing.expectEqual(@as(usize, 0), out.len);
    try testing.expectEqual(@as(u8, 0), out[0]);
}

test "repeat.bytes: exact boundary length 510 + 2" {
    const out = bytes("a", 510) ++ "xy";
    try testing.expectEqual(@as(usize, 512), out.len);
    try testing.expect(std.mem.endsWith(u8, out, "xy"));
}

test "repeat.bytes: supports concatenation with comptime literals" {
    const out = "pre:" ++ bytes("01", 3) ++ ":post";
    try testing.expectEqualStrings("pre:010101:post", out);
}

test "repeat.bytes: high-bit raw bytes repeat verbatim" {
    const out = bytes("\xff\xfe", 3);
    try testing.expectEqualSlices(u8, "\xff\xfe\xff\xfe\xff\xfe", out);
}

test "repeat.bytes: newline-delimited lines repeat cleanly" {
    const out = bytes("line\n", 4);
    try testing.expectEqual(@as(usize, 4), std.mem.count(u8, out, "\n"));
}

test "repeat.bytes: 1024-byte compile-time buffer stays within eval quota" {
    const out = bytes("abcd", 256);
    try testing.expectEqual(@as(usize, 1024), out.len);
    try testing.expect(std.mem.startsWith(u8, out, "abcdabcd"));
    try testing.expect(std.mem.endsWith(u8, out, "abcdabcd"));
}

test "repeat.bytes: 4-byte emoji codepoint repeats intact" {
    const out = bytes("\xf0\x9f\x9a\x80", 3);
    try testing.expectEqual(@as(usize, 12), out.len);
    try testing.expect(std.unicode.utf8ValidateSlice(out));
}

test "repeat.bytes: 3-byte CJK codepoints repeat intact" {
    const out = bytes("\xe6\x97\xa5\xe6\x9c\xac", 2);
    try testing.expectEqual(@as(usize, 12), out.len);
    try testing.expect(std.unicode.utf8ValidateSlice(out));
}

test "repeat.bytes: JSON object lines repeat into valid JSONL" {
    const out = bytes("{}\n", 5);
    try testing.expectEqual(@as(usize, 15), out.len);
    try testing.expectEqual(@as(usize, 5), std.mem.count(u8, out, "{}"));
}

test "repeat.bytes: tab-delimited fields repeat verbatim" {
    const out = bytes("a\tb\t", 2);
    try testing.expectEqualStrings("a\tb\ta\tb\t", out);
}

test "repeat.bytes: whitespace bytes repeat cleanly" {
    const out = bytes(" \t\r\n", 2);
    try testing.expectEqualStrings(" \t\r\n \t\r\n", out);
}

test "repeat.bytes: return type coerces to [:0]const u8" {
    const z: [:0]const u8 = bytes("ok", 2);
    try testing.expectEqualStrings("okok", z);
}
