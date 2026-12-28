//! Exhaustive finite-state check of `daemon.turn.PendingPaste`.
//!
//! The checker runs the production `init`/`advance`/`cancel` transitions next to
//! `Composer`, an independent model of the bracketed-paste receiver. From every
//! reachable state it tries an early tick, a due tick, a due tick whose n-th
//! write fails (for every n), and a cancel. After every due tick it requires:
//!   composer.pasting == (stage == .chunks and pos != 0)
//!   composer.draft   == specFilter(text[0..pos])
//! `cancel`, including the one `DaemonLoop.stepPendingPaste` issues after a failed
//! write, must return the composer to its initial state, so prompts on one PTY
//! are independent and checking one prompt covers any sequence of them.
//!
//! Bounds: every prompt of 1 to 4 `tokens`, and every prompt of 1 to 2 `tokens`
//! at each of 13 offsets before the `paste_chunk_bytes` boundary.
//! Assumptions: prompts are non-empty (`PromptQueue.push` asserts this), a failed
//! write delivers no bytes, and the writes made by `cancel` succeed.
const std = @import("std");
const claude_p = @import("claude_p");

const PendingPaste = claude_p.daemon.turn.PendingPaste;
const chunk_bytes = claude_p.driver.paste_chunk_bytes;
const testing = std.testing;

const start_marker = "\x1b[200~";
const end_marker = "\x1b[201~";
const tokens = [_][]const u8{ "a", "\r", "\x15", "\x1b", "\x1b[201", "~", end_marker, start_marker, "\u{e9}" };
const max_tokens = 4;
const max_text = chunk_bytes + max_tokens * end_marker.len;

/// Receiver model: CR submits and Ctrl-U clears only outside a paste; inside
/// one, every byte is literal until the end marker.
const Composer = struct {
    pasting: bool = false,
    draft: [max_text + end_marker.len]u8 = undefined,
    len: usize = 0,
    submits: usize = 0,

    fn step(self: *Composer, b: u8) void {
        if (!self.pasting and b == '\r') {
            self.submits += 1;
            return;
        }
        if (!self.pasting and b == 0x15) {
            self.len = 0;
            return;
        }
        self.draft[self.len] = b;
        self.len += 1;
        const marker: []const u8 = if (self.pasting) end_marker else start_marker;
        if (std.mem.endsWith(u8, self.draft[0..self.len], marker)) {
            self.len -= marker.len;
            self.pasting = !self.pasting;
        }
    }
};

/// PTY sink whose `fail_at`-th write fails without delivering any bytes.
const FaultSink = struct {
    composer: *Composer,
    fail_at: ?usize = null,
    writes: usize = 0,

    pub fn writeInput(self: *FaultSink, data: []const u8) error{InjectedWriteFailure}!void {
        const index = self.writes;
        self.writes += 1;
        if (self.fail_at) |n| if (n == index) return error.InjectedWriteFailure;
        for (data) |b| self.composer.step(b);
    }
};

/// Same function as `ClaudePVerify.Paste.emit`: drop each `~` that would
/// complete an end marker in the output.
fn specFilter(text: []const u8, buf: *[max_text]u8) []const u8 {
    var n: usize = 0;
    for (text) |b| {
        buf[n] = b;
        n += 1;
        if (std.mem.endsWith(u8, buf[0..n], end_marker)) n -= 1;
    }
    return buf[0..n];
}

const Stats = struct { texts: usize = 0, states: usize = 0, faults: usize = 0, cancels: usize = 0 };

/// `none` delegates to production; the others seed one invalid transition.
const Fault = enum { none, cancel_keeps_bracket, enter_inside_bracket, ignores_timer };

fn Machine(comptime fault: Fault) type {
    return struct {
        inner: PendingPaste,

        fn advance(self: *@This(), sink: *FaultSink) !bool {
            const all_sent = self.inner.chunker.pos == self.inner.chunker.text.len;
            if (fault == .enter_inside_bracket and all_sent and self.inner.next_at_ns == 0) {
                try sink.writeInput("\r");
                return true;
            }
            if (fault == .ignores_timer) self.inner.next_at_ns = 0;
            return self.inner.advance(sink);
        }

        fn cancel(self: @This(), sink: *FaultSink) !void {
            if (fault == .cancel_keeps_bracket) return sink.writeInput("\x15");
            return self.inner.cancel(sink);
        }
    };
}

fn checkCancel(machine: anytype, before: Composer, stats: *Stats) !void {
    var composer = before;
    var sink: FaultSink = .{ .composer = &composer };
    try machine.cancel(&sink);
    stats.cancels += 1;
    if (composer.pasting) return error.CancelLeftBracketOpen;
    if (composer.len != 0) return error.CancelLeftDraft;
    if (composer.submits != 0) return error.CancelSubmitted;
}

