//! Experimental launch adapters for agent CLIs other than Claude Code (`--backend`).
//!
//! Each adapter registers the same relay script (`hook.zig`) under the agent's own
//! event names, so every backend writes the same FIFO lines. Unlike Claude Code,
//! Codex and Gemini CLI receive the prompt as an argument: Codex runs its
//! `SessionStart` hooks inside the first turn, so waiting for that event before
//! typing would never finish.
const std = @import("std");
const args_mod = @import("../args.zig");
const hook_mod = @import("../hook.zig");
const env = @import("env.zig");

/// Agent CLI selected by `--backend`.
pub const Backend = args_mod.Backend;

/// Linux rejects one argument of 128 KiB or more; the whole command line is one `sh -c` argument.
pub const max_command_bytes: usize = 128 * 1024 - 1;

/// Pairing of an agent's hook event name with the relay event it reports.
pub const RelayEvent = struct { native: []const u8, relay: []const u8 };

/// Relay registrations for `backend`. Claude Code uses `hook/settings.zig` instead.
pub fn relayEvents(backend: Backend) []const RelayEvent {
    return switch (backend) {
        .claude => &.{},
        .codex => &.{
            .{ .native = "SessionStart", .relay = "SessionStart" },
            .{ .native = "UserPromptSubmit", .relay = "UserPromptSubmit" },
            .{ .native = "Stop", .relay = "Stop" },
            .{ .native = "PermissionRequest", .relay = "PermissionRequest" },
        },
        .gemini => &.{
            .{ .native = "SessionStart", .relay = "SessionStart" },
            .{ .native = "BeforeAgent", .relay = "UserPromptSubmit" },
            .{ .native = "AfterAgent", .relay = "Stop" },
            .{ .native = "Notification", .relay = "PermissionRequest" },
        },
    };
}

/// Explain why `opts` cannot run on a non-Claude backend, or null when it can.
pub fn unsupportedReason(opts: env.Options) ?[]const u8 {
    std.debug.assert(opts.backend != .claude);
    if (opts.output_format == .stream_json) return "--output-format stream-json";
    if (opts.resume_session != null or opts.cont) return "--resume and --continue";
    if (opts.session_id != null) return "--session-id";
    if (opts.system_prompt != null or opts.append_system_prompt != null) return "--system-prompt and --append-system-prompt";
    if (opts.permission_mode != null) return "--permission-mode";
    if (opts.allowed_tools != null or opts.disallowed_tools != null) return "--allowedTools and --disallowedTools";
    if (opts.setting_sources != null) return "--setting-sources";
    if (opts.add_dirs.len > 0) return "--add-dir";
    if (opts.mcp_configs.len > 0) return "--mcp-config";
    for (opts.extra_args) |arg| {
        if (std.mem.eql(u8, arg, args_mod.allowed_tools_flag) or std.mem.eql(u8, arg, args_mod.disallowed_tools_flag))
            return "--allowedTools and --disallowedTools";
    }
    if (opts.extra_hooks.len > 0 or opts.extra_settings_json != null) return "--extra-hook and --setting-json";
    // The prompt and paths travel in a C string and in TOML or JSON.
    if (std.mem.indexOfScalar(u8, opts.prompt, 0) != null) return "a prompt containing a NUL byte";
    if (!std.unicode.utf8ValidateSlice(opts.prompt)) return "a prompt that is not UTF-8";
    return null;
}

/// `unsupportedReason`, plus conditions that depend on this machine.
pub fn rejection(opts: env.Options) ?[]const u8 {
    if (unsupportedReason(opts)) |reason| return reason;
    if (opts.backend == .gemini and geminiDefaultsInUse())
        return "replacing existing Gemini system defaults (" ++ gemini_defaults_env ++ " or the system file is in use)";
    return null;
}

/// Environment entries that replace any inherited value of the same name.
pub const EnvEntry = struct { name: []const u8, value: []const u8 };

