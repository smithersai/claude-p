//! Provisional Stop confirmation and final transcript/Stop summary resolution.
const std = @import("std");
const hook_mod = @import("../hook.zig");
const stream_mod = @import("../stream.zig");
const transcript_mod = @import("../transcript.zig");
const env = @import("env.zig");
const watchdog = @import("watchdog.zig");
const runtime = @import("runtime.zig");

const Options = env.Options;
const RunError = env.RunError;

/// Mutable Stop-hook and transcript tracking state resolved at turn completion.
pub const FinalizerState = struct {
    allocator: std.mem.Allocator,
    opts: Options = .{ .prompt = "hi" },
    deadline_ns: i128 = std.math.maxInt(i128),
    streaming: bool = false,
    transcript_path: ?[]u8 = null,
    pre_prompt_transcript_offset: ?u64 = null,
    stop_payload_owned: ?[]u8 = null,
    stop_failed: bool = false,
    confirm_until: i128 = 0,
    session_id: ?[]u8 = null,
    scan: watchdog.stop_scan.StopCursor = .{},
    resumed: bool = false,
    inode: ?std.Io.File.INode = null,
    observed_size: ?u64 = null,
    minimum: ?u64 = null,
    stop_last: ?[]u8 = null,
    tailer: ?stream_mod.Tailer = null,
    total_lines_streamed: usize = 0,

    /// Free all owned paths, Stop payloads, and any open transcript tailer.
    pub fn deinit(self: *FinalizerState) void {
        if (self.session_id) |id| self.allocator.free(id);
        if (self.transcript_path) |p| self.allocator.free(p);
        if (self.stop_payload_owned) |p| self.allocator.free(p);
        if (self.stop_last) |a| self.allocator.free(a);
        if (self.tailer) |*t| t.deinit();
    }

    /// Discard all offsets tied to the previous file generation.
    pub fn resetTranscript(self: *FinalizerState) void {
        if (self.tailer) |*t| t.deinit();
        self.tailer = null;
        self.scan = .{};
        self.inode = null;
        self.observed_size = null;
        self.minimum = null;
        self.pre_prompt_transcript_offset = null;
    }

    /// Snapshot before typing, or recover from records appended since an
    /// unfamiliar resumed file was first observed. Never replay its old prefix.
    pub fn refresh(self: *FinalizerState, before_prompt: bool) RunError!void {
        const path = self.transcript_path orelse return;
        const file = transcript_mod.openTranscriptRegularFile(path) catch {
            if (self.inode != null) self.resetTranscript();
            return;
        };
        var close = true;
        defer if (close) file.close(platform.io());
        const stat = file.stat(platform.io()) catch return;
        if ((self.inode != null and self.inode != stat.inode) or
            stat.size < (self.observed_size orelse 0) or
            (self.tailer != null and stat.size < self.tailer.?.pos)) self.resetTranscript();
        self.inode = stat.inode;
        const changed = self.observed_size != stat.size;
        self.observed_size = stat.size;
        if (before_prompt) self.pre_prompt_transcript_offset = stat.size;
        if (self.pre_prompt_transcript_offset == null) {
            if (self.resumed) {
                if (self.minimum == null) self.minimum = stat.size;
                if (!changed or stat.size <= self.minimum.?) return;
                self.pre_prompt_transcript_offset = watchdog.stop_scan.promptOffsetFrom(
                    self.allocator,
                    file,
                    self.opts.prompt,
                    self.minimum.?,
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => null,
                };
            } else self.pre_prompt_transcript_offset = 0;
        }
        const offset = self.pre_prompt_transcript_offset orelse return;
        self.scan.pos = @max(offset, self.scan.pos);
        if (self.tailer == null) {
            self.tailer = .{ .allocator = self.allocator, .file = file, .pos = offset };
            close = false;
        }
    }

    /// Record a `Stop` or `StopFailure` hook payload and compute its confirmation deadline.
    pub fn recordStop(self: *FinalizerState, is_failure: bool, payload: []const u8) RunError!void {
        std.debug.assert(self.opts.prompt.len > 0);
        const replacement = try self.allocator.dupe(u8, payload);
        self.scan.begin(watchdog.transcriptSize(self.transcript_path) orelse 0, self.stop_payload_owned != null);
        if (self.stop_payload_owned) |old| self.allocator.free(old);
        self.stop_payload_owned = replacement;
        if (self.stop_last) |old| self.allocator.free(old);
        self.stop_last = null;
        self.stop_last = try hook_mod.extractLastAssistantMessage(self.allocator, payload);
        self.stop_failed = is_failure;
        self.confirm_until = @min(
            self.deadline_ns,
            watchdog.monotonicNs() + watchdog.stopConfirmationNs(self.opts.extra_hooks),
        );
    }

    /// Confirm or cancel a provisional `Stop` hook using transcript records and grace window.
    pub fn checkProvisionalStop(self: *FinalizerState) RunError!bool {
        const payload = self.stop_payload_owned orelse return false;
        try self.refresh(false);
        const status: watchdog.StopSummaryStatus = scan: {
            const t = self.tailer orelse break :scan .none;
            const size = self.observed_size orelse break :scan .none;
            if (size <= self.scan.pos) break :scan .none;
            break :scan self.scan.read(
                self.allocator,
                t.file,
                size,
                self.stop_last,
                self.opts.prompt,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => .none,
            };
        };
        const expired = watchdog.monotonicNs() >= self.confirm_until;
        if (status == .continued or (status == .none and expired and self.scan.activity)) {
            self.allocator.free(payload);
            self.stop_payload_owned = null;
            return false;
        }
        return status == .confirmed or expired;
    }

    /// Decide whether a parsed transcript summary can be accepted for this turn.
    pub fn acceptParsedSummary(
        self: *FinalizerState,
        parsed: *transcript_mod.Summary,
        attempt: usize,
    ) RunError!bool {
        std.debug.assert(attempt < 20);
        if (self.stop_failed) {
            if (try hook_mod.failureDescription(self.allocator, self.stop_payload_owned.?)) |msg| {
                self.allocator.free(parsed.final_text);
                parsed.final_text = msg;
            }
            parsed.is_error = true;
            if (parsed.subtype) |sub| if (std.mem.eql(u8, sub, "success")) {
                self.allocator.free(sub);
                parsed.subtype = null;
            };
            return true;
        }
        const matches = watchdog.finalTextMatchesStop(parsed.final_text, self.stop_last);
        if ((parsed.final_text.len > 0 or parsed.is_error) and matches) return true;
        if ((attempt == 19 or watchdog.monotonicNs() >= self.deadline_ns) and !matches) {
            try watchdog.preferStopText(self.allocator, parsed, self.stop_last);
            return true;
        }
        return false;
    }

    /// Build a minimal `Summary` directly from the authoritative `Stop` hook payload.
    pub fn fallbackStopSummary(self: *FinalizerState) RunError!transcript_mod.Summary {
        std.debug.assert(!self.stop_failed);
        const payload = self.stop_payload_owned orelse return RunError.TranscriptUnavailable;
        const text = self.stop_last orelse return RunError.TranscriptUnavailable;
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) return RunError.TranscriptUnavailable;
        const final_text = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(final_text);
        const sid = try self.hookSessionId(payload);
        errdefer self.allocator.free(sid);
        return .{
            .final_text = final_text,
            .session_id = sid,
            .is_error = false,
            .num_turns = 1,
            .total_cost_usd = 0.0,
            .duration_api_ms = 0,
            .usage = .{},
            .jsonl_replay = try self.allocator.dupe(u8, ""),
        };
    }

    fn hookSessionId(self: *FinalizerState, payload: []const u8) ![]u8 {
        if (try hook_mod.extractSessionId(self.allocator, payload)) |id| {
            if (id.len > 0) return id;
            self.allocator.free(id);
        }
        return self.allocator.dupe(u8, self.session_id orelse "");
    }

    fn candidate(self: *FinalizerState) RunError!?transcript_mod.Summary {
        const t = if (self.tailer) |*t| t else return null;
        if (self.streaming) {
            self.total_lines_streamed += try runtime.pumpStream(t, self.opts.stream_writer.?);
        }
        const bytes = (transcript_mod.file.readOpenedSlice(
            self.allocator,
            t.file,
            self.pre_prompt_transcript_offset.?,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        }) orelse return null;
        defer self.allocator.free(bytes);
        return transcript_mod.parseWithOptions(self.allocator, bytes, .{
            .keep_replay = self.opts.retain_replay and self.opts.stream_writer == null,
            .stop_text = if (self.stop_failed) null else self.stop_last,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
    }

    /// Parse the final turn summary from the transcript with Stop-payload fallbacks.
    pub fn resolveFinalSummary(self: *FinalizerState) RunError!transcript_mod.Summary {
        std.debug.assert(self.stop_failed or self.stop_payload_owned != null);
        var last: ?transcript_mod.Summary = null;
        defer if (last) |*s| s.deinit(self.allocator);
        if (self.transcript_path != null) {
            for (0..20) |attempt| {
                if (watchdog.isInterrupted()) return error.Interrupted;
                const inode = self.inode;
                const size = self.observed_size orelse 0;
                try self.refresh(false);
                if (inode != self.inode or (self.observed_size orelse 0) < size) {
                    if (last) |*s| s.deinit(self.allocator);
                    last = null;
                }
                if (try self.candidate()) |parsed| {
                    if (last) |*s| s.deinit(self.allocator);
                    last = parsed;
                }
                if (last) |*s| {
                    if (self.stop_failed or s.is_error or !s.ends_in_tool_use) {
                        if (try self.acceptParsedSummary(s, attempt)) break;
                    }
                }
                const remaining = self.deadline_ns - watchdog.monotonicNs();
                if (self.stop_failed or attempt == 19 or remaining <= 0) break;
                platform.sleep(@intCast(@min(remaining, 20 * std.time.ns_per_ms)));
            }
        }
        // Wait out the flush window for an empty final message. A tool call
        // alone still needs a subsequent assistant message or explicit Stop text.
        if (last) |*s| {
            if (s.ends_in_tool_use and !s.is_error) return self.fallbackStopSummary();
            if (!self.stop_failed) try watchdog.preferStopText(self.allocator, s, self.stop_last);
            if (s.session_id.len == 0) s.session_id = try self.hookSessionId(self.stop_payload_owned.?);
            const result = s.*;
            last = null;
            return result;
        }
        if (self.stop_failed) {
            var summary = try watchdog.synthesizeStopFailureSummary(self.allocator, self.stop_payload_owned.?);
            errdefer summary.deinit(self.allocator);
            if (summary.session_id.len == 0)
                summary.session_id = try self.allocator.dupe(u8, self.session_id orelse "");
            return summary;
        }
        return self.fallbackStopSummary();
    }
};

// -------- tests --------
const testing = std.testing;

test "FinalizerState: deinit frees owned buffers cleanly" {
    var f: FinalizerState = .{ .allocator = testing.allocator };
    f.transcript_path = try testing.allocator.dupe(u8, "/tmp/x.jsonl");
    f.stop_payload_owned = try testing.allocator.dupe(u8, "{}");
    f.stop_last = try testing.allocator.dupe(u8, "done");
    f.deinit();
}

test "FinalizerState: recordStop stores Stop text and deadline" {
    var f: FinalizerState = .{ .allocator = testing.allocator };
    defer f.deinit();
    try f.recordStop(false, "{\"last_assistant_message\":\"ok\"}");
    try testing.expect(!f.stop_failed);
    try testing.expectEqualStrings("ok", f.stop_last.?);
    try testing.expect(f.confirm_until > 0);
}

test "FinalizerState: recordStop marks stop_failed on StopFailure" {
    var f: FinalizerState = .{ .allocator = testing.allocator };
    defer f.deinit();
    try f.recordStop(true, "{\"error\":\"boom\"}");
    try testing.expect(f.stop_failed);
    try testing.expect(f.stop_payload_owned != null);
}

test "FinalizerState: recordStop replaces previous payload without leaking" {
    var f: FinalizerState = .{ .allocator = testing.allocator };
    defer f.deinit();
    try f.recordStop(false, "{\"last_assistant_message\":\"first\"}");
    try f.recordStop(false, "{\"last_assistant_message\":\"second\"}");
    try testing.expectEqualStrings("second", f.stop_last.?);
}

test "FinalizerState: checkProvisionalStop returns false without Stop payload" {
    var f: FinalizerState = .{ .allocator = testing.allocator };
    defer f.deinit();
    try testing.expect(!try f.checkProvisionalStop());
}

test "FinalizerState: checkProvisionalStop confirms once deadline passes" {
    var f: FinalizerState = .{
        .allocator = testing.allocator,
        .stop_payload_owned = try testing.allocator.dupe(u8, "{}"),
    };
    defer f.deinit();
    try testing.expect(try f.checkProvisionalStop());
}

test "FinalizerState: checkProvisionalStop waits before confirm_until" {
    var f: FinalizerState = .{
        .allocator = testing.allocator,
        .stop_payload_owned = try testing.allocator.dupe(u8, "{}"),
        .confirm_until = std.math.maxInt(i128),
    };
    defer f.deinit();
    try testing.expect(!try f.checkProvisionalStop());
}

test "FinalizerState: checkProvisionalStop cancels on tool_use continuation" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const line = "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\"}]}}\n";
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "t.jsonl", .data = line });
    var f: FinalizerState = .{
        .allocator = testing.allocator,
        .transcript_path = try platform.realPathAlloc(tmp.dir, "t.jsonl", testing.allocator),
        .stop_payload_owned = try testing.allocator.dupe(u8, "{}"),
        .confirm_until = std.math.maxInt(i128),
    };
    defer f.deinit();
    try testing.expect(!try f.checkProvisionalStop());
    try testing.expect(f.stop_payload_owned != null);
    f.confirm_until = 0;
    try testing.expect(!try f.checkProvisionalStop());
    try testing.expect(f.stop_payload_owned == null);
}

