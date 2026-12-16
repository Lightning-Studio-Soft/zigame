//! Renaming a file that may be a **running executable** — the updater's swap
//! (`update.zig`) renames the game's own image aside while it runs.
//!
//! Windows allows that rename: `MoveFileExW` opens the source for `DELETE`
//! only, and a mapped image shares delete. The pinned std's `Dir.rename`
//! (`Io.Threaded.dirRenameWindowsInner`) opens it for `GENERIC_WRITE | DELETE`
//! instead, and a running image can never be opened for writing — so it
//! answers `error.FileBusy` for exactly the file the swap exists to move. That
//! is why the Phase 14 live gate (2026-09-27) saw every staged update refused
//! at the next start on a stock Windows 11 machine, which the docs had blamed
//! on antivirus. Everywhere else `std`'s rename is used unchanged.
const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;

pub const Error = error{
    /// Someone holds the file without sharing delete (antivirus scanning it,
    /// another program with it open).
    FileBusy,
    AccessDenied,
    FileNotFound,
    /// The two paths are on different volumes: a rename cannot cross them.
    CrossDevice,
    InvalidWtf8,
    NameTooLong,
    OutOfMemory,
    Unexpected,
};

const win32 = struct {
    const MOVEFILE_REPLACE_EXISTING: u32 = 0x1;
    const ERROR_FILE_NOT_FOUND: u32 = 2;
    const ERROR_PATH_NOT_FOUND: u32 = 3;
    const ERROR_ACCESS_DENIED: u32 = 5;
    const ERROR_NOT_SAME_DEVICE: u32 = 17;
    const ERROR_SHARING_VIOLATION: u32 = 32;
    const ERROR_LOCK_VIOLATION: u32 = 33;
    const ERROR_FILENAME_EXCED_RANGE: u32 = 206;
    extern "kernel32" fn MoveFileExW(existing: [*:0]const u16, new: [*:0]const u16, flags: u32) callconv(.winapi) i32;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
};

/// Rename `from` to `to` (both absolute, or both relative to the process's
/// working directory), replacing a FILE already at `to`. On Windows `from` may
/// be an executable that is running right now.
pub fn rename(allocator: Allocator, io: std.Io, from: []const u8, to: []const u8) Error!void {
    if (builtin.os.tag != .windows) {
        return std.Io.Dir.cwd().rename(from, std.Io.Dir.cwd(), to, io) catch |err| switch (err) {
            error.FileBusy => error.FileBusy,
            error.AccessDenied, error.PermissionDenied => error.AccessDenied,
            error.FileNotFound => error.FileNotFound,
            error.CrossDevice => error.CrossDevice,
            error.NameTooLong => error.NameTooLong,
            else => error.Unexpected,
        };
    }
    const from_wide = try widePath(allocator, from);
    defer allocator.free(from_wide);
    const to_wide = try widePath(allocator, to);
    defer allocator.free(to_wide);
    if (win32.MoveFileExW(from_wide.ptr, to_wide.ptr, win32.MOVEFILE_REPLACE_EXISTING) != 0) return;
    return switch (win32.GetLastError()) {
        win32.ERROR_SHARING_VIOLATION, win32.ERROR_LOCK_VIOLATION => error.FileBusy,
        win32.ERROR_ACCESS_DENIED => error.AccessDenied,
        win32.ERROR_FILE_NOT_FOUND, win32.ERROR_PATH_NOT_FOUND => error.FileNotFound,
        win32.ERROR_NOT_SAME_DEVICE => error.CrossDevice,
        win32.ERROR_FILENAME_EXCED_RANGE => error.NameTooLong,
        else => error.Unexpected,
    };
}

/// `path` as a NUL-terminated WTF-16 string for a Win32 call. A drive-absolute
/// path gets the `\\?\` prefix (backslashes only), so a game installed deeper
/// than MAX_PATH still updates. Caller frees.
fn widePath(allocator: Allocator, path: []const u8) Error![:0]u16 {
    const drive_absolute = path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and (path[2] == '\\' or path[2] == '/');
    if (!drive_absolute) return std.unicode.wtf8ToWtf16LeAllocZ(allocator, path);
    const prefix = "\\\\?\\";
    const prefixed = try allocator.alloc(u8, prefix.len + path.len);
    defer allocator.free(prefixed);
    @memcpy(prefixed[0..prefix.len], prefix);
    for (path, prefixed[prefix.len..]) |byte, *out| out.* = if (byte == '/') '\\' else byte;
    return std.unicode.wtf8ToWtf16LeAllocZ(allocator, prefixed);
}
