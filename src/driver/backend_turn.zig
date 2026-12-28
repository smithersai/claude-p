//! Turn-end readers for Codex rollouts and Gemini CLI session files.
const std = @import("std");
const transcript_mod = @import("../transcript.zig");

const file = transcript_mod.file;
const Usage = file.Usage;
const objectField = file.objectField;
const stringField = file.stringField;
const unsignedField = file.unsignedField;

/// Outcome of one finished turn, owning `text`.
pub const TurnEnd = struct {
    text: []u8,
    is_error: bool = false,
    usage: Usage = .{},
    responses: u32 = 0,

    /// Convert into a `Summary`, taking ownership of `text`.
    pub fn intoSummary(
        self: TurnEnd,
        allocator: std.mem.Allocator,
        session_id: []const u8,
    ) error{OutOfMemory}!transcript_mod.Summary {
        errdefer allocator.free(self.text);
        const sid = try allocator.dupe(u8, session_id);
        errdefer allocator.free(sid);
        return .{
            .final_text = self.text,
            .session_id = sid,
            .is_error = self.is_error,
            .num_turns = @max(self.responses, 1),
            .total_cost_usd = 0.0,
            .usage = self.usage,
            .jsonl_replay = try allocator.dupe(u8, ""),
        };
    }
};

/// Incremental reader of a Codex rollout. Codex records `task_complete` once, after every
/// `Stop` hook has let the turn finish, and also when the model request failed and no
/// `Stop` hook ran. The rollout is therefore the turn-end signal, not the hook.
pub const CodexRollout = struct {
    pos: u64 = 0,
    usage: Usage = .{},
    responses: u32 = 0,

    /// Read complete new lines from `path`; return the end of `turn_id` when recorded.
    pub fn poll(
        self: *CodexRollout,
        allocator: std.mem.Allocator,
        path: []const u8,
        turn_id: []const u8,
    ) !?TurnEnd {
        std.debug.assert(turn_id.len > 0);
        const bytes = (try file.readSliceFromOffset(allocator, path, self.pos)) orelse return null;
        defer allocator.free(bytes);
        var start: usize = 0;
        while (std.mem.indexOfScalarPos(u8, bytes, start, '\n')) |nl| {
            const line = bytes[start..nl];
            start = nl + 1;
            const end = try self.feed(allocator, line, turn_id);
            self.pos += line.len + 1;
            if (end) |found| return found;
        }
        return null;
    }

    /// Apply one rollout line. Unparseable lines and unrelated records are ignored.
    pub fn feed(self: *CodexRollout, allocator: std.mem.Allocator, line: []const u8, turn_id: []const u8) !?TurnEnd {
        if (!mentionsTurnState(line)) return null;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const root = (try parseObject(arena.allocator(), line)) orelse return null;
        const payload = objectField(root, "payload") orelse return null;
        const outer = stringField(root, "type") orelse return null;
        if (std.mem.eql(u8, outer, "token_usage_record")) {
            self.responses +|= 1;
            return null;
        }
        if (!std.mem.eql(u8, outer, "event_msg")) return null;
        const kind = stringField(payload, "type") orelse return null;
        if (std.mem.eql(u8, kind, "token_count")) {
            const info = objectField(payload, "info") orelse return null;
            if (objectField(info, "total_token_usage")) |total| self.usage = codexUsage(total);
            return null;
        }
        const completed = std.mem.eql(u8, kind, "task_complete");
        if (!completed and !std.mem.eql(u8, kind, "turn_aborted")) return null;
        if (!std.mem.eql(u8, stringField(payload, "turn_id") orelse return null, turn_id)) return null;
        const failure = if (objectField(payload, "error")) |err| stringField(err, "message") else null;
        const text = failure orelse if (completed)
            stringField(payload, "last_agent_message") orelse ""
        else
            stringField(payload, "reason") orelse "turn aborted";
        return .{
            .text = try allocator.dupe(u8, text),
            .is_error = failure != null or !completed,
            .usage = self.usage,
            .responses = self.responses,
        };
    }
};

fn mentionsTurnState(line: []const u8) bool {
    for ([_][]const u8{ "\"task_complete\"", "\"token_count\"", "\"token_usage_record\"", "\"turn_aborted\"" }) |needle| {
        if (std.mem.indexOf(u8, line, needle) != null) return true;
    }
    return false;
}

fn parseObject(arena: std.mem.Allocator, line: []const u8) error{OutOfMemory}!?std.json.ObjectMap {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return if (value == .object) value.object else null;
}

