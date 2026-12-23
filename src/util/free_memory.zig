//! **How much memory this machine can still give**, as the system itself
//! reckons it (what is free, and what it would hand over at once), for whoever
//! decides how many programs run side by side (`ops/blender_background.zig`).
const std = @import("std");
const builtin = @import("builtin");

/// Bytes a new program could still take, or null where the system does not
/// say. A few microseconds: one small read, or one call.
pub fn available(io: std.Io) ?u64 {
    switch (builtin.os.tag) {
        .linux => {
            var buffer: [4096]u8 = undefined;
            return parseMeminfo(std.Io.Dir.cwd().readFile(io, "/proc/meminfo", &buffer) catch return null);
        },
        .macos => return darwin(),
        .windows => return windows.available(),
        else => return null,
    }
}

/// `MemAvailable` of `/proc/meminfo`, in bytes: what Linux says a new program
/// can have without swapping, its caches counted as free.
pub fn parseMeminfo(text: []const u8) ?u64 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const rest = if (std.mem.startsWith(u8, line, "MemAvailable:")) line["MemAvailable:".len..] else continue;
        var words = std.mem.tokenizeAny(u8, rest, " \t\r");
        const kilobytes = std.fmt.parseInt(u64, words.next() orelse return null, 10) catch return null;
        return std.math.mul(u64, kilobytes, 1024) catch null;
    }
    return null;
}

/// The share of the memory macOS calls free (`memory_pressure` prints the same
/// number), of what the machine has.
fn darwin() ?u64 {
    if (comptime builtin.os.tag != .macos) return null;
    var percent: c_int = 0;
    var length: usize = @sizeOf(c_int);
    if (std.c.sysctlbyname("kern.memorystatus_level", &percent, &length, null, 0) != 0) return null;
    const total = std.process.totalSystemMemory() catch return null;
    return total / 100 * @as(u64, @intCast(std.math.clamp(percent, 0, 100)));
}

const windows = struct {
    /// `MEMORYSTATUSEX`.
    const Status = extern struct {
        length: u32 = @sizeOf(Status),
        load_percent: u32 = 0,
        total_physical: u64 = 0,
        available_physical: u64 = 0,
        total_commit: u64 = 0,
        available_commit: u64 = 0,
        total_virtual: u64 = 0,
        available_virtual: u64 = 0,
        available_extended_virtual: u64 = 0,
    };

    extern "kernel32" fn GlobalMemoryStatusEx(status: *Status) callconv(.winapi) c_int;

    /// The smaller of the memory that is free and what may still be promised.
    fn available() ?u64 {
        if (comptime builtin.os.tag != .windows) return null;
        var status: Status = .{};
        if (GlobalMemoryStatusEx(&status) == 0) return null;
        return @min(status.available_physical, status.available_commit);
    }
};

test "the memory a new program can have is read from Linux's own line, and this machine answers one" {
    const text = "MemTotal:       131746000 kB\nMemFree:         1512344 kB\nMemAvailable:   56012800 kB\nBuffers:  12 kB\n";
    try std.testing.expectEqual(@as(?u64, 56012800 * 1024), parseMeminfo(text));
    try std.testing.expectEqual(@as(?u64, null), parseMeminfo("MemTotal: 12 kB\n"));
    try std.testing.expectEqual(@as(?u64, null), parseMeminfo("MemAvailable:\n"));
    switch (builtin.os.tag) {
        .linux, .macos, .windows => try std.testing.expect(available(std.testing.io).? > 0),
        else => {},
    }
}