test "FinalizerState: checkProvisionalStop confirms immediately on stop_hook_summary false" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const line = "{\"type\":\"system\",\"subtype\":\"stop_hook_summary\",\"preventedContinuation\":false}\n";
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "t.jsonl", .data = line });
    var f: FinalizerState = .{
        .allocator = testing.allocator,
        .transcript_path = try platform.realPathAlloc(tmp.dir, "t.jsonl", testing.allocator),
        .stop_payload_owned = try testing.allocator.dupe(u8, "{}"),
        .confirm_until = std.math.maxInt(i128),
    };
    defer f.deinit();
    try testing.expect(try f.checkProvisionalStop());
}

test "FinalizerState: fallbackStopSummary succeeds on valid Stop payload" {
    var f: FinalizerState = .{
        .allocator = testing.allocator,
        .stop_payload_owned = try testing.allocator.dupe(u8, "{\"session_id\":\"s-1\"}"),
        .stop_last = try testing.allocator.dupe(u8, "hello"),
    };
    defer f.deinit();
    var sum = try f.fallbackStopSummary();
    defer sum.deinit(testing.allocator);
    try testing.expectEqualStrings("hello", sum.final_text);
    try testing.expectEqualStrings("s-1", sum.session_id);
}

test "FinalizerState: fallbackStopSummary defaults empty session_id when absent" {
    var f: FinalizerState = .{
        .allocator = testing.allocator,
        .stop_payload_owned = try testing.allocator.dupe(u8, "{}"),
        .stop_last = try testing.allocator.dupe(u8, "ok"),
    };
    defer f.deinit();
    var sum = try f.fallbackStopSummary();
    defer sum.deinit(testing.allocator);
    try testing.expectEqualStrings("", sum.session_id);
}

