//! **Who has a file open**: what tells the file a command writes from one that another
//! program put into the same folder at the same moment. Where a system does not say, the
//! answer is no, so that nothing is taken for the command's own by mistake.
const std = @import("std");
const builtin = @import("builtin");

const Pid = std.posix.pid_t;

/// Whether a process of the group `group` has the file at `path`, a real path, open or
/// runs it (POSIX).
pub fn inGroup(io: std.Io, group: Pid, path: []const u8) bool {
    return switch (builtin.os.tag) {
        .linux => linux.has(io, group, path),
        .macos => macos.has(macos.of_group, @intCast(group), path),
        else => false,
    };
}

/// The same for the processes of the job object `job` (Windows).
pub fn inJob(job: std.os.windows.HANDLE, path: []const u8) bool {
    if (comptime builtin.os.tag != .windows) return false;
    return windows.has(job, path);
}

/// The same for any process that this person may ask about. Not on Windows, which does
/// not take away a file that another program holds.
pub fn anywhere(io: std.Io, path: []const u8) bool {
    return switch (builtin.os.tag) {
        .linux => linux.has(io, null, path),
        .macos => macos.has(macos.all, 0, path),
        else => false,
    };
}

/// `/proc` shows a process's open files and its program as links.
const linux = struct {
    fn has(io: std.Io, group: ?Pid, path: []const u8) bool {
        var proc = std.Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true }) catch return false;
        defer proc.close(io);
        var entries = proc.iterate();
        while (entries.next(io) catch null) |entry| {
            const pid = std.fmt.parseInt(Pid, entry.name, 10) catch continue;
            if (group) |id| if (std.os.linux.getpgid(pid) != @as(usize, @intCast(id))) continue;
            var name: [32]u8 = undefined;
            if (leadsTo(io, proc, std.fmt.bufPrint(&name, "{d}/exe", .{pid}) catch continue, path)) return true;
            var open = proc.openDir(io, std.fmt.bufPrint(&name, "{d}/fd", .{pid}) catch continue, .{ .iterate = true }) catch continue;
            defer open.close(io);
            var files = open.iterate();
            while (files.next(io) catch null) |file| if (leadsTo(io, open, file.name, path)) return true;
        }
        return false;
    }

    fn leadsTo(io: std.Io, dir: std.Io.Dir, name: []const u8, path: []const u8) bool {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = dir.readLink(io, name, &buffer) catch return false;
        return std.mem.eql(u8, buffer[0..length], path);
    }
};

/// libproc answers it by itself.
const macos = struct {
    /// `PROC_ALL_PIDS` and `PROC_PGRP_ONLY`.
    const all: u32 = 1;
    const of_group: u32 = 2;

    extern "c" fn proc_listpidspath(kind: u32, info: u32, path: [*:0]const u8, flags: u32, pids: [*]Pid, size: c_int) c_int;

    fn has(kind: u32, info: u32, path: []const u8) bool {
        var buffer: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
        if (path.len >= buffer.len) return false;
        @memcpy(buffer[0..path.len], path);
        buffer[path.len] = 0;
        var pids: [16]Pid = undefined;
        return proc_listpidspath(kind, info, buffer[0..path.len :0], 0, &pids, @sizeOf(@TypeOf(pids))) > 0;
    }
};

/// The system lists the processes that use a file; the job knows its own.
const windows = struct {
    const HANDLE = std.os.windows.HANDLE;

    /// `FILE_PROCESS_IDS_USING_FILE_INFORMATION`, with room for a few.
    const Users = extern struct { count: u32, ids: [64]usize };

    const read_attributes: u32 = 0x80;
    const share_everything: u32 = 0x7;
    const open_existing: u32 = 3;
    const query_limited: u32 = 0x1000;

    extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, disposition: u32, flags: u32, template: ?HANDLE) callconv(.winapi) HANDLE;
    extern "kernel32" fn OpenProcess(access: u32, inherit: c_int, pid: u32) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn IsProcessInJob(process: HANDLE, job: ?HANDLE, result: *c_int) callconv(.winapi) c_int;

    fn has(job: HANDLE, path: []const u8) bool {
        var wide: [1024]u16 = undefined;
        if (path.len >= wide.len) return false;
        const length = std.unicode.utf8ToUtf16Le(&wide, path) catch return false;
        wide[length] = 0;
        // Its attributes alone: that a writer shares nothing does not stand in the way.
        const file = CreateFileW(wide[0..length :0], read_attributes, share_everything, null, open_existing, 0, null);
        if (file == std.os.windows.INVALID_HANDLE_VALUE) return false;
        defer std.os.windows.CloseHandle(file);
        var users: Users = undefined;
        var status: std.os.windows.IO_STATUS_BLOCK = undefined;
        if (std.os.windows.ntdll.NtQueryInformationFile(file, &status, &users, @sizeOf(Users), .ProcessIdsUsingFile) != .SUCCESS) return false;
        for (users.ids[0..@min(users.count, users.ids.len)]) |pid| {
            const process = OpenProcess(query_limited, 0, @intCast(pid)) orelse continue;
            defer std.os.windows.CloseHandle(process);
            var inside: c_int = 0;
            if (IsProcessInJob(process, job, &inside) != 0 and inside != 0) return true;
        }
        return false;
    }
};
