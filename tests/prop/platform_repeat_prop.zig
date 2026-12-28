//! Property tests for `src/platform.zig` and `src/repeat.zig`.
const std = @import("std");
const platform = @import("platform");
const repeat = @import("repeat");

const testing = std.testing;

test "prop: repeat.bytes produces exact periodic copies with NUL sentinel" {
    const cases = .{
        .{ "a", 1 },
        .{ "ab", 16 },
        .{ "\x1b[6n", 32 },
        .{ "é", 128 },
    };
    inline for (cases) |c| {
        const text = c[0];
        const count = c[1];
        const out = repeat.bytes(text, count);
        try testing.expectEqual(text.len * count, out.len);
        try testing.expectEqual(@as(u8, 0), out[out.len]);
        for (0..count) |i| {
            try testing.expectEqualStrings(text, out[i * text.len ..][0..text.len]);
        }
    }
}

test "prop: platform.LockedAllocator is thread-safe and leak-free across concurrent workers" {
    var locked: platform.LockedAllocator = .{ .child_allocator = testing.allocator };
    const alloc = locked.allocator();
    const Worker = struct {
        fn run(a: std.mem.Allocator, seed: u64, completed: *std.atomic.Value(usize)) void {
            var prng = std.Random.DefaultPrng.init(seed);
            const rand = prng.random();
            for (0..64) |_| {
                const len = 1 + rand.uintAtMost(usize, 256);
                const buf = a.alloc(u8, len) catch return;
                @memset(buf, @truncate(len));
                if (!std.mem.allEqual(u8, buf, @truncate(len))) return;
                a.free(buf);
                _ = completed.fetchAdd(1, .monotonic);
            }
        }
    };
    var completed: std.atomic.Value(usize) = .init(0);
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*t, i| {
        t.* = try std.Thread.spawn(.{}, Worker.run, .{ alloc, 0x701a_0000 + i, &completed });
    }
    for (&threads) |t| t.join();
    try testing.expectEqual(@as(usize, threads.len * 64), completed.load(.monotonic));
}

test "prop: platform pipe round-trips arbitrary bytes cleanly" {
    const fds = try platform.pipe();
    defer platform.close(fds[0]);
    defer platform.close(fds[1]);
    const payload = "claude-p platform pipe probe 0.2.0";
    const written = try platform.write(fds[1], payload);
    try testing.expectEqual(payload.len, written);
    var buf: [64]u8 = undefined;
    const f = std.Io.File{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    const n = try f.readStreaming(platform.io(), &.{&buf});
    try testing.expectEqualStrings(payload, buf[0..n]);
}