test "FinalizerState: fallbackStopSummary rejects missing payload" {
    var f: FinalizerState = .{ .allocator = testing.allocator };
    defer f.deinit();
    try testing.expectError(RunError.TranscriptUnavailable, f.fallbackStopSummary());
}

test "FinalizerState: fallbackStopSummary rejects missing or blank stop_last" {
    var f: FinalizerState = .{
        .allocator = testing.allocator,
        .stop_payload_owned = try testing.allocator.dupe(u8, "{}"),
    };
    defer f.deinit();
    try testing.expectError(RunError.TranscriptUnavailable, f.fallbackStopSummary());
    f.stop_last = try testing.allocator.dupe(u8, "  \n");
    try testing.expectError(RunError.TranscriptUnavailable, f.fallbackStopSummary());
}

test "FinalizerState: acceptParsedSummary accepts matching text on first attempt" {
    var f: FinalizerState = .{
        .allocator = testing.allocator,
        .stop_last = try testing.allocator.dupe(u8, "answer"),
    };
    defer f.deinit();
    var parsed: transcript_mod.Summary = .{
        .final_text = try testing.allocator.dupe(u8, "answer"),
        .session_id = try testing.allocator.dupe(u8, "s"),
        .is_error = false,
        .num_turns = 1,
        .total_cost_usd = 0,
        .duration_api_ms = 0,
        .usage = .{},
        .jsonl_replay = try testing.allocator.dupe(u8, ""),
    };
    defer parsed.deinit(testing.allocator);
    try testing.expect(try f.acceptParsedSummary(&parsed, 0));
}

