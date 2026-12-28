//! Session loop for `--backend codex` and `--backend gemini` (experimental).
//!
//! The prompt is already in argv, so this loop types nothing. It waits for the relay
//! events, resolves the finished turn through `backend_turn.zig`, and stops the child.
const std = @import("std");
const zmux = @import("zmux");
const hook_mod = @import("../hook.zig");
const transcript_mod = @import("../transcript.zig");
const env = @import("env.zig");
const backend_turn = @import("backend_turn.zig");
const runtime = @import("runtime.zig");
const watchdog = @import("watchdog.zig");
const dialog = @import("dialog.zig");

const RunError = env.RunError;
const SharedState = runtime.SharedState;

/// Longest relay line kept while waiting for its newline (the prompt appears in it).
const max_fifo_line_bytes: usize = 16 * 1024 * 1024;

/// Quiet time before answering Codex's hook review, which drops input typed while it draws.
const review_quiet_ns: i128 = 500 * std.time.ns_per_ms;
const review_retry_ns: i128 = 1500 * std.time.ns_per_ms;
const max_review_keys = 3;

/// Lines of Codex's hook review screen, without spaces.
const review_lines = [_][]const u8{ "canrunoutsidethesandbox", "Trustallandcontinue", "Continuewithouttrusting" };

/// True when terminal output shows Codex's "Hooks need review" screen. Codex prints only the
/// cells that changed, so spaces are missing and a letter can be too. Two whole lines are enough.
pub fn showsHookReview(raw: []const u8) bool {
    var stripped_buf: [runtime.recent_capacity]u8 = undefined;
    const stripped = dialog.stripCsiInto(&stripped_buf, raw);
    var len: usize = 0;
    for (stripped) |c| {
        if (std.ascii.isWhitespace(c)) continue;
        stripped[len] = c;
        len += 1;
    }
    var found: usize = 0;
    for (review_lines) |line| found += @intFromBool(std.mem.indexOf(u8, stripped[0..len], line) != null);
    return found >= 2;
}