/// Owned launch plan: argv, environment overrides, and any settings file to remove.
pub const Launch = struct {
    arena: std.heap.ArenaAllocator,
    argv: []const []const u8 = &.{},
    env: []const EnvEntry = &.{},
    settings_path: ?[]const u8 = null,

    /// Remove the generated settings file and free the plan.
    pub fn deinit(self: *Launch) void {
        if (self.settings_path) |path| {
            std.Io.Dir.cwd().deleteFile(platform.io(), path) catch |err| switch (err) {
                else => {}, // Best effort: a leftover file names a relay script that no longer exists.
            };
        }
        self.arena.deinit();
    }
};

/// Build the launch plan for a non-Claude backend. `cwd` is the resolved child directory.
pub fn prepare(
    allocator: std.mem.Allocator,
    opts: env.Options,
    binary: []const u8,
    harness: *const hook_mod.HookHarness,
    cwd: []const u8,
) !Launch {
    std.debug.assert(opts.backend != .claude and cwd.len > 0 and cwd[0] == '/');
    // Both paths are written into TOML or JSON, which cannot hold other bytes.
    for ([_][]const u8{ cwd, harness.script_path }) |path| {
        if (!std.unicode.utf8ValidateSlice(path)) return error.PathNotUtf8;
    }
    var launch: Launch = .{ .arena = std.heap.ArenaAllocator.init(allocator) };
    errdefer launch.deinit();
    const a = launch.arena.allocator();
    switch (opts.backend) {
        .claude => unreachable,
        .codex => launch.argv = try codexArgv(a, opts, binary, harness.script_path, cwd),
        .gemini => {
            const path = try geminiDefaultsPath(a, geminiHome() orelse return error.NoHome, harness.tmp_dir);
            const json = try geminiDefaultsJson(a, harness.script_path);
            var file = try std.Io.Dir.cwd().createFile(platform.io(), path, .{
                .exclusive = true,
                .permissions = .fromMode(0o600),
            });
            launch.settings_path = path;
            defer file.close(platform.io());
            try file.writeStreamingAll(platform.io(), json);
            launch.argv = try geminiArgv(a, opts, binary);
            launch.env = try a.dupe(EnvEntry, &.{
                .{ .name = gemini_defaults_env, .value = path },
                .{ .name = "GEMINI_CLI_TRUST_WORKSPACE", .value = "true" },
            });
        },
    }
    return launch;
}

/// Replace or append `entries` in an owned `KEY=VALUE` child environment list.
pub fn overrideEnv(
    allocator: std.mem.Allocator,
    list: *std.ArrayList([]u8),
    entries: []const EnvEntry,
) error{OutOfMemory}!void {
    for (entries) |entry| {
        std.debug.assert(entry.name.len > 0);
        const line = try std.fmt.allocPrint(allocator, "{s}={s}", .{ entry.name, entry.value });
        errdefer allocator.free(line);
        const slot = for (list.items) |*item| {
            if (item.len > entry.name.len and item.*[entry.name.len] == '=' and
                std.mem.startsWith(u8, item.*, entry.name)) break item;
        } else null;
        if (slot) |item| {
            allocator.free(item.*);
            item.* = line;
        } else try list.append(allocator, line);
    }
}

// -------- Codex --------

/// Path Codex gives hooks passed with `-c`; it prefixes their trust keys.
const codex_session_source = "/<session-flags>/config.toml";

fn codexArgv(
    a: std.mem.Allocator,
    opts: env.Options,
    binary: []const u8,
    script_path: []const u8,
    cwd: []const u8,
) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(a, binary);
    if (opts.model) |model| try argv.appendSlice(a, &.{ "--model", model });
    if (opts.skip_permissions) try argv.append(a, "--dangerously-bypass-approvals-and-sandbox");
    try argv.appendSlice(a, opts.extra_args);
    // Codex applies `-c` in order, so these win over a forwarded `--config=hooks=...`.
    try argv.appendSlice(a, &.{ "-c", "check_for_update_on_startup=false" });
    try argv.appendSlice(a, &.{ "-c", try codexTrustOverride(a, cwd) });
    try argv.appendSlice(a, &.{ "-c", try codexHooksOverride(a, script_path) });
    try argv.appendSlice(a, &.{ "--", opts.prompt });
    return argv.toOwnedSlice(a);
}