test "FinalizerState: acceptParsedSummary defers stale text until attempt 19" {
    var f: FinalizerState = .{
        .allocator = testing.allocator,
        .stop_last = try testing.allocator.dupe(u8, "fresh"),
    };
    defer f.deinit();
    var parsed: transcript_mod.Summary = .{
        .final_text = try testing.allocator.dupe(u8, "stale"),
        .session_id = try testing.allocator.dupe(u8, "s"),
        .is_error = false,
        .num_turns = 1,
        .total_cost_usd = 0,
        .duration_api_ms = 0,
        .usage = .{},
        .jsonl_replay = try testing.allocator.dupe(u8, ""),
    };
    defer parsed.deinit(testing.allocator);
    try testing.expect(!try f.acceptParsedSummary(&parsed, 0));
    try testing.expect(try f.acceptParsedSummary(&parsed, 19));
    try testing.expectEqualStrings("fresh", parsed.final_text);
}

test "FinalizerState: acceptParsedSummary accepts immediately when deadline elapsed" {
    var f: FinalizerState = .{
        .allocator = testing.allocator,
        .deadline_ns = 0,
        .stop_last = try testing.allocator.dupe(u8, "deadline-text"),
    };
    defer f.deinit();
    var parsed: transcript_mod.Summary = .{
        .final_text = try testing.allocator.dupe(u8, "stale"),
        .session_id = try testing.allocator.dupe(u8, "s"),
        .is_error = false,
        .num_turns = 1,
        .total_cost_usd = 0,
        .duration_api_ms = 0,
        .usage = .{},
        .jsonl_replay = try testing.allocator.dupe(u8, ""),
    };
    defer parsed.deinit(testing.allocator);
    try testing.expect(try f.acceptParsedSummary(&parsed, 0));
    try testing.expectEqualStrings("deadline-text", parsed.final_text);
}

