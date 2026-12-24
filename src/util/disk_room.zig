//! **How much room a disk has left** for the person, which the standard library does
//! not say. Asked before something large is loaded, and again when loading failed: a
//! full disk is told from the number, never from a system's words.
const std = @import("std");
const builtin = @import("builtin");

/// Free bytes on the disk that holds the existing folder `path`, as this person may
/// use them; null where nobody can tell.
pub fn free(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ?u64 {
    _ = io;
    switch (builtin.os.tag) {
        .windows => {
            const wide = std.unicode.utf8ToUtf16LeAllocZ(allocator, path) catch return null;
            defer allocator.free(wide);
            var available: u64 = 0;
            if (windows.GetDiskFreeSpaceExW(wide, &available, null, null) == 0) return null;
            return available;
        },
        .linux => {
            if (@sizeOf(usize) != 8) return null;
            const name = allocator.dupeSentinel(u8, path, 0) catch return null;
            defer allocator.free(name);
            // `struct statfs` of 64-bit Linux: type, block size, blocks, free, available, …
            var answer: [32]u64 = @splat(0);
            const code = std.os.linux.syscall2(.statfs, @intFromPtr(name.ptr), @intFromPtr(&answer));
            if (std.os.linux.errno(code) != .SUCCESS) return null;
            return std.math.mul(u64, answer[4], answer[1]) catch null;
        },
        .macos => {
            const name = allocator.dupeSentinel(u8, path, 0) catch return null;
            defer allocator.free(name);
            var answer: mac.Statvfs = undefined;
            if (mac.statvfs(name.ptr, &answer) != 0) return null;
            return std.math.mul(u64, answer.available, answer.fragment_size) catch null;
        },
        else => return null,
    }
}

/// `free` for a `path` that may not be there yet: its nearest folder that is.
pub fn freeFor(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ?u64 {
    var at = path;
    while (true) {
        if (free(allocator, io, at)) |bytes| return bytes;
        at = std.fs.path.dirname(at) orelse return null;
    }
}

const windows = struct {
    extern "kernel32" fn GetDiskFreeSpaceExW(path: [*:0]const u16, available: ?*u64, total: ?*u64, total_free: ?*u64) callconv(.winapi) c_int;
};

const mac = struct {
    /// `struct statvfs` of `<sys/statvfs.h>`: its counts are 32 bits wide.
    const Statvfs = extern struct {
        block_size: c_ulong,
        fragment_size: c_ulong,
        blocks: c_uint,
        free: c_uint,
        available: c_uint,
        files: c_uint,
        files_free: c_uint,
        files_available: c_uint,
        id: c_ulong,
        flags: c_ulong,
        name_max: c_ulong,
    };
    extern "c" fn statvfs(path: [*:0]const u8, answer: *Statvfs) c_int;
};

test "a folder that is there has some room, and one that is not has no answer" {
    if (builtin.os.tag != .windows and builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const room = free(std.testing.allocator, std.testing.io, buffer[0..length]) orelse return error.NoAnswer;
    // More than a page, less than a zebibyte's worth of blocks read from the wrong field.
    try std.testing.expect(room > 4096 and room < 1 << 60);
    try std.testing.expectEqual(null, free(std.testing.allocator, std.testing.io, "/no/such/folder/anywhere"));
    // One that is to be made is on the disk of the folder it is made in.
    const later = try std.fs.path.join(std.testing.allocator, &.{ buffer[0..length], "not", "yet" });
    defer std.testing.allocator.free(later);
    try std.testing.expectEqual(null, free(std.testing.allocator, std.testing.io, later));
    try std.testing.expect(freeFor(std.testing.allocator, std.testing.io, later).? > 4096);
}
