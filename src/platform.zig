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

pub fn getenv(name: [:0]const u8) ?[]const u8 {
    return std.mem.span(c.getenv(name) orelse return null);
}

extern "c" var environ: [*:null]const ?[*:0]const u8;
extern "c" fn _NSGetEnviron() *[*:null]const ?[*:0]const u8;

pub fn getEnvMap(allocator: Allocator) !std.process.Environ.Map {
    const entries = if (builtin.os.tag.isDarwin()) _NSGetEnviron().* else environ;
    const env: std.process.Environ = .{ .block = .{ .slice = std.mem.span(entries) } };
    return env.createMap(allocator);
}

pub fn getEnvVarOwned(allocator: Allocator, name: [:0]const u8) ![]u8 {
    return allocator.dupe(u8, getenv(name) orelse return error.EnvironmentVariableNotFound);
}

pub fn clockGetTime(clock: c.clockid_t) error{ClockUnavailable}!c.timespec {
    var stamp: c.timespec = undefined;
    if (c.clock_gettime(clock, &stamp) != 0) return error.ClockUnavailable;
    return stamp;
}

pub fn sleep(ns: u64) void {
    io().sleep(.fromNanoseconds(ns), .awake) catch |err| switch (err) {
        error.Canceled => {},
    };
}

pub fn wallMillis() i64 {
    return @intCast(std.Io.Clock.real.now(io()).toMilliseconds());
}

pub fn wallNanos() i128 {
    return std.Io.Clock.real.now(io()).toNanoseconds();
}

pub fn isatty(fd: posix.fd_t) bool {
    return c.isatty(fd) != 0;
}

pub fn close(fd: posix.fd_t) void {
    _ = c.close(fd);
}

pub fn pipe() error{PipeFailed}![2]posix.fd_t {
    var fds: [2]posix.fd_t = undefined;
    if (c.pipe(&fds) != 0) return error.PipeFailed;
    return fds;
}

pub fn pipe2(flags: posix.O) ![2]posix.fd_t {
    if (comptime builtin.os.tag == .linux) {
        var fds: [2]posix.fd_t = undefined;
        if (c.pipe2(&fds, flags) != 0) return error.PipeFailed;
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

pub fn write(fd: posix.fd_t, bytes: []const u8) error{ WriteFailed, WouldBlock, BrokenPipe }!usize {
    while (true) {
        const result = c.write(fd, bytes.ptr, bytes.len);
        switch (c.errno(result)) {
            .SUCCESS => return @intCast(result),
            .INTR => continue,
            .AGAIN => return error.WouldBlock,
            .PIPE => return error.BrokenPipe,
            else => return error.WriteFailed,
        }
    }
}

pub fn dup(fd: posix.fd_t) error{DupFailed}!posix.fd_t {
    const result = c.dup(fd);
    return if (result < 0) error.DupFailed else result;
}

pub fn dup2(from: posix.fd_t, to: posix.fd_t) error{DupFailed}!void {
    if (c.dup2(from, to) < 0) return error.DupFailed;
}

pub fn access(path: []const u8, mode: c_uint) error{ AccessDenied, NameTooLong }!void {
    const path_z = try posix.toPosixPath(path);
    if (c.access(&path_z, mode) != 0) return error.AccessDenied;
}

pub const Mutex = struct {
    mutex: std.Io.Mutex = .init,

    pub fn lock(self: *Mutex) void {
        self.mutex.lockUncancelable(io());
    }

    pub fn unlock(self: *Mutex) void {
        self.mutex.unlock(io());
    }
};

pub const LockedAllocator = struct {
    child_allocator: Allocator,
    mutex: Mutex = .{},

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

/// Read a bounded file through std.Io.
pub fn readFileAlloc(file: std.Io.File, allocator: Allocator, limit: usize) ![]u8 {
    var reader = file.reader(io(), &.{});
    return reader.interface.allocRemaining(allocator, .limited(limit));
}
pub fn seekFile(file: std.Io.File, offset: u64) !void {
    const at = std.math.cast(c.off_t, offset) orelse return error.FileTooBig;
    if (c.lseek(file.handle, at, c.SEEK.SET) < 0) return error.SeekFailed;
}

/// Resolve a path into an ordinary caller-owned byte slice.
pub fn realPathAlloc(dir: std.Io.Dir, path: []const u8, allocator: Allocator) ![]u8 {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try dir.realPathFile(io(), path, &path_buf);
    return allocator.dupe(u8, path_buf[0..n]);
}
