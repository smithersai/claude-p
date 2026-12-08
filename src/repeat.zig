/// Repeat a byte sequence at compile time, with a string-literal-compatible result.
pub fn bytes(comptime text: []const u8, comptime count: usize) *const [text.len * count:0]u8 {
    return comptime result: {
        @setEvalBranchQuota(100_000);
        var buffer: [text.len * count:0]u8 = undefined;
        for (0..count) |i| @memcpy(buffer[i * text.len ..][0..text.len], text);
        buffer[buffer.len] = 0;
        const repeated = buffer;
        break :result &repeated;
    };
}