/// Codex counts cached tokens inside `input_tokens`; the result envelope reports them apart.
fn codexUsage(obj: std.json.ObjectMap) Usage {
    const cached = unsignedField(u64, obj, "cached_input_tokens") orelse 0;
    return .{
        .input_tokens = (unsignedField(u64, obj, "input_tokens") orelse 0) -| cached,
        .output_tokens = unsignedField(u64, obj, "output_tokens") orelse 0,
        .cache_read_input_tokens = cached,
    };
}

/// Text Gemini CLI puts in `AfterAgent` when the model returned none.
pub const gemini_no_text = "[no response text]";

/// Combine an `AfterAgent` response with the session file. Gemini fires `AfterAgent` with
/// `gemini_no_text` after a failed request, so only the session file separates an error
/// from an empty answer. Records with the same `id` are updates; the last one wins.
pub fn geminiTurnEnd(allocator: std.mem.Allocator, session: []const u8, response: []const u8) !TurnEnd {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var by_id: std.StringArrayHashMapUnmanaged(Usage) = .empty;
    var failure: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, session, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const obj = (try parseObject(a, line)) orelse continue;
        const kind = stringField(obj, "type") orelse continue;
        if (std.mem.eql(u8, kind, "error")) {
            failure = stringField(obj, "content") orelse "Gemini CLI reported an error";
        } else if (std.mem.eql(u8, kind, "gemini")) {
            failure = null;
            const id = stringField(obj, "id") orelse continue;
            const entry = try by_id.getOrPut(a, id);
            if (!entry.found_existing) entry.value_ptr.* = .{};
            if (objectField(obj, "tokens")) |tokens| entry.value_ptr.* = geminiUsage(tokens);
        }
    }
    var usage: Usage = .{};
    for (by_id.values()) |one| usage.add(one);
    const answer = if (std.mem.eql(u8, response, gemini_no_text)) "" else response;
    return .{
        .text = try allocator.dupe(u8, failure orelse answer),
        .is_error = failure != null,
        .usage = usage,
        .responses = std.math.cast(u32, by_id.count()) orelse std.math.maxInt(u32),
    };
}

fn geminiUsage(obj: std.json.ObjectMap) Usage {
    const cached = unsignedField(u64, obj, "cached") orelse 0;
    return .{
        .input_tokens = (unsignedField(u64, obj, "input") orelse 0) -| cached,
        .output_tokens = (unsignedField(u64, obj, "output") orelse 0) +| (unsignedField(u64, obj, "thoughts") orelse 0),
        .cache_read_input_tokens = cached,
    };
}

// -------- tests --------
const testing = std.testing;

// Records below are shortened from sessions of Codex 0.169.1 and Gemini CLI 0.74.1.
const codex_ok =
    \\{"type":"event_msg","payload":{"type":"task_started","turn_id":"t1"}}
    \\{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"\"task_complete\""}]}}
    \\{"type":"token_usage_record","payload":{"turn_id":"t1","usage":{"input_tokens":11}}}
    \\{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":11,"cached_input_tokens":3,"output_tokens":5}}}}
    \\{"type":"token_usage_record","payload":{"turn_id":"t1","usage":{"input_tokens":11}}}
    \\{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":22,"cached_input_tokens":6,"output_tokens":10}}}}
    \\{"type":"event_msg","payload":{"type":"token_count","info":null}}
    \\
;

fn endLine(comptime fields: []const u8) []const u8 {
    return "{\"type\":\"event_msg\",\"payload\":{" ++ fields ++ "}}\n";
}

fn feedAll(rollout: *CodexRollout, text: []const u8, turn_id: []const u8) !?TurnEnd {
    var it = std.mem.tokenizeScalar(u8, text, '\n');
    while (it.next()) |line| if (try rollout.feed(testing.allocator, line, turn_id)) |end| return end;
    return null;
}

test "CodexRollout: reports the final text and session usage for its own turn" {
    var rollout: CodexRollout = .{};
    try testing.expect(try feedAll(&rollout, codex_ok, "t1") == null);
    const other = endLine("\"type\":\"task_complete\",\"turn_id\":\"t0\",\"last_agent_message\":\"old\"");
    try testing.expect(try feedAll(&rollout, other, "t1") == null);
    const end = (try feedAll(&rollout, endLine("\"type\":\"task_complete\",\"turn_id\":\"t1\",\"last_agent_message\":\"hi\""), "t1")).?;
    defer testing.allocator.free(end.text);
    try testing.expectEqualStrings("hi", end.text);
    try testing.expect(!end.is_error);
    try testing.expectEqual(@as(u32, 2), end.responses);
    try testing.expectEqual(Usage{ .input_tokens = 16, .output_tokens = 10, .cache_read_input_tokens = 6 }, end.usage);
}

test "CodexRollout: a failed request ends the turn as an error without a Stop hook" {
    var rollout: CodexRollout = .{};
    const end = (try feedAll(&rollout, endLine("\"type\":\"task_complete\",\"turn_id\":\"t1\",\"last_agent_message\":null,\"error\":{\"message\":\"refused\"}"), "t1")).?;
    defer testing.allocator.free(end.text);
    try testing.expect(end.is_error);
    try testing.expectEqualStrings("refused", end.text);
}

test "CodexRollout: an aborted turn is an error" {
    var rollout: CodexRollout = .{};
    const end = (try feedAll(&rollout, endLine("\"type\":\"turn_aborted\",\"turn_id\":\"t1\",\"reason\":\"interrupted\""), "t1")).?;
    defer testing.allocator.free(end.text);
    try testing.expect(end.is_error);
    try testing.expectEqualStrings("interrupted", end.text);
}

test "CodexRollout: poll waits for a complete line and does not reread earlier ones" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const done = comptime endLine("\"type\":\"task_complete\",\"turn_id\":\"t1\",\"last_agent_message\":\"hi\"");
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "r.jsonl", .data = codex_ok ++ done[0 .. done.len - 1] });
    const path = try platform.realPathAlloc(tmp.dir, "r.jsonl", testing.allocator);
    defer testing.allocator.free(path);
    var rollout: CodexRollout = .{};
    try testing.expect(try rollout.poll(testing.allocator, path, "t1") == null);
    try testing.expect(try rollout.poll(testing.allocator, path, "t1") == null);
    try testing.expectEqual(@as(u64, codex_ok.len), rollout.pos);
    try testing.expectEqual(@as(u32, 2), rollout.responses);
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "r.jsonl", .data = codex_ok ++ done });
    const end = (try rollout.poll(testing.allocator, path, "t1")).?;
    defer testing.allocator.free(end.text);
    try testing.expectEqualStrings("hi", end.text);
}

