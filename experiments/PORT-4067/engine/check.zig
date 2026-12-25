//! Answers "what would claude-p do with this?" by calling the same functions the
//! shipped CLI calls. No parsing rule is restated here: `src/main.zig` glue is the
//! only thing mirrored, and `test/oracle.mjs` compares it with the real binary.
const std = @import("std");
const claude_p = @import("claude_p");
const args = claude_p.args;
const env = claude_p.driver.env;
const emit = claude_p.emit;
const Allocator = std.mem.Allocator;
const Json = std.json.Stringify;

/// Stands in for the per-run temp path, which is random in a real run.
pub const relay_path = "/tmp/claude-p-PID-RAND/hook.sh";
const Error = Allocator.Error || std.Io.Writer.Error;

const Failure = struct { name: []const u8, stderr: []const u8, near: ?[]const u8 = null };

/// Write a JSON verdict for `argv` (without argv[0]).
pub fn command(a: Allocator, w: *std.Io.Writer, argv: []const []const u8, stdin_is_tty: bool) Error!void {
    var js: Json = .{ .writer = w };
    try js.beginObject();
    var diag: args.ParseDiag = .{};
    const opts = args.parseWithDiag(a, argv, &diag) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try failure(&js, .{
            .name = @errorName(err),
            .stderr = try parseErrorLine(a, err, diag.offending),
            .near = diag.offending,
        });
        return js.endObject();
    };
    if (opts.show_help or opts.show_version) {
        try field(&js, "outcome", if (opts.show_help) "help" else "version");
        try field(&js, "exit", @as(u8, 0));
        return js.endObject();
    }
    const o = childOptions(&opts);
    const source = claude_p.stdin.promptSource(opts.prompt != null, opts.input_file != null, stdin_is_tty);
    if (try refusal(a, &opts, o, source)) |f| {
        try failure(&js, f);
    } else {
        try field(&js, "outcome", "runs");
        try writeChildArgv(a, &js, o);
    }
    try field(&js, "mode", if (opts.is_daemon) "daemon" else "one-shot");
    try field(&js, "source", if (opts.is_daemon) "frames" else @tagName(source));
    try field(&js, "prompt", opts.prompt);
    try field(&js, "format", if (opts.is_daemon) "stream_json" else @tagName(opts.output_format));
    try field(&js, "timeout", opts.timeout_seconds);
    try writeTokens(&js, argv, &opts);
    try js.endObject();
}

fn childOptions(opts: *const args.Options) env.Options {
    return .{
        .prompt = opts.prompt orelse "",
        .output_format = opts.output_format,
        .model = opts.model,
        .max_turns = opts.max_turns,
        .allowed_tools = opts.allowed_tools,
        .skip_permissions = opts.dangerously_skip_permissions,
        .resume_session = opts.resume_session,
        .cont = opts.cont,
        .session_id = opts.session_id,
        .extra_args = opts.passthrough.items,
        .system_prompt = opts.system_prompt,
        .append_system_prompt = opts.append_system_prompt,
        .permission_mode = opts.permission_mode,
        .disallowed_tools = opts.disallowed_tools,
        .fallback_model = opts.fallback_model,
        .setting_sources = opts.setting_sources,
        .add_dirs = opts.add_dirs.items,
        .mcp_configs = opts.mcp_configs.items,
        .extra_hooks = opts.extra_hooks.items,
        .extra_settings_json = opts.extra_settings_json,
        .verbose = opts.verbose,
    };
}

