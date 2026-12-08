//! Production side of `verify/differential.py`.
//!
//! Prints one line per argument for the chosen mode so the Lean models in
//! `verify/lean/Oracle.lean` can be compared with the shipped Zig code:
//!   flag   `args.flags.isRejectedFlag`        -> `1` or `0`
//!   env    `driver.shouldStripChildEnv`       -> `1` or `0`
//!   paste  `driver.PasteChunker` (hex input)  -> hex of every emitted byte
const std = @import("std");
const claude_p = @import("claude_p");

fn hexNibble(c: u8) u8 {
    return if (c <= '9') c - '0' else c - 'a' + 10;
}

fn pasteLine(allocator: std.mem.Allocator, out: *std.Io.Writer, hex: []const u8) !void {
    const text = try allocator.alloc(u8, hex.len / 2);
    defer allocator.free(text);
    for (text, 0..) |*byte, i| byte.* = hexNibble(hex[2 * i]) * 16 + hexNibble(hex[2 * i + 1]);
    var chunker: claude_p.driver.PasteChunker = .{ .text = text };
    var chunk: [claude_p.driver.paste_chunk_bytes]u8 = undefined;
    while (chunker.next(&chunk)) |bytes| {
        for (bytes) |b| try out.print("{x:0>2}", .{b});
    }
    try out.writeByte('\n');
}

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer std.debug.assert(gpa.deinit() == .ok);
    const allocator = gpa.allocator();
    var args = try init.minimal.args.iterateAllocator(allocator);
    defer args.deinit();
    _ = args.next();
    const mode = args.next() orelse return error.MissingMode;
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(platform.io(), &buffer);
    const out = &stdout.interface;
    while (args.next()) |input| {
        if (std.mem.eql(u8, mode, "flag")) {
            try out.writeAll(if (claude_p.args.flags.isRejectedFlag(input)) "1\n" else "0\n");
        } else if (std.mem.eql(u8, mode, "env")) {
            try out.writeAll(if (claude_p.driver.shouldStripChildEnv(input)) "1\n" else "0\n");
        } else if (std.mem.eql(u8, mode, "paste")) {
            try pasteLine(allocator, out, input);
        } else {
            return error.UnknownMode;
        }
    }
    try out.flush();
}

const platform = @import("platform");