fn codexTrustOverride(a: std.mem.Allocator, cwd: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "projects={{{f}={{trust_level=\"trusted\"}}}}", .{quoted(cwd)});
}

/// Build the session-only `hooks` override. `state` trusts exactly the relay commands,
/// so hooks from the project or the user keep Codex's own review requirement.
pub fn codexHooksOverride(a: std.mem.Allocator, script_path: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("hooks={");
    for (relayEvents(.codex)) |ev| {
        const command = try hook_mod.settings.formatRelayCommand(a, script_path, ev.relay);
        try w.print("{s}=[{{hooks=[{{type=\"command\",command={f}}}]}}],", .{ ev.native, quoted(command) });
    }
    try w.writeAll("state={");
    for (relayEvents(.codex), 0..) |ev, i| {
        const command = try hook_mod.settings.formatRelayCommand(a, script_path, ev.relay);
        const label = try snakeCase(a, ev.native);
        if (i > 0) try w.writeByte(',');
        try w.print("\"{s}:{s}:0:0\"={{trusted_hash=\"{s}\"}}", .{
            codex_session_source,
            label,
            try codexHookHash(a, label, command),
        });
    }
    try w.writeAll("}}");
    return a.dupe(u8, out.written());
}

/// Hash Codex computes for a command hook with default options (codex-rs `hook_hash`):
/// SHA-256 over the normalized declaration as key-sorted compact JSON.
pub fn codexHookHash(a: std.mem.Allocator, event_label: []const u8, command: []const u8) ![]u8 {
    const identity = try std.fmt.allocPrint(
        a,
        "{{\"event_name\":\"{s}\",\"hooks\":[{{\"async\":false,\"command\":{f},\"timeout\":600,\"type\":\"command\"}}]}}",
        .{ event_label, quoted(command) },
    );
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(identity, &digest, .{});
    return std.fmt.allocPrint(a, "sha256:{s}", .{&std.fmt.bytesToHex(digest, .lower)});
}

fn snakeCase(a: std.mem.Allocator, name: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (name, 0..) |c, i| {
        if (std.ascii.isUpper(c) and i > 0) try out.append(a, '_');
        try out.append(a, std.ascii.toLower(c));
    }
    return out.toOwnedSlice(a);
}

/// Format `text` as a JSON string. TOML basic strings accept the same escapes.
fn quoted(text: []const u8) std.json.Formatter([]const u8) {
    std.debug.assert(std.unicode.utf8ValidateSlice(text));
    return std.json.fmt(text, .{});
}

// -------- Gemini CLI --------

/// Lowest-precedence settings layer. Gemini concatenates its hooks with the user's.
pub const gemini_defaults_env = "GEMINI_CLI_SYSTEM_DEFAULTS_PATH";

/// Platform path of an administrator's Gemini defaults, which `gemini_defaults_env` would hide.
pub const gemini_system_defaults = switch (@import("builtin").os.tag) {
    .macos => "/Library/Application Support/GeminiCli/system-defaults.json",
    else => "/etc/gemini-cli/system-defaults.json",
};

/// True when an administrator already supplies Gemini defaults this run would replace.
pub fn geminiDefaultsInUse() bool {
    if (platform.getenv(gemini_defaults_env)) |value| if (value.len > 0) return true;
    _ = std.Io.Dir.cwd().statFile(platform.io(), gemini_system_defaults, .{}) catch |err|
        return err != error.FileNotFound;
    return true;
}

fn geminiArgv(a: std.mem.Allocator, opts: env.Options, binary: []const u8) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(a, binary);
    if (opts.model) |model| try argv.appendSlice(a, &.{ "--model", model });
    if (opts.skip_permissions) try argv.append(a, "--yolo");
    try argv.appendSlice(a, opts.extra_args);
    // One token, so a prompt that starts with `-` stays a value.
    try argv.append(a, try std.fmt.allocPrint(a, "--prompt-interactive={s}", .{opts.prompt}));
    return argv.toOwnedSlice(a);
}