/// The first refusal that does not depend on the machine, in the CLI's order.
fn refusal(a: Allocator, opts: *const args.Options, o: env.Options, source: claude_p.stdin.PromptSource) Error!?Failure {
    if (!opts.is_daemon) switch (source) {
        .conflict => return .{
            .name = "PromptConflict",
            .stderr = "error: pass the prompt as a positional argument or with --input-file, not both",
        },
        .tty_empty => return .{
            .name = "EmptyPrompt",
            .stderr = "error: empty prompt (positional, --input-file, or piped stdin required; stdin is a terminal)",
        },
        // Piped text would be joined to it, but an empty PROMPT alone is refused.
        .positional => if (opts.prompt.?.len == 0) return .{
            .name = "EmptyPrompt",
            .stderr = "error: empty prompt (positional, --input-file, or stdin required)",
        },
        else => {},
    };
    env.validateOptions(o) catch |err| return try runFailure(a, opts.is_daemon, err);
    claude_p.hook.validateExtraSettings(a, .{
        .extra_hooks = o.extra_hooks,
        .extra_settings_json = o.extra_settings_json,
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => try runFailure(a, opts.is_daemon, err),
    };
    return null;
}

fn runFailure(a: Allocator, is_daemon: bool, err: anyerror) Error!Failure {
    const prefix = if (is_daemon) "claude-p daemon" else "claude-p";
    const message = emit.runErrorMessage(err) orelse "";
    return .{
        .name = @errorName(err),
        .stderr = try std.fmt.allocPrint(a, "{s}: {s}: {s}", .{ prefix, @errorName(err), message }),
    };
}

fn parseErrorLine(a: Allocator, err: anyerror, near: ?[]const u8) Error![]const u8 {
    const base = emit.parseErrorMessage(err) orelse
        try std.fmt.allocPrint(a, "claude-p: bad arguments: {s}", .{@errorName(err)});
    const token = near orelse return base;
    return std.fmt.allocPrint(a, "{s} (near '{s}')", .{ base, token });
}

fn failure(js: *Json, f: Failure) Error!void {
    try field(js, "outcome", "refused");
    try field(js, "exit", @as(u8, 2));
    try field(js, "error", f.name);
    try field(js, "stderr", f.stderr);
    try field(js, "near", f.near);
}

fn field(js: *Json, name: []const u8, value: anytype) Error!void {
    try js.objectField(name);
    try js.write(value);
}

fn writeChildArgv(a: Allocator, js: *Json, o: env.Options) Error!void {
    const settings = claude_p.hook.buildSettingsJson(a, relay_path, .{
        .extra_hooks = o.extra_hooks,
        .extra_settings_json = o.extra_settings_json,
    }) catch return error.OutOfMemory; // Already validated by `refusal`.
    const child = try env.buildArgv(a, "claude", settings, o);
    try field(js, "argv", child.items);
}

/// Every parsed string borrows from `argv`, so its address says which token it
/// came from. That recovers the parser's own decision without a second parser.
fn writeTokens(js: *Json, argv: []const []const u8, opts: *const args.Options) Error!void {
    try js.objectField("tokens");
    try js.beginArray();
    for (argv, 0..) |token, i| {
        const role: []const u8 = if (within(token, opts.prompt))
            "prompt"
        else if (i == 0 and opts.is_daemon)
            "mode"
        else if (forwarded(token, opts))
            "forwarded"
        else if (wrapperValue(token, opts))
            "value"
        else if (std.mem.eql(u8, token, "--"))
            "separator"
        else
            "option";
        try js.write(role);
    }
    try js.endArray();
}

fn forwarded(token: []const u8, opts: *const args.Options) bool {
    const lists = [_][]const []const u8{ opts.passthrough.items, opts.add_dirs.items, opts.mcp_configs.items };
    for (lists) |list| for (list) |item| if (whole(token, item)) return true;
    return false;
}

fn wrapperValue(token: []const u8, opts: *const args.Options) bool {
    const values = [_]?[]const u8{
        opts.model,      opts.permission_mode,     opts.system_prompt,  opts.append_system_prompt,
        opts.session_id, opts.setting_sources,     opts.resume_session, opts.cwd,
        opts.input_file, opts.extra_settings_json,
    };
    for (values) |v| if (v) |item| if (whole(token, item)) return true;
    for (opts.extra_hooks.items) |h| if (h.event.ptr == token.ptr) return true;
    return false;
}

fn whole(token: []const u8, item: []const u8) bool {
    return token.ptr == item.ptr and token.len == item.len;
}

fn within(token: []const u8, item: ?[]const u8) bool {
    return if (item) |v| whole(token, v) else false;
}

/// Feed `bytes` to the daemon's stdin framing and list what each line does.
pub fn frames(a: Allocator, w: *std.Io.Writer, bytes: []const u8) !void {
    const protocol = claude_p.daemon.protocol;
    var js: Json = .{ .writer = w };
    try js.beginArray();
    var buffer: protocol.LineBuffer = .{};
    var rest = bytes;
    while (try buffer.next(a, &rest, true)) |event| {
        var reply: std.Io.Writer.Allocating = .init(a);
        const frame = switch (event) {
            .oversized => blk: {
                try emit.writeProtocolError(&reply.writer, "stdin_line_too_large");
                break :blk null;
            },
            .line => |line| try protocol.readInputFrame(a, &reply.writer, line),
        };
        try js.beginObject();
        const answer = std.mem.trimEnd(u8, reply.written(), "\n");
        const kind = if (frame) |f| @tagName(f) else if (answer.len > 0) "rejected" else "blank";
        try field(&js, "kind", kind);
        if (answer.len > 0) try field(&js, "reply", answer);
        if (frame) |f| if (f == .user) try field(&js, "prompt", f.user);
        try js.endObject();
    }
    try js.endArray();
}

/// Render the stdout claude-p would print for a turn with this transcript.
pub fn result(a: Allocator, w: *std.Io.Writer, jsonl: []const u8, format: args.OutputFormat) !void {
    const summary = try claude_p.transcript.parseWithOptions(a, jsonl, .{ .keep_replay = format == .stream_json });
    try emit.emit(a, w, format, .{ .summary = &summary, .duration_ms = 0 });
}
