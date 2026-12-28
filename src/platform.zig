//! Blocking POSIX and std.Io operations shared by the CLI and PTY reader threads.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const c = std.c;
const Allocator = std.mem.Allocator;

/// Native blocking I/O. The project performs asynchronous work on its own threads.
pub fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// Look up an environment variable by NUL-terminated name, returning null if unset.
pub fn getenv(name: [:0]const u8) ?[]const u8 {
    std.debug.assert(name.len > 0);
    return std.mem.span(c.getenv(name) orelse return null);
}

extern "c" var environ: [*:null]const ?[*:0]const u8;
extern "c" fn _NSGetEnviron() *[*:null]const ?[*:0]const u8;

/// Snapshot the process environment into a caller-owned `Environ.Map`.
pub fn getEnvMap(allocator: Allocator) !std.process.Environ.Map {
    const entries = if (builtin.os.tag.isDarwin()) _NSGetEnviron().* else environ;
    const env: std.process.Environ = .{ .block = .{ .slice = std.mem.span(entries) } };
    return env.createMap(allocator);
}

/// Duplicate the value of environment variable `name` into `allocator`.
pub fn getEnvVarOwned(allocator: Allocator, name: [:0]const u8) ![]u8 {
    std.debug.assert(name.len > 0);
    return allocator.dupe(u8, getenv(name) orelse return error.EnvironmentVariableNotFound);
}

/// Query a POSIX clock directly via `clock_gettime`.
pub fn clockGetTime(clock: c.clockid_t) error{ClockUnavailable}!c.timespec {
    var stamp: c.timespec = undefined;
    if (c.clock_gettime(clock, &stamp) != 0) return error.ClockUnavailable;
    std.debug.assert(stamp.nsec >= 0 and stamp.nsec < std.time.ns_per_s);
    return stamp;
}

/// Sleep the current thread for `ns` nanoseconds on the awake monotonic clock.
pub fn sleep(ns: u64) void {
    io().sleep(.fromNanoseconds(ns), .awake) catch |err| switch (err) {
        error.Canceled => {},
    };
}

/// Current wall-clock timestamp in Unix milliseconds.
pub fn wallMillis() i64 {
    return @intCast(std.Io.Clock.real.now(io()).toMilliseconds());
}

/// Current wall-clock timestamp in Unix nanoseconds.
pub fn wallNanos() i128 {
    return std.Io.Clock.real.now(io()).toNanoseconds();
}

/// Return true when POSIX descriptor `fd` refers to an interactive TTY.
pub fn isatty(fd: posix.fd_t) bool {
    std.debug.assert(fd >= 0);
    return c.isatty(fd) != 0;
}

/// Close POSIX descriptor `fd`, ignoring close errors.
pub fn close(fd: posix.fd_t) void {
    std.debug.assert(fd >= 0);
    _ = c.close(fd);
}

/// Create an anonymous POSIX pipe returning `[read_fd, write_fd]`.
pub fn pipe() error{PipeFailed}![2]posix.fd_t {
    var fds: [2]posix.fd_t = undefined;
    if (c.pipe(&fds) != 0) return error.PipeFailed;
    std.debug.assert(fds[0] >= 0 and fds[1] >= 0 and fds[0] != fds[1]);
    return fds;
}

/// Create a POSIX pipe with `NONBLOCK` and/or `CLOEXEC` flags applied to both ends.
pub fn pipe2(flags: posix.O) ![2]posix.fd_t {
    if (comptime builtin.os.tag == .linux) {
        var fds: [2]posix.fd_t = undefined;
        if (c.pipe2(&fds, flags) != 0) return error.PipeFailed;
        std.debug.assert(fds[0] >= 0 and fds[1] >= 0);
        return fds;
    }

    const fds = try pipe();
    errdefer for (fds) |fd| close(fd);
    for (fds) |fd| {
        if (flags.NONBLOCK and c.fcntl(fd, c.F.SETFL, @as(c_int, @bitCast(@as(u32, @bitCast(flags))))) < 0)
            return error.PipeFailed;
        if (flags.CLOEXEC and c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) < 0)
            return error.PipeFailed;
    }
    return fds;
}

/// Write `bytes` to `fd`, retrying on `EINTR` and surfacing nonblocking/pipe errors.
pub fn write(fd: posix.fd_t, bytes: []const u8) error{ WriteFailed, WouldBlock, BrokenPipe }!usize {
    std.debug.assert(fd >= 0);
    while (true) {
        const result = c.write(fd, bytes.ptr, bytes.len);
        switch (c.errno(result)) {
            .SUCCESS => {
                const n: usize = @intCast(result);
                std.debug.assert(n <= bytes.len);
                return n;
            },
            .INTR => continue,
            .AGAIN => return error.WouldBlock,
            .PIPE => return error.BrokenPipe,
            else => return error.WriteFailed,
        }
    }
}

/// Duplicate descriptor `fd` via POSIX `dup`.
pub fn dup(fd: posix.fd_t) error{DupFailed}!posix.fd_t {
    std.debug.assert(fd >= 0);
    const result = c.dup(fd);
    return if (result < 0) error.DupFailed else result;
}