/// Directory that holds Gemini's own `.gemini` directory.
fn geminiHome() ?[]const u8 {
    for ([_][:0]const u8{ "GEMINI_CLI_HOME", "HOME" }) |name| {
        if (platform.getenv(name)) |value| if (value.len > 0) return value;
    }
    return null;
}

/// Name the generated defaults file under `~/.gemini`. Gemini skips a settings file when any
/// parent directory is writable by others, so the harness directory in `/tmp` cannot hold it.
fn geminiDefaultsPath(a: std.mem.Allocator, home: []const u8, harness_dir: []const u8) ![]u8 {
    const dir = try std.fmt.allocPrint(a, "{s}/.gemini", .{home});
    std.Io.Dir.cwd().createDir(platform.io(), dir, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    return std.fmt.allocPrint(a, "{s}/{s}.json", .{ dir, std.fs.path.basename(harness_dir) });
}

/// Render the settings file that registers the relay under Gemini's event names.
pub fn geminiDefaultsJson(a: std.mem.Allocator, script_path: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\"hooks\":{");
    for (relayEvents(.gemini), 0..) |ev, i| {
        const command = try hook_mod.settings.formatRelayCommand(a, script_path, ev.relay);
        if (i > 0) try w.writeByte(',');
        try w.print("\"{s}\":[{{\"hooks\":[{{\"type\":\"command\",\"command\":{f}}}]}}]", .{ ev.native, quoted(command) });
    }
    try w.writeAll("}}");
    return a.dupe(u8, out.written());
}

// -------- tests --------
const testing = std.testing;

fn testArena() std.heap.ArenaAllocator {
    return std.heap.ArenaAllocator.init(testing.allocator);
}

test "codexHookHash: matches the hashes Codex 0.169.1 reports through hooks/list" {
    var arena = testArena();
    defer arena.deinit();
    try testing.expectEqualStrings(
        "sha256:56fefa8c667a1c3736fc184e34f1a44f8b59c130106e09f9ca430fe56a1a0e3e",
        try codexHookHash(arena.allocator(), "stop", "/tmp/x/hook.sh Stop"),
    );
    try testing.expectEqualStrings(
        "sha256:36a4d747189ff4e2e405caa0a1596cb33cbce07fb8c1317c2ad8ab1cee4e2456",
        try codexHookHash(arena.allocator(), "session_start", "/tmp/x/hook.sh SessionStart"),
    );
}

test "codex argv: trusts only the relay, never bypasses hook trust, and ends with the prompt" {
    var arena = testArena();
    defer arena.deinit();
    const argv = try codexArgv(arena.allocator(), .{
        .prompt = "--not-a-flag",
        .backend = .codex,
        .model = "m",
        .extra_args = &.{"--config=hooks={}"},
    }, "/bin/codex", "/tmp/x/hook.sh", "/work \"q\"");
    try testing.expectEqualStrings("--", argv[argv.len - 2]);
    try testing.expectEqualStrings("--not-a-flag", argv[argv.len - 1]);
    var user_hooks: ?usize = null;
    var our_hooks: ?usize = null;
    for (argv, 0..) |arg, i| {
        try testing.expect(!std.mem.eql(u8, arg, "--dangerously-bypass-hook-trust"));
        try testing.expect(!std.mem.eql(u8, arg, "--dangerously-bypass-approvals-and-sandbox"));
        if (std.mem.eql(u8, arg, "--config=hooks={}")) user_hooks = i;
        if (std.mem.startsWith(u8, arg, "hooks={")) our_hooks = i;
        if (std.mem.startsWith(u8, arg, "projects=")) {
            try testing.expectEqualStrings("projects={\"/work \\\"q\\\"\"={trust_level=\"trusted\"}}", arg);
        }
    }
    try testing.expect(user_hooks.? < our_hooks.?);
    for ([_][]const u8{ "session_start", "user_prompt_submit", "stop", "permission_request" }) |label| {
        const key = try std.fmt.allocPrint(arena.allocator(), "\"/<session-flags>/config.toml:{s}:0:0\"={{trusted_hash=", .{label});
        try testing.expect(std.mem.indexOf(u8, argv[our_hooks.?], key) != null);
    }
}

