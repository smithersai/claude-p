//! Browser ABI. The caller writes input at `reserve(n)`, calls one export, and
//! reads `outputPtr()[0..returned length]`. Each `reserve` frees the last call.
const std = @import("std");
const check = @import("check.zig");

var arena: std.heap.ArenaAllocator = .init(std.heap.wasm_allocator);
var input: []u8 = &.{};
var output: []const u8 = "";

export fn reserve(len: usize) ?[*]u8 {
    _ = arena.reset(.free_all);
    output = "";
    input = arena.allocator().alloc(u8, len) catch return null;
    return input.ptr;
}

export fn outputPtr() [*]const u8 {
    return output.ptr;
}

/// Input: each argument followed by NUL, which no argument can contain.
export fn command(stdin_is_tty: bool) isize {
    return finish(runCommand(stdin_is_tty));
}

/// Input: daemon stdin bytes.
export fn frames() isize {
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    return finish(keep(&out, check.frames(arena.allocator(), &out.writer, input)));
}

/// Input: transcript JSONL. `format`: 0 text, 1 json, 2 stream-json.
export fn result(format: u8) isize {
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    return finish(keep(&out, check.result(arena.allocator(), &out.writer, input, switch (format) {
        0 => .text,
        1 => .json,
        else => .stream_json,
    })));
}

fn runCommand(stdin_is_tty: bool) ![]const u8 {
    const a = arena.allocator();
    var argv: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, input, 0);
    while (it.next()) |token| if (it.index != null) try argv.append(a, token);
    var out: std.Io.Writer.Allocating = .init(a);
    return keep(&out, check.command(a, &out.writer, argv.items, stdin_is_tty));
}

fn keep(out: *std.Io.Writer.Allocating, done: anyerror!void) ![]const u8 {
    try done;
    return out.written();
}

/// Length of the output, or `-1 - length` of an error name.
fn finish(done: anyerror![]const u8) isize {
    if (done) |bytes| {
        output = bytes;
        return @intCast(bytes.len);
    } else |err| {
        output = @errorName(err);
        return -1 - @as(isize, @intCast(output.len));
    }
}
