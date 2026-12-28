//! Process-group SIGINT launcher test running the compiled `claude-p` binary via `bin/claude-p.js`.
const std = @import("std");
const builtin = @import("builtin");

const testing = std.testing;

fn countHarnessDirs(dir: std.Io.Dir) !usize {
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(platform.io())) |entry| {
        if (std.mem.startsWith(u8, entry.name, "claude-p-")) n += 1;
    }
    return n;
}

const GroupKiller = struct {
    pgid: std.posix.pid_t,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *@This()) void {
        for (0..300) |_| {
            if (self.done.load(.seq_cst)) return;
            platform.sleep(100 * std.time.ns_per_ms);
        }
        std.posix.kill(-self.pgid, std.posix.SIG.KILL) catch {};
    }
};

test "launcher: SIGINT to the process group unwinds claude-p, exits 130, and leaves no temp dir" {
    const platform_name = switch (builtin.os.tag) {
        .macos => "darwin",
        .linux => "linux",
        else => return error.SkipZigTest,
    };
    const arch = switch (builtin.cpu.arch) {
        .aarch64 => "arm64",
        .x86_64 => "x64",
        else => return error.SkipZigTest,
    };
    const a = testing.allocator;
    const bin_path = try platform.realPathAlloc(std.Io.Dir.cwd(), @import("fixture_options").claude_p_bin, a);
    defer a.free(bin_path);

    const launcher = std.Io.Dir.cwd().readFileAlloc(platform.io(), "bin/claude-p.js", a, .limited(1 << 20)) catch return error.SkipZigTest;
    defer a.free(launcher);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try platform.realPathAlloc(tmp.dir, ".", a);
    defer a.free(root);

    var prebuilt_buf: [64]u8 = undefined;
    const prebuilt = try std.fmt.bufPrint(&prebuilt_buf, "pkg/prebuilt/{s}-{s}", .{ platform_name, arch });
    try tmp.dir.createDirPath(platform.io(), "pkg/bin");
    try tmp.dir.createDirPath(platform.io(), prebuilt);
    try tmp.dir.createDirPath(platform.io(), "fakebin");
    try tmp.dir.createDirPath(platform.io(), "tmpdir");
    try tmp.dir.writeFile(platform.io(), .{ .sub_path = "pkg/bin/claude-p.js", .data = launcher });
    {
        var d = try tmp.dir.openDir(platform.io(), prebuilt, .{});
        defer d.close(platform.io());
        try d.symLink(platform.io(), bin_path, "claude-p", .{});
    }
    {
        const f = try tmp.dir.createFile(platform.io(), "fakebin/claude", .{ .permissions = .fromMode(0o700) });
        defer f.close(platform.io());
        var script_buf: [std.Io.Dir.max_path_bytes + 128]u8 = undefined;
        try f.writeStreamingAll(platform.io(), try std.fmt.bufPrint(
            &script_buf,
            "#!/bin/sh\necho $$ > '{s}/claude.pid'\nprintf 'Booting\\r\\n'\nsleep 60\n",
            .{root},
        ));
    }

    var env = try platform.getEnvMap(a);
    defer env.deinit();
    const tmpdir_path = try std.fs.path.join(a, &.{ root, "tmpdir" });
    defer a.free(tmpdir_path);
    const path_value = try std.fmt.allocPrint(a, "{s}/fakebin:{s}", .{ root, env.get("PATH") orelse "/usr/bin:/bin" });
    defer a.free(path_value);
    try env.put("TMPDIR", tmpdir_path);
    try env.put("PATH", path_value);
    _ = env.swapRemove("ZIG_PROGRESS");

    const launcher_path = try std.fs.path.join(a, &.{ root, "pkg", "bin", "claude-p.js" });
    defer a.free(launcher_path);
    var child = std.process.spawn(testing.io, .{
        .argv = &.{ "node", launcher_path },
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .pipe,
        .environ_map = &env,
        .cwd = .{ .path = root },
        .pgid = 0,
    }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    var killer: GroupKiller = .{ .pgid = child.id.? };
    const killer_thread = try std.Thread.spawn(.{}, GroupKiller.run, .{&killer});
    var reaped = false;
    defer {
        if (!reaped) {
            std.posix.kill(-child.id.?, std.posix.SIG.KILL) catch {};
            _ = child.wait(testing.io) catch {};
        }
        killer.done.store(true, .seq_cst);
        killer_thread.join();
    }

    try child.stdin.?.writeStreamingAll(testing.io, "hello\n");
    child.stdin.?.close(platform.io());
    child.stdin = null;

    var tmpdir = try tmp.dir.openDir(platform.io(), "tmpdir", .{ .iterate = true });
    defer tmpdir.close(platform.io());

    var running = false;
    for (0..600) |_| {
        const pid_ready = if (tmp.dir.statFile(platform.io(), "claude.pid", .{})) |st| st.size > 1 else |_| false;
        if (pid_ready and try countHarnessDirs(tmpdir) == 1) {
            running = true;
            break;
        }
        platform.sleep(50 * std.time.ns_per_ms);
    }
    try testing.expect(running);
    platform.sleep(150 * std.time.ns_per_ms);

    try std.posix.kill(-child.id.?, std.posix.SIG.INT);

    const err_text = try platform.readFileAlloc(child.stderr.?, a, 1 << 20);
    defer a.free(err_text);
    const term = try child.wait(testing.io);
    reaped = true;
    errdefer std.debug.print("launcher test: term={any}; stderr:\n{s}\n", .{ term, err_text });

    try testing.expectEqual(std.process.Child.Term{ .exited = 130 }, term);
    try testing.expectEqual(@as(usize, 0), try countHarnessDirs(tmpdir));

    const pid_text = try tmp.dir.readFileAlloc(platform.io(), "claude.pid", a, .limited(32));
    defer a.free(pid_text);
    const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, pid_text, " \r\n"), 10);
    var gone = false;
    for (0..150) |_| {
        std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch {
            gone = true;
            break;
        };
        platform.sleep(20 * std.time.ns_per_ms);
    }
    try testing.expect(gone);
}