test "skip_permissions maps to each backend's own flag" {
    var arena = testArena();
    defer arena.deinit();
    const opts: env.Options = .{ .prompt = "hi", .skip_permissions = true };
    const codex = try codexArgv(arena.allocator(), opts, "codex", "/h.sh", "/w");
    try testing.expectEqualStrings("--dangerously-bypass-approvals-and-sandbox", codex[1]);
    const gemini = try geminiArgv(arena.allocator(), opts, "gemini");
    try testing.expectEqualStrings("--yolo", gemini[1]);
    try testing.expectEqualStrings("--prompt-interactive=hi", gemini[2]);
}

test "geminiDefaultsPath: creates ~/.gemini once and names the file after the run" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try platform.realPathAlloc(tmp.dir, ".", a);
    const want = try std.fmt.allocPrint(a, "{s}/.gemini/claude-p-1-ab.json", .{home});
    for (0..2) |_| try testing.expectEqualStrings(want, try geminiDefaultsPath(a, home, "/tmp/claude-p-1-ab"));
    const dir = try tmp.dir.statFile(platform.io(), ".gemini", .{});
    try testing.expectEqual(std.Io.File.Kind.directory, dir.kind);
}

test "geminiDefaultsJson: maps Gemini events onto relay events" {
    var arena = testArena();
    defer arena.deinit();
    const json = try geminiDefaultsJson(arena.allocator(), "/tmp/a b/hook.sh");
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), json, .{});
    const hooks = parsed.object.get("hooks").?.object;
    try testing.expectEqual(@as(usize, 4), hooks.count());
    const after = hooks.get("AfterAgent").?.array.items[0].object.get("hooks").?.array.items[0].object;
    try testing.expectEqualStrings("'/tmp/a b/hook.sh' Stop", after.get("command").?.string);
}

test "unsupportedReason: accepts plain runs and names Claude-only options" {
    try testing.expect(unsupportedReason(.{ .prompt = "hi", .backend = .codex }) == null);
    try testing.expect(unsupportedReason(.{ .prompt = "hi", .backend = .gemini, .output_format = .json }) == null);
    const rejected = [_]env.Options{
        .{ .prompt = "hi", .backend = .codex, .output_format = .stream_json },
        .{ .prompt = "hi", .backend = .codex, .cont = true },
        .{ .prompt = "hi", .backend = .codex, .resume_session = "s" },
        .{ .prompt = "hi", .backend = .codex, .session_id = "s" },
        .{ .prompt = "hi", .backend = .codex, .system_prompt = "s" },
        .{ .prompt = "hi", .backend = .codex, .permission_mode = "plan" },
        .{ .prompt = "hi", .backend = .codex, .allowed_tools = "Read" },
        .{ .prompt = "hi", .backend = .codex, .extra_args = &.{ "--allowedTools", "Read" } },
        .{ .prompt = "hi", .backend = .codex, .setting_sources = "user" },
        .{ .prompt = "hi", .backend = .codex, .add_dirs = &.{"/a"} },
        .{ .prompt = "hi", .backend = .codex, .mcp_configs = &.{"m"} },
        .{ .prompt = "hi", .backend = .codex, .extra_settings_json = "{}" },
        .{ .prompt = "a\x00b", .backend = .codex },
        .{ .prompt = "\xff", .backend = .codex },
    };
    for (rejected) |opts| try testing.expect(unsupportedReason(opts) != null);
}

test "overrideEnv: replaces an exact name and appends a missing one" {
    var list: std.ArrayList([]u8) = .empty;
    defer env.freeChildEnv(testing.allocator, &list);
    try list.append(testing.allocator, try testing.allocator.dupe(u8, "AB=1"));
    try list.append(testing.allocator, try testing.allocator.dupe(u8, "A=1"));
    try overrideEnv(testing.allocator, &list, &.{ .{ .name = "A", .value = "2" }, .{ .name = "C", .value = "3" } });
    try testing.expectEqualStrings("AB=1", list.items[0]);
    try testing.expectEqualStrings("A=2", list.items[1]);
    try testing.expectEqualStrings("C=3", list.items[2]);
}

const platform = @import("platform");