/// Duplicate descriptor `from` onto `to` via POSIX `dup2`.
pub fn dup2(from: posix.fd_t, to: posix.fd_t) error{DupFailed}!void {
    std.debug.assert(from >= 0 and to >= 0);
    if (c.dup2(from, to) < 0) return error.DupFailed;
}

/// Check accessibility of `path` with POSIX `access(2)` `mode` bits.
pub fn access(path: []const u8, mode: c_uint) error{ AccessDenied, NameTooLong }!void {
    std.debug.assert(path.len > 0);
    const path_z = try posix.toPosixPath(path);
    if (c.access(&path_z, mode) != 0) return error.AccessDenied;
}

/// Uncancelable blocking mutex backed by `std.Io.Mutex`.
pub const Mutex = struct {
    mutex: std.Io.Mutex = .init,

    /// Acquire the mutex without cancellation.
    pub fn lock(self: *Mutex) void {
        self.mutex.lockUncancelable(io());
    }

    /// Release the mutex.
    pub fn unlock(self: *Mutex) void {
        self.mutex.unlock(io());
    }
};

/// Thread-safe allocator wrapper serializing a backing `Allocator` with `Mutex`.
pub const LockedAllocator = struct {
    child_allocator: Allocator,
    mutex: Mutex = .{},

    /// Return a `std.mem.Allocator` interface guarded by `self.mutex`.
    pub fn allocator(self: *LockedAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.child_allocator.rawAlloc(len, alignment, ret);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) bool {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.child_allocator.rawResize(memory, alignment, len, ret);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) ?[*]u8 {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.child_allocator.rawRemap(memory, alignment, len, ret);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        defer self.mutex.unlock();
        self.child_allocator.rawFree(memory, alignment, ret);
    }
};

/// Read a bounded file from its current offset through `std.Io`, returning caller-owned bytes.
pub fn readFileAlloc(file: std.Io.File, allocator: Allocator, limit: usize) ![]u8 {
    std.debug.assert(limit > 0);
    var reader = file.readerStreaming(io(), &.{});
    return reader.interface.allocRemaining(allocator, .limited(limit));
}

/// Seek `file` to absolute byte `offset` via `lseek(SEEK_SET)`.
pub fn seekFile(file: std.Io.File, offset: u64) !void {
    const at = std.math.cast(c.off_t, offset) orelse return error.FileTooBig;
    if (c.lseek(file.handle, at, c.SEEK.SET) < 0) return error.SeekFailed;
}

/// Resolve a path into an ordinary caller-owned byte slice.
pub fn realPathAlloc(dir: std.Io.Dir, path: []const u8, allocator: Allocator) ![]u8 {
    std.debug.assert(path.len > 0);
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try dir.realPathFile(io(), path, &path_buf);
    std.debug.assert(n > 0 and n <= path_buf.len);
    return allocator.dupe(u8, path_buf[0..n]);
}

// -------- tests --------
const testing = std.testing;

test "platform: getenv and getEnvVarOwned report missing vars cleanly" {
    try testing.expect(getenv("CLAUDE_P_DEFINITELY_UNSET_VAR_99999") == null);
    try testing.expectError(
        error.EnvironmentVariableNotFound,
        getEnvVarOwned(testing.allocator, "CLAUDE_P_DEFINITELY_UNSET_VAR_99999"),
    );
}

test "platform: getEnvMap snapshots process environment without leaking" {
    var map = try getEnvMap(testing.allocator);
    defer map.deinit();
    try testing.expect(map.count() > 0);
}

test "platform: clocks return positive monotonic and wall timestamps" {
    try testing.expect(wallMillis() > 0);
    try testing.expect(wallNanos() > 0);
    const ts = try clockGetTime(c.CLOCK.MONOTONIC);
    try testing.expect(ts.nsec >= 0 and ts.nsec < std.time.ns_per_s);
}

test "platform: pipe, pipe2, write, dup, and close round-trip bytes" {
    const fds = try pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
    defer close(fds[0]);
    defer close(fds[1]);
    try testing.expect(!isatty(fds[0]));
    const dup_rd = try dup(fds[0]);
    defer close(dup_rd);
    try testing.expectEqual(@as(usize, 5), try write(fds[1], "hello"));
    var buf: [8]u8 = undefined;
    const n = try posix.read(dup_rd, &buf);
    try testing.expectEqualStrings("hello", buf[0..n]);
}

test "platform: LockedAllocator serializes alloc, resize, and free cleanly" {
    var locked: LockedAllocator = .{ .child_allocator = testing.allocator };
    const alloc = locked.allocator();
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(alloc);
    for (0..64) |_| try list.appendSlice(alloc, "claude-p");
    try testing.expectEqual(@as(usize, 512), list.items.len);
}