test "geminiTurnEnd: updated records count once and usage is summed" {
    const end = try geminiTurnEnd(testing.allocator,
        \\{"sessionId":"s","kind":"main"}
        \\{"id":"u","type":"user","content":[{"text":"hi"}]}
        \\{"id":"a","type":"gemini","content":"","tokens":{"input":13,"output":7,"cached":4,"thoughts":1}}
        \\{"id":"a","type":"gemini","content":"","tokens":{"input":13,"output":7,"cached":4,"thoughts":1},"toolCalls":[]}
        \\{"$set":{"lastUpdated":"x"}}
        \\{"id":"b","type":"gemini","content":"done","tokens":{"input":20,"output":2,"cached":0,"thoughts":0}}
    , "done");
    defer testing.allocator.free(end.text);
    try testing.expectEqualStrings("done", end.text);
    try testing.expect(!end.is_error);
    try testing.expectEqual(@as(u32, 2), end.responses);
    try testing.expectEqual(Usage{ .input_tokens = 29, .output_tokens = 10, .cache_read_input_tokens = 4 }, end.usage);
}

test "geminiTurnEnd: a failed request is an error even though AfterAgent fired" {
    const end = try geminiTurnEnd(testing.allocator,
        \\{"id":"u","type":"user","content":[{"text":"hi"}]}
        \\{"id":"e","type":"error","content":"[API Error: refused]"}
        \\{"id":"i","type":"info","content":"This request failed."}
    , gemini_no_text);
    defer testing.allocator.free(end.text);
    try testing.expect(end.is_error);
    try testing.expectEqualStrings("[API Error: refused]", end.text);
}

test "geminiTurnEnd: an answer after a retried error is not an error" {
    const end = try geminiTurnEnd(testing.allocator,
        \\{"id":"e","type":"error","content":"retrying"}
        \\{"id":"a","type":"gemini","content":"ok"}
    , "ok");
    defer testing.allocator.free(end.text);
    try testing.expect(!end.is_error);
    try testing.expectEqualStrings("ok", end.text);
}

test "geminiTurnEnd: the empty-answer placeholder is not returned as text" {
    const end = try geminiTurnEnd(testing.allocator, "", gemini_no_text);
    defer testing.allocator.free(end.text);
    try testing.expectEqualStrings("", end.text);
}

fn turnEndsUnderAllocationFailure(allocator: std.mem.Allocator) !void {
    var rollout: CodexRollout = .{};
    const end = (try rollout.feed(allocator, endLine("\"type\":\"task_complete\",\"turn_id\":\"t1\",\"last_agent_message\":\"hi\""), "t1")).?;
    var summary = try end.intoSummary(allocator, "s");
    summary.deinit(allocator);
    const gemini = try geminiTurnEnd(allocator, "{\"id\":\"a\",\"type\":\"gemini\",\"tokens\":{\"input\":1}}", "ok");
    allocator.free(gemini.text);
}

test "turn readers release everything on allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, turnEndsUnderAllocationFailure, .{});
}

const platform = @import("platform");