fn checkEarlyTick(before: anytype, composer_before: Composer) !void {
    var machine = before;
    var composer = composer_before;
    machine.inner.next_at_ns = std.math.maxInt(i128);
    var sink: FaultSink = .{ .composer = &composer };
    const done = try machine.advance(&sink);
    if (done or sink.writes != 0) return error.EarlyTickActed;
    if (machine.inner.stage != before.inner.stage) return error.EarlyTickActed;
    if (machine.inner.chunker.pos != before.inner.chunker.pos) return error.EarlyTickActed;
}

/// Visit every state reachable for `text` and check every action from it.
fn explore(comptime fault: Fault, text: []const u8, stats: *Stats) !void {
    var machine: Machine(fault) = .{ .inner = .init(text, false) };
    var composer: Composer = .{};
    var spec_buf: [max_text]u8 = undefined;
    stats.texts += 1;
    // A chunk may stop up to 3 bytes short to keep a codepoint whole.
    for (0..text.len / (chunk_bytes - 3) + 3) |_| {
        stats.states += 1;
        try checkEarlyTick(machine, composer);
        try checkCancel(machine, composer, stats);
        var fail_at: usize = 0;
        const done = while (true) : (fail_at += 1) {
            var next = machine;
            var next_composer = composer;
            next.inner.next_at_ns = 0;
            var sink: FaultSink = .{ .composer = &next_composer, .fail_at = fail_at };
            const finished = next.advance(&sink) catch {
                stats.faults += 1;
                try checkCancel(next, next_composer, stats);
                continue;
            };
            // `fail_at` is past the last write, so this is the fault-free tick.
            machine = next;
            composer = next_composer;
            break finished;
        };
        const state = machine.inner;
        if (done and composer.pasting) return error.SubmittedInsideBracket;
        if (composer.submits != @intFromBool(done)) return error.WrongSubmitCount;
        if (composer.pasting != (state.stage == .chunks and state.chunker.pos != 0)) return error.BracketMismatch;
        const spec = specFilter(text[0..state.chunker.pos], &spec_buf);
        if (!std.mem.eql(u8, composer.draft[0..composer.len], spec)) return error.DraftMismatch;
        if (done) return testing.expectEqual(text.len, state.chunker.pos);
    }
    return error.TooManyTicks;
}

/// Explore every sequence of 1 to `count` tokens after `pad` plain bytes.
fn exploreAll(pad: usize, count: usize, stats: *Stats) !void {
    var buf: [max_text]u8 = undefined;
    @memset(buf[0..pad], 'x');
    var sequences: usize = 1;
    for (1..count + 1) |len| {
        sequences *= tokens.len;
        for (0..sequences) |sequence| {
            var rest = sequence;
            var n = pad;
            for (0..len) |_| {
                const token = tokens[rest % tokens.len];
                rest /= tokens.len;
                @memcpy(buf[n..][0..token.len], token);
                n += token.len;
            }
            explore(.none, buf[0..n], stats) catch |err| {
                std.debug.print("{s}: pad={d} tail={any}\n", .{ @errorName(err), pad, buf[pad..n] });
                return err;
            };
        }
    }
}

test "model: PendingPaste refines the composer from every state of every short prompt" {
    var stats: Stats = .{};
    try exploreAll(0, max_tokens, &stats);
    // 9 + 9^2 + 9^3 + 9^4 prompts. Each has 3 states and 4 writes that can fail.
    try testing.expectEqual(@as(usize, 7380), stats.texts);
    try testing.expectEqual(3 * stats.texts, stats.states);
    try testing.expectEqual(4 * stats.texts, stats.faults);
    try testing.expectEqual(stats.states + stats.faults, stats.cancels);
}

test "model: PendingPaste refines the composer when tokens straddle a chunk boundary" {
    var stats: Stats = .{};
    for (0..2 * end_marker.len + 1) |back| try exploreAll(chunk_bytes - back, 2, &stats);
    try testing.expectEqual(@as(usize, 13 * 90), stats.texts);
    // Some prompts need a second chunk; only the first tick makes two writes.
    try testing.expect(stats.states > 3 * stats.texts and stats.states < 4 * stats.texts);
    try testing.expectEqual(stats.states + stats.texts, stats.faults);
}

test "model: PendingPaste checker finds a one-byte counterexample for each invalid transition" {
    var stats: Stats = .{};
    try explore(.none, "a", &stats);
    try testing.expectError(error.CancelLeftBracketOpen, explore(.cancel_keeps_bracket, "a", &stats));
    try testing.expectError(error.SubmittedInsideBracket, explore(.enter_inside_bracket, "a", &stats));
    try testing.expectError(error.EarlyTickActed, explore(.ignores_timer, "a", &stats));
}