test "FinalizerState: acceptParsedSummary overlays StopFailure error and clears success subtype" {
    var f: FinalizerState = .{
        .allocator = testing.allocator,
        .stop_failed = true,
        .stop_payload_owned = try testing.allocator.dupe(u8, "{\"error\":\"overloaded\"}"),
    };
    defer f.deinit();
    var parsed: transcript_mod.Summary = .{
        .final_text = try testing.allocator.dupe(u8, "old"),
        .session_id = try testing.allocator.dupe(u8, "s"),
        .is_error = false,
        .subtype = try testing.allocator.dupe(u8, "success"),
        .num_turns = 1,
        .total_cost_usd = 0,
        .duration_api_ms = 0,
        .usage = .{},
        .jsonl_replay = try testing.allocator.dupe(u8, ""),
    };
    defer parsed.deinit(testing.allocator);
    try testing.expect(try f.acceptParsedSummary(&parsed, 0));
    try testing.expect(parsed.is_error);
    try testing.expectEqualStrings("overloaded", parsed.final_text);
    try testing.expect(parsed.subtype == null);
}

test "FinalizerState: resolveFinalSummary synthesizes StopFailure without transcript" {
    var f: FinalizerState = .{
        .allocator = testing.allocator,
        .stop_failed = true,
        .stop_payload_owned = try testing.allocator.dupe(u8, "{\"session_id\":\"s\",\"error\":\"rate limit\"}"),
    };
    defer f.deinit();
    var sum = try f.resolveFinalSummary();
    defer sum.deinit(testing.allocator);
    try testing.expect(sum.is_error);
    try testing.expectEqualStrings("rate limit", sum.final_text);
}