/// State for one non-Claude run, from the first relay event to the finished turn.
pub const BackendRunner = struct {
    allocator: std.mem.Allocator,
    opts: env.Options,
    debug_screen: bool = false,
    trace_start: i128 = 0,
    deadline_ns: i128 = std.math.maxInt(i128),
    fifo_fd: std.posix.fd_t = -1,
    nonce: []const u8,
    shared: *SharedState,
    session: *zmux.NativeSession = undefined,
    fifo_buf: std.ArrayList(u8) = .empty,
    session_id: ?[]u8 = null,
    transcript_path: ?[]u8 = null,
    turn_id: ?[]u8 = null,
    stop_text: ?[]u8 = null,
    stop_ns: i128 = 0,
    exited_ns: ?i128 = null,
    started: bool = false,
    accepted_ns: ?i128 = null,
    review_keys: u8 = 0,
    review_key_ns: i128 = 0,
    rollout: backend_turn.CodexRollout = .{},

    /// Free the buffers and strings collected from relay events.
    pub fn deinit(self: *BackendRunner) void {
        self.fifo_buf.deinit(self.allocator);
        for ([_]?[]u8{ self.session_id, self.transcript_path, self.turn_id, self.stop_text }) |owned| {
            if (owned) |bytes| self.allocator.free(bytes);
        }
    }

    fn name(self: *const BackendRunner) []const u8 {
        return self.opts.backend.executable();
    }

    fn replace(self: *BackendRunner, slot: *?[]u8, value: ?[]u8) void {
        const next = value orelse return;
        if (slot.*) |old| self.allocator.free(old);
        slot.* = next;
    }

    /// Apply one nonce-verified relay event.
    pub fn handleEvent(self: *BackendRunner, ev: hook_mod.HookLine) RunError!void {
        const a = self.allocator;
        switch (ev.event) {
            .session_start, .user_prompt_submit, .stop => {},
            .permission_request => return self.onPermission(ev.payload),
            .stop_failure, .unknown => return,
        }
        self.started = true;
        self.shared.startup_done.store(true, .seq_cst);
        self.replace(&self.session_id, try hook_mod.extractSessionId(a, ev.payload));
        self.replace(&self.transcript_path, try watchdog.extractSafeTranscriptPath(a, ev.payload));
        switch (ev.event) {
            .user_prompt_submit => {
                self.replace(&self.turn_id, try hook_mod.extractString(a, ev.payload, "turn_id"));
                self.accepted_ns = watchdog.monotonicNs();
            },
            .stop => {
                const field = if (self.opts.backend == .gemini) "prompt_response" else "last_assistant_message";
                const text = try hook_mod.extractString(a, ev.payload, field);
                self.replace(&self.stop_text, text orelse try a.dupe(u8, ""));
                self.stop_ns = watchdog.monotonicNs();
            },
            else => {},
        }
    }

    fn onPermission(self: *BackendRunner, payload: []const u8) RunError!void {
        // Gemini reports approvals through its general Notification event.
        if (try hook_mod.extractString(self.allocator, payload, "notification_type")) |kind| {
            defer self.allocator.free(kind);
            if (!std.mem.eql(u8, kind, "ToolPermission")) return;
        }
        const tool = hook_mod.extractPermissionTool(self.allocator, payload);
        defer if (tool) |text| self.allocator.free(text);
        runtime.reportFailure(self.shared, self.debug_screen, "{s} asked for permission ({s})", .{
            self.name(),
            tool orelse "unknown tool",
        });
        return error.PermissionPromptBlocked;
    }

    /// Drain complete relay lines from the FIFO; ignore lines without this run's nonce.
    pub fn drainFifo(self: *BackendRunner) RunError!void {
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = std.posix.read(self.fifo_fd, &buf) catch return;
            if (n == 0) return;
            try self.fifo_buf.appendSlice(self.allocator, buf[0..n]);
            var start: usize = 0;
            while (std.mem.indexOfScalarPos(u8, self.fifo_buf.items, start, '\n')) |nl| {
                const line = self.fifo_buf.items[start..nl];
                start = nl + 1;
                if (hook_mod.parseLineWithNonce(line, self.nonce)) |ev| try self.handleEvent(ev);
            }
            const rest = self.fifo_buf.items[start..];
            if (rest.len > max_fifo_line_bytes) return error.TranscriptUnavailable;
            std.mem.copyForwards(u8, self.fifo_buf.items, rest);
            self.fifo_buf.shrinkRetainingCapacity(rest.len);
        }
    }

    /// Return the finished turn, or null while it is still running.
    pub fn finishedTurn(self: *BackendRunner) RunError!?backend_turn.TurnEnd {
        return switch (self.opts.backend) {
            .claude => unreachable,
            .codex => self.codexTurn(),
            .gemini => self.geminiTurn(),
        };
    }

    fn codexTurn(self: *BackendRunner) RunError!?backend_turn.TurnEnd {
        const turn_id = self.turn_id orelse return null;
        if (self.transcript_path) |path| {
            // A read failure leaves `pos` in place, so the next tick retries the same bytes.
            return self.rollout.poll(self.allocator, path, turn_id) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => null,
            };
        }
        // `transcript_path` is null when Codex keeps no rollout. Only the Stop text is left.
        const text = self.stop_text orelse return null;
        return .{ .text = try self.allocator.dupe(u8, text) };
    }

    fn geminiTurn(self: *BackendRunner) RunError!?backend_turn.TurnEnd {
        const text = self.stop_text orelse return null;
        // An AfterAgent hook of the user's own can reject the answer and force another.
        if (watchdog.monotonicNs() - self.stop_ns < watchdog.stopConfirmationNs(&.{})) return null;
        const path = self.transcript_path orelse return .{ .text = try self.allocator.dupe(u8, text) };
        const bytes = transcript_mod.file.readSliceFromOffset(self.allocator, path, 0) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        defer if (bytes) |b| self.allocator.free(b);
        return try backend_turn.geminiTurnEnd(self.allocator, bytes orelse "", text);
    }

    /// Dismiss Codex's review of hooks it does not trust yet. Escape is its "continue without
    /// trusting" choice: those hooks stay off, and the relay hooks are already trusted.
    fn skipHookReview(self: *BackendRunner, now: i128) void {
        if (self.opts.backend != .codex or self.started or self.review_keys >= max_review_keys) return;
        if (now - self.shared.last_output_ns.load(.seq_cst) < review_quiet_ns) return;
        if (now - self.review_key_ns < review_retry_ns) return;
        var raw: [runtime.recent_capacity]u8 = undefined;
        if (!showsHookReview(runtime.copyRecent(self.shared, &raw))) return;
        if (self.review_keys == 0) {
            runtime.reportFailure(null, false, "codex skips hooks that need review; run `codex` in this directory to review them", .{});
        }
        self.review_keys += 1;
        self.review_key_ns = now;
        self.session.writeInput("\x1b") catch |err| switch (err) {
            else => {}, // A closed terminal shows up as an exited child on this tick.
        };
    }

    /// Fail when the deadline passed, the child exited, or the terminal went quiet too long.
    pub fn checkLiveness(self: *BackendRunner, now: i128) RunError!void {
        if (now >= self.deadline_ns) {
            const elapsed_ms = @divTrunc(now - self.trace_start, std.time.ns_per_ms);
            runtime.reportFailure(self.shared, self.debug_screen, "timed out after {d} ms waiting for {s} to {s}", .{
                elapsed_ms,
                self.name(),
                if (self.started) "finish the turn" else "run its first hook (check sign-in, hook settings and startup dialogs)",
            });
            return if (self.started) error.StopTimeout else error.SessionStartTimeout;
        }
        if (self.shared.exited.load(.seq_cst) or self.session.state() == .terminated) {
            const first = self.exited_ns orelse now;
            self.exited_ns = first;
            if (now - first < watchdog.post_exit_fifo_grace_ms * std.time.ns_per_ms) return;
            runtime.reportFailure(self.shared, self.debug_screen, "{s} exited before the turn finished", .{self.name()});
            return if (self.started) error.TranscriptUnavailable else error.SpawnFailed;
        }
        const idle_ms = self.opts.transcript_idle_timeout_ms orelse return;
        const accepted = self.accepted_ns orelse return;
        const last = @max(accepted, self.shared.last_output_ns.load(.seq_cst));
        if (idle_ms != 0 and now - last >= @as(i128, idle_ms) * std.time.ns_per_ms) return error.TranscriptStalled;
    }

    /// Run until the turn finishes, then stop the child and return the result.
    pub fn execute(self: *BackendRunner) RunError!env.Result {
        const end = while (true) {
            if (watchdog.isInterrupted()) return error.Interrupted;
            runtime.flushPendingToPty(self.shared, self.session);
            try self.drainFifo();
            if (try self.finishedTurn()) |end| break end;
            const now = watchdog.monotonicNs();
            self.skipHookReview(now);
            try self.checkLiveness(now);
            platform.sleep(5 * std.time.ns_per_ms);
        };
        const summary = try end.intoSummary(self.allocator, self.session_id orelse "");
        self.session.terminate();
        const elapsed_ns = watchdog.monotonicNs() - self.trace_start;
        return .{
            .summary = summary,
            .duration_ms = @intCast(@max(0, @divTrunc(elapsed_ns, std.time.ns_per_ms))),
        };
    }
};

