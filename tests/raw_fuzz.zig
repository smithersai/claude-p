//! Preserve byte-oriented fuzz checks and their corpus on Zig's structured fuzzer.
const std = @import("std");

pub fn run(
    context: anytype,
    comptime check: fn (@TypeOf(context), []const u8) anyerror!void,
    opts: std.testing.FuzzInputOptions,
) anyerror!void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const corpus = try allocator.alloc([]const u8, opts.corpus.len);
    for (opts.corpus, corpus) |bytes, *seed| {
        const encoded = try allocator.alloc(u8, 4 + bytes.len);
        std.mem.writeInt(u32, encoded[0..4], @intCast(bytes.len), .little);
        @memcpy(encoded[4..], bytes);
        seed.* = encoded;
    }
    return std.testing.fuzz(context, struct {
        fn dispatch(ctx: @TypeOf(context), smith: *std.testing.Smith) anyerror!void {
            var buffer: [32768]u8 = undefined;
            const len = smith.slice(&buffer);
            return check(ctx, buffer[0..len]);
        }
    }.dispatch, .{ .corpus = corpus });
}