test "FinalizerState: resolveFinalSummary parses regular transcript file cleanly" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const line = "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"hi!\"}]}}\n";
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "t.jsonl", .data = line });
    var f: FinalizerState = .{
        .allocator = testing.allocator,
        .transcript_path = try platform.realPathAlloc(tmp.dir, "t.jsonl", testing.allocator),
        .pre_prompt_transcript_offset = 0,
        .stop_payload_owned = try testing.allocator.dupe(u8, "{\"last_assistant_message\":\"hi!\"}"),
        .stop_last = try testing.allocator.dupe(u8, "hi!"),
    };
    defer f.deinit();
    var sum = try f.resolveFinalSummary();
    defer sum.deinit(testing.allocator);
    try testing.expectEqualStrings("hi!", sum.final_text);
}

test "FinalizerState: resolveFinalSummary keeps a textless final message but not a pending tool call" {
    const call = "{\"type\":\"assistant\",\"message\":{\"id\":\"m1\",\"content\":[{\"type\":\"tool_use\"}]," ++
        "\"usage\":{\"output_tokens\":7}}}\n";
    const end = "{\"type\":\"assistant\",\"message\":{\"id\":\"m2\",\"content\":[],\"usage\":{\"output_tokens\":2}}}\n";
    const draft = "{\"type\":\"assistant\",\"message\":{\"id\":\"m1\",\"content\":\"draft\"}}\n";
    for ([_][]const u8{ call ++ end, call, draft ++ call }, [_]bool{ true, false, false }) |jsonl, finished| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(platform.io(), .{ .sub_path = "t.jsonl", .data = jsonl });
        var f: FinalizerState = .{
            .allocator = testing.allocator,
            .transcript_path = try platform.realPathAlloc(tmp.dir, "t.jsonl", testing.allocator),
            .pre_prompt_transcript_offset = 0,
            .deadline_ns = watchdog.monotonicNs() + 50 * std.time.ns_per_ms,
            .session_id = try testing.allocator.dupe(u8, "start"),
            .stop_payload_owned = try testing.allocator.dupe(u8, "{}"),
        };
        defer f.deinit();
        if (!finished) {
            try testing.expectError(RunError.TranscriptUnavailable, f.resolveFinalSummary());
            try f.recordStop(false, "{\"last_assistant_message\":\"final\"}");
            var fallback = try f.resolveFinalSummary();
            defer fallback.deinit(testing.allocator);
            try testing.expectEqualStrings("final", fallback.final_text);
            try testing.expectEqualStrings("start", fallback.session_id);
            continue;
        }
        var sum = try f.resolveFinalSummary();
        defer sum.deinit(testing.allocator);
        try testing.expect(!sum.is_error);
        try testing.expectEqualStrings("", sum.final_text);
        try testing.expectEqualStrings("start", sum.session_id);
        try testing.expectEqual(2, sum.num_turns);
        try testing.expectEqual(@as(u64, 9), sum.usage.output_tokens);
    }
}

test "FinalizerState: resolveFinalSummary falls back to Stop text if transcript missing" {
    var f: FinalizerState = .{
        .allocator = testing.allocator,
        .transcript_path = try testing.allocator.dupe(u8, "/nonexistent/transcript.jsonl"),
        .pre_prompt_transcript_offset = 0,
        .deadline_ns = 0,
        .stop_payload_owned = try testing.allocator.dupe(u8, "{\"session_id\":\"s9\"}"),
        .stop_last = try testing.allocator.dupe(u8, "fallback"),
    };
    defer f.deinit();
    var sum = try f.resolveFinalSummary();
    defer sum.deinit(testing.allocator);
    try testing.expectEqualStrings("fallback", sum.final_text);
    try testing.expectEqualStrings("s9", sum.session_id);
}