// -------- tests --------
const testing = std.testing;
const test_nonce = "0123456789abcdef";

fn testRunner(shared: *SharedState, backend: env.Options) BackendRunner {
    return .{ .allocator = testing.allocator, .opts = backend, .nonce = test_nonce, .shared = shared };
}

test "BackendRunner: Codex Stop alone does not finish a turn that has a rollout" {
    var shared: SharedState = .{ .session = undefined, .debug = false };
    var r = testRunner(&shared, .{ .prompt = "hi", .backend = .codex });
    defer r.deinit();
    try r.handleEvent(.{ .event = .user_prompt_submit, .payload = "{\"session_id\":\"s\",\"turn_id\":\"t\",\"transcript_path\":\"/nonexistent/r.jsonl\"}" });
    try r.handleEvent(.{ .event = .stop, .payload = "{\"last_assistant_message\":\"draft\"}" });
    try testing.expect(try r.finishedTurn() == null);
}

test "BackendRunner: Codex without a rollout falls back to the Stop text" {
    var shared: SharedState = .{ .session = undefined, .debug = false };
    var r = testRunner(&shared, .{ .prompt = "hi", .backend = .codex });
    defer r.deinit();
    try r.handleEvent(.{ .event = .user_prompt_submit, .payload = "{\"turn_id\":\"t\",\"transcript_path\":null}" });
    try testing.expect(try r.finishedTurn() == null);
    try r.handleEvent(.{ .event = .stop, .payload = "{\"last_assistant_message\":\"done\"}" });
    const end = (try r.finishedTurn()).?;
    defer testing.allocator.free(end.text);
    try testing.expectEqualStrings("done", end.text);
}

