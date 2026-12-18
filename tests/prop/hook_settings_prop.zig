//! Property-based & fuzz tests for `hook/settings.zig`.
const std = @import("std");
const claude_p = @import("claude_p");
const settings = claude_p.hook.settings;
const raw_fuzz = @import("../raw_fuzz.zig");
const repeat = @import("repeat").bytes;
const testing = std.testing;

fn unquoteSinglePosix(allocator: std.mem.Allocator, quoted: []const u8) ![]u8 {
    try testing.expect(quoted.len >= 2 and quoted[0] == '\'' and quoted[quoted.len - 1] == '\'');
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 1;
    const end = quoted.len - 1;
    while (i < end) {
        if (quoted[i] == '\'') {
            try testing.expect(i + 3 <= end and std.mem.eql(u8, quoted[i .. i + 4], "'\\''"));
            try out.append(allocator, '\'');
            i += 4;
        } else {
            try out.append(allocator, quoted[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

test "prop: shellSingleQuote round-trips arbitrary bytes cleanly" {
    var prng = std.Random.DefaultPrng.init(0x5e77_0001);
    const rng = prng.random();
    for (0..256) |_| {
        const len = rng.intRangeAtMost(usize, 0, 64);
        const buf = try testing.allocator.alloc(u8, len);
        defer testing.allocator.free(buf);
        rng.bytes(buf);
        const q = try settings.shellSingleQuote(testing.allocator, buf);
        defer testing.allocator.free(q);
        const decoded = try unquoteSinglePosix(testing.allocator, q);
        defer testing.allocator.free(decoded);
        try testing.expectEqualStrings(buf, decoded);
    }
}

test "prop: jsonNestingDepth never exceeds len and ignores braces inside strings" {
    var prng = std.Random.DefaultPrng.init(0x5e77_0002);
    const rng = prng.random();
    const alphabet = "{}[]\"\\abc123,: ";
    for (0..256) |_| {
        const len = rng.intRangeAtMost(usize, 0, 96);
        const buf = try testing.allocator.alloc(u8, len);
        defer testing.allocator.free(buf);
        for (buf) |*b| b.* = alphabet[rng.intRangeLessThan(usize, 0, alphabet.len)];
        try testing.expect(settings.jsonNestingDepth(buf) <= len);
    }
    try testing.expectEqual(@as(usize, 1), settings.jsonNestingDepth("{\"s\":\"{{[[}}]]\\\"{{[\"}"));
    try testing.expectEqual(@as(usize, 0), settings.jsonNestingDepth("\"[[[{{{]]}\""));
}

test "prop: validateExtraSettings rejects disableAllHooks, non-objects, and excessive depth" {
    try testing.expectError(
        error.InvalidExtraSettings,
        settings.validateExtraSettings(testing.allocator, .{ .extra_settings_json = "{\"disableAllHooks\":true}" }),
    );
    try testing.expectError(
        error.InvalidExtraSettings,
        settings.validateExtraSettings(testing.allocator, .{ .extra_settings_json = "[1,2,3]" }),
    );
    const deep = "{\"x\":" ++ repeat("[", settings.max_extra_settings_depth + 2) ++
        repeat("]", settings.max_extra_settings_depth + 2) ++ "}";
    try testing.expectError(
        error.InvalidExtraSettings,
        settings.validateExtraSettings(testing.allocator, .{ .extra_settings_json = deep }),
    );
}

test "fuzz: validateExtraSettings and buildSettingsJson round-trip valid JSON" {
    try raw_fuzz.run({}, struct {
        fn check(_: void, input: []const u8) !void {
            if (input.len == 0) return;
            const opts: settings.CreateOptions = .{ .extra_settings_json = input };
            const valid = if (settings.validateExtraSettings(testing.allocator, opts)) true else |_| false;
            if (valid) {
                const json = try settings.buildSettingsJson(testing.allocator, "/tmp/claude-p-prop/hook.sh", opts);
                defer testing.allocator.free(json);
                var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
                defer parsed.deinit();
                try testing.expect(parsed.value == .object);
                try testing.expect(parsed.value.object.get("hooks") != null);
            }
        }
    }.check, .{ .corpus = &.{
        "{\"ok\":true}",
        "{\"disableAllHooks\":true}",
        "{\"a\":[1,2,3]}",
        "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"true\"}]}]}}",
        "not json",
    } });
}