const platform = @import("platform");

test "Stop before FIFO drain consumes a prewritten continuation exactly once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const line = "{\"type\":\"system\",\"subtype\":\"stop_hook_summary\",\"preventedContinuation\":true}\n";
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "t", .data = line });
    var f: FinalizerState = .{ .allocator = testing.allocator, .deadline_ns = 0 };
    defer f.deinit();
    f.transcript_path = try platform.realPathAlloc(tmp.dir, "t", testing.allocator);
    f.pre_prompt_transcript_offset = 0;
    try f.recordStop(false, "{\"last_assistant_message\":\"draft\"}");
    try testing.expect(!try f.checkProvisionalStop());
    try testing.expect(f.stop_payload_owned == null);
    try f.recordStop(false, "{\"last_assistant_message\":\"final\"}");
    try testing.expect(try f.checkProvisionalStop());
}

test "two coalesced Stops consume their own summaries in order" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const continued = "{\"type\":\"system\",\"subtype\":\"stop_hook_summary\",\"preventedContinuation\":true}\n";
    const confirmed = "{\"type\":\"system\",\"subtype\":\"stop_hook_summary\",\"preventedContinuation\":false}\n";
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "t", .data = continued ++ confirmed });
    var f: FinalizerState = .{ .allocator = testing.allocator };
    defer f.deinit();
    f.transcript_path = try platform.realPathAlloc(tmp.dir, "t", testing.allocator);
    try f.recordStop(false, "{\"last_assistant_message\":\"draft\"}");
    try f.recordStop(false, "{\"last_assistant_message\":\"final\"}");
    f.confirm_until = std.math.maxInt(i128);
    try testing.expect(try f.checkProvisionalStop());
    try testing.expectEqual(continued.len + confirmed.len, f.scan.pos);
    try testing.expectEqualStrings("final", f.stop_last.?);
}

test "transcript-backed finalization releases candidates on every allocation failure" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data = "{\"type\":\"assistant\",\"message\":{\"content\":\"partial\",\"usage\":{\"output_tokens\":9}}}\n";
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "t", .data = data });
    const path = try platform.realPathAlloc(tmp.dir, "t", testing.allocator);
    defer testing.allocator.free(path);
    const Probe = struct {
        fn run(a: std.mem.Allocator, file: []const u8, failed: bool) !void {
            var f: FinalizerState = .{ .allocator = a, .deadline_ns = 0, .pre_prompt_transcript_offset = 0 };
            defer f.deinit();
            f.transcript_path = try a.dupe(u8, file);
            f.session_id = try a.dupe(u8, "start");
            try f.recordStop(failed, if (failed)
                "{\"last_assistant_message\":\"  \",\"error\":{\"message\":\"quota\"}}"
            else
                "{\"session_id\":\"stop\",\"last_assistant_message\":\"final\"}");
            var sum = try f.resolveFinalSummary();
            defer sum.deinit(a);
            try testing.expectEqualStrings(if (failed) "quota" else "final", sum.final_text);
            try testing.expectEqualStrings(if (failed) "start" else "stop", sum.session_id);
            if (failed) try testing.expectEqual(9, sum.usage.output_tokens);
        }
    };
    for ([_]bool{ true, false }) |failed|
        try testing.checkAllAllocationFailures(testing.allocator, Probe.run, .{ path, failed });
}

test "StopFailure fallback skips blank fields" {
    const payload = "{\"last_assistant_message\":\"\",\"error\":{\"message\":\"offline\"}}";
    var sum = try watchdog.synthesizeStopFailureSummary(testing.allocator, payload);
    defer sum.deinit(testing.allocator);
    try testing.expectEqualStrings("offline", sum.final_text);
}