test "platform: readFileAlloc, seekFile, realPathAlloc, and access on temp file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io(), .{ .sub_path = "sample.txt", .data = "0123456789" });
    const abs = try realPathAlloc(tmp.dir, "sample.txt", testing.allocator);
    defer testing.allocator.free(abs);
    try access(abs, c.R_OK);
    const f = try tmp.dir.openFile(io(), "sample.txt", .{});
    defer f.close(io());
    try seekFile(f, 4);
    const tail = try readFileAlloc(f, testing.allocator, 64);
    defer testing.allocator.free(tail);
    try testing.expectEqualStrings("456789", tail);
}

test "platform: sleep zero returns promptly" {
    sleep(0);
}

test "platform: getenv finds PATH on POSIX hosts" {
    const p = getenv("PATH");
    try testing.expect(p != null and p.?.len > 0);
}

test "platform: getEnvVarOwned returns owned copy of PATH" {
    const p = try getEnvVarOwned(testing.allocator, "PATH");
    defer testing.allocator.free(p);
    try testing.expect(p.len > 0);
}

test "platform: wallMillis and wallNanos agree in order of magnitude" {
    const ms = wallMillis();
    const ns = wallNanos();
    try testing.expect(ns >= @as(i128, ms - 1000) * std.time.ns_per_ms);
}

test "platform: pipe returns two distinct non-negative descriptors" {
    const fds = try pipe();
    defer close(fds[0]);
    defer close(fds[1]);
    try testing.expect(fds[0] >= 0 and fds[1] >= 0 and fds[0] != fds[1]);
}

test "platform: pipe2 applies CLOEXEC without failing" {
    const fds = try pipe2(.{ .CLOEXEC = true });
    defer close(fds[0]);
    defer close(fds[1]);
    for (fds) |fd| {
        const flags = c.fcntl(fd, c.F.GETFD);
        try testing.expect(flags >= 0 and flags & c.FD_CLOEXEC != 0);
    }
    try testing.expectEqual(@as(usize, 3), try write(fds[1], "abc"));
}

test "platform: write returns empty write on zero-length slice" {
    const fds = try pipe();
    defer close(fds[0]);
    defer close(fds[1]);
    try testing.expectEqual(@as(usize, 0), try write(fds[1], ""));
}

test "platform: dup2 redirects descriptor onto target slot" {
    const fds = try pipe();
    defer close(fds[0]);
    defer close(fds[1]);
    // An unrelated pipe, so the read below succeeds only through the redirect.
    const other = try pipe2(.{ .NONBLOCK = true });
    defer close(other[0]);
    defer close(other[1]);
    const slot = try dup(other[0]);
    defer close(slot);
    try dup2(fds[0], slot);
    try testing.expectEqual(@as(usize, 2), try write(fds[1], "ok"));
    var buf: [4]u8 = undefined;
    const n = try posix.read(slot, &buf);
    try testing.expectEqualStrings("ok", buf[0..n]);
}

test "platform: access returns AccessDenied for nonexistent path" {
    try testing.expectError(error.AccessDenied, access("/nonexistent/claude-p-missing-99999", c.F_OK));
}

test "platform: Mutex serializes concurrent counter increments" {
    const Ctx = struct {
        mu: Mutex = .{},
        total: usize = 0,
        fn worker(self: *@This()) void {
            for (0..2000) |_| {
                self.mu.lock();
                self.total += 1;
                self.mu.unlock();
            }
        }
    };
    var ctx: Ctx = .{};
    var t1 = try std.Thread.spawn(.{}, Ctx.worker, .{&ctx});
    var t2 = try std.Thread.spawn(.{}, Ctx.worker, .{&ctx});
    t1.join();
    t2.join();
    try testing.expectEqual(@as(usize, 4000), ctx.total);
}

test "platform: LockedAllocator handles concurrent thread allocations without leaks" {
    const Ctx = struct {
        alloc: Allocator,
        fn worker(alloc: Allocator) void {
            for (0..64) |_| {
                const mem = alloc.alloc(u8, 64) catch unreachable;
                @memset(mem, 0x5a);
                alloc.free(mem);
            }
        }
    };
    var locked: LockedAllocator = .{ .child_allocator = testing.allocator };
    const alloc = locked.allocator();
    var t1 = try std.Thread.spawn(.{}, Ctx.worker, .{alloc});
    var t2 = try std.Thread.spawn(.{}, Ctx.worker, .{alloc});
    t1.join();
    t2.join();
}

test "platform: readFileAlloc returns StreamTooLong when file exceeds limit" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io(), .{ .sub_path = "big.txt", .data = "0123456789abcdef" });
    const f = try tmp.dir.openFile(io(), "big.txt", .{});
    defer f.close(io());
    try testing.expectError(error.StreamTooLong, readFileAlloc(f, testing.allocator, 4));
}

test "platform: seekFile rejects offset exceeding off_t range" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io(), .{ .sub_path = "s.txt", .data = "hi" });
    const f = try tmp.dir.openFile(io(), "s.txt", .{});
    defer f.close(io());
    try testing.expectError(error.FileTooBig, seekFile(f, std.math.maxInt(u64)));
}

test "platform: realPathAlloc fails cleanly on nonexistent path" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.expectError(error.FileNotFound, realPathAlloc(tmp.dir, "missing.txt", testing.allocator));
}