const platform = @import("platform");

test "CLI: input file rejects empty paths and respects pipe deadlines and interruption" {
    const bin = try platform.realPathAlloc(std.Io.Dir.cwd(), @import("fixture_options").claude_p_bin, testing.allocator);
    defer testing.allocator.free(bin);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try platform.realPathAlloc(tmp.dir, ".", testing.allocator);
    defer testing.allocator.free(dir);
    const fifo = try std.fs.path.joinZ(testing.allocator, &.{ dir, "input" });
    defer testing.allocator.free(fifo);
    const c = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: c_uint) c_int;
    };
    try testing.expectEqual(0, c.mkfifo(fifo, 0o600));
    const producer = try std.posix.openatZ(std.c.AT.FDCWD, fifo, .{ .ACCMODE = .RDWR, .NONBLOCK = true, .CLOEXEC = true }, 0);
    defer platform.close(producer);
    try testing.expectEqual(7, try platform.write(producer, "partial"));
    for ([_][]const []const u8{
        &.{ bin, "--input-file=" },
        &.{ bin, "--input-file", "" },
        &.{ bin, "--input-file", fifo, "--timeout", "1" },
        &.{ bin, "--input-file=/dev/stdin", "--timeout", "10" },
    }, 0..) |argv, i| {
        var child = try std.process.spawn(testing.io, .{
            .argv = argv,
            .stdin = .pipe,
            .stdout = .ignore,
            .stderr = .pipe,
            .pgid = 0,
        });
        var killer: GroupKiller = .{ .pgid = child.id.? };
        const thread = try std.Thread.spawn(.{}, GroupKiller.run, .{&killer});
        var reaped = false;
        defer {
            if (!reaped) {
                std.posix.kill(-child.id.?, std.posix.SIG.KILL) catch {};
                _ = child.wait(testing.io) catch {};
            }
            killer.done.store(true, .seq_cst);
            thread.join();
        }
        if (i == 3) {
            try child.stdin.?.writeStreamingAll(testing.io, "partial");
            platform.sleep(300 * std.time.ns_per_ms);
            try std.posix.kill(child.id.?, std.posix.SIG.INT);
        }
        const diagnostic = try platform.readFileAlloc(child.stderr.?, testing.allocator, 1 << 20);
        defer testing.allocator.free(diagnostic);
        const expected = [_]u8{ 2, 2, 124, 130 };
        const term = try child.wait(testing.io);
        reaped = true;
        try testing.expectEqual(std.process.Child.Term{ .exited = expected[i] }, term);
        try testing.expect(std.mem.indexOf(u8, diagnostic, "panic") == null);
        if (i == 2) try testing.expect(std.mem.indexOf(u8, diagnostic, "7 bytes") != null);
    }
}

test "CLI: native and npm launchers agree on offline output, exit status and cleanup" {
    const bin = @import("fixture_options").claude_p_bin;
    const result = std.process.run(testing.allocator, testing.io, .{
        .argv = &.{ "node", "tests/launcher-cli.mjs", bin },
    }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    errdefer std.debug.print("launcher suite failed:\n{s}\n{s}", .{ result.stdout, result.stderr });
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    try testing.expect(std.mem.indexOf(u8, result.stdout, "launchers agreed") != null);
}
