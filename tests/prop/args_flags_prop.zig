//! Property & fuzz tests for `args/flags.zig` (flag table matching and hook parsing).
const std = @import("std");
const claude_p = @import("claude_p");

const flags = claude_p.args.flags;
const raw_fuzz = @import("../raw_fuzz.zig");
const testing = std.testing;

fn referenceRejected(input: []const u8) bool {
    const eq = std.mem.indexOfScalar(u8, input, '=');
    const name = if (eq) |i| input[0..i] else input;
    if (name.len > 2 and name[0] == '-' and name[1] != '-' and std.mem.indexOfScalar(u8, name[1..], 'p') != null) {
        return true;
    }
    for (flags.rejected_flags) |rf| {
        if (std.mem.eql(u8, name, rf)) return true;
    }
    return false;
}

fn fuzzFlagMatchers(_: void, input: []const u8) anyerror!void {
    if (input.len == 0) return;

    const fmt = flags.OutputFormat.fromString(input);
    if (std.mem.eql(u8, input, "text")) {
        try testing.expectEqual(flags.OutputFormat.text, fmt.?);
    } else if (std.mem.eql(u8, input, "json")) {
        try testing.expectEqual(flags.OutputFormat.json, fmt.?);
    } else if (std.mem.eql(u8, input, "stream-json")) {
        try testing.expectEqual(flags.OutputFormat.stream_json, fmt.?);
    } else {
        try testing.expect(fmt == null);
    }

    try testing.expectEqual(referenceRejected(input), flags.isRejectedFlag(input));
    _ = flags.isKnownBoolean(input);
    _ = flags.matchFlag(input, flags.value_flag_table);

    if (std.mem.indexOfScalar(u8, input, '=')) |eq| {
        if (eq > 0 and eq + 1 < input.len) {
            const parsed = try flags.parseExtraHook(input);
            try testing.expectEqualStrings(input[0..eq], parsed.event);
            try testing.expectEqualStrings(input[eq + 1 ..], parsed.command);
        } else {
            try testing.expectError(flags.ParseError.BadExtraHook, flags.parseExtraHook(input));
        }
    } else {
        try testing.expectError(flags.ParseError.BadExtraHook, flags.parseExtraHook(input));
    }

    if (std.fmt.parseInt(u32, input, 10)) |want| {
        try testing.expectEqual(want, try flags.parseU32(input));
    } else |_| {
        try testing.expectError(flags.ParseError.BadInteger, flags.parseU32(input));
    }
}

test "fuzz: args/flags matchers satisfy exact oracles on arbitrary inputs" {
    try raw_fuzz.run({}, fuzzFlagMatchers, .{
        .corpus = &.{
            "--print",
            "--print=1",
            "-abc",
            "-apb=val",
            "--verbose",
            "--model=opus",
            "stream-json",
            "text",
            "json",
            "Stop=echo 1=2",
            "=missing-event",
            "Stop=",
            "3000",
            "4294967295",
            "4294967296",
            "--bare",
        },
    });
}