test "BackendRunner: a later Gemini answer replaces a rejected one" {
    var shared: SharedState = .{ .session = undefined, .debug = false };
    var r = testRunner(&shared, .{ .prompt = "hi", .backend = .gemini });
    defer r.deinit();
    try r.handleEvent(.{ .event = .stop, .payload = "{\"prompt_response\":\"first\"}" });
    try testing.expect(try r.finishedTurn() == null);
    try r.handleEvent(.{ .event = .stop, .payload = "{\"prompt_response\":\"second\"}" });
    r.stop_ns = 0;
    const end = (try r.finishedTurn()).?;
    defer testing.allocator.free(end.text);
    try testing.expectEqualStrings("second", end.text);
}

test "BackendRunner: approval prompts fail at once and other notifications do not" {
    var shared: SharedState = .{ .session = undefined, .debug = false };
    var r = testRunner(&shared, .{ .prompt = "hi", .backend = .gemini });
    defer r.deinit();
    try r.handleEvent(.{ .event = .permission_request, .payload = "{\"notification_type\":\"Other\"}" });
    try testing.expectError(error.PermissionPromptBlocked, r.handleEvent(.{
        .event = .permission_request,
        .payload = "{\"notification_type\":\"ToolPermission\",\"message\":\"Shell\"}",
    }));
}

test "BackendRunner: drainFifo ignores other nonces and joins split lines" {
    const fds = try platform.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    defer platform.close(fds[0]);
    defer platform.close(fds[1]);
    var shared: SharedState = .{ .session = undefined, .debug = false };
    var r = testRunner(&shared, .{ .prompt = "hi", .backend = .codex });
    defer r.deinit();
    r.fifo_fd = fds[0];
    _ = try platform.write(fds[1], "fedcba9876543210\tStop\t{\"last_assistant_message\":\"forged\"}\n" ++ test_nonce ++ "\tStop\t{\"last_assis");
    try r.drainFifo();
    try testing.expect(r.stop_text == null);
    _ = try platform.write(fds[1], "tant_message\":\"real\"}\n");
    try r.drainFifo();
    try testing.expectEqualStrings("real", r.stop_text.?);
}

test "showsHookReview: recognizes the screen Codex 0.169.1 prints, with its missing cells" {
    try testing.expect(showsHookReview(
        "\x1b[9;3HHooks\x1b[9;10Heed\x1b[9;14Hreview\x1b[11;3HHooks\x1b[11;9Hcan\x1b[11;13Hrun\x1b[11;17Houtside" ++
            "\x1b[11;25Hthe\x1b[11;29Hsandbox\x1b[14;3H2.\x1b[14;6HTrust all and\x1b[14;20Hcontinue",
    ));
    try testing.expect(!showsHookReview("OpenAI Codex loading. Explain \"Continue without trusting\""));
    try testing.expect(!showsHookReview(""));
}

test "BackendRunner: the deadline error says whether the agent ever started" {
    var shared: SharedState = .{ .session = undefined, .debug = false };
    var r = testRunner(&shared, .{ .prompt = "hi", .backend = .codex });
    defer r.deinit();
    r.deadline_ns = 10;
    try testing.expectError(error.SessionStartTimeout, r.checkLiveness(10));
    r.started = true;
    try testing.expectError(error.StopTimeout, r.checkLiveness(10));
}

const platform = @import("platform");
