//! Loading a library never asks the person anything: on Windows a file that is
//! not a library for this machine (a broken build, another architecture, a
//! stranger's `.native/`) must come back as `LoadFailed`, never as the
//! system's "Bad Image" message box — a box blocks the process until someone
//! clicks it, which hangs a test run or a CI runner and puts a dialog in front
//! of a person playing a packaged game (found 2026-10-10: `test:all` stopped on
//! "zigame-native.dll is either not designed to run on Windows or it contains
//! an error … 0xc000012f").
const std = @import("std");
const builtin = @import("builtin");
const library = @import("library.zig");

/// What the stand-in loader saw while it ran.
var seen_mode: u32 = 0;
var loads: usize = 0;

fn standInLoader(path: [*:0]const u16) callconv(.winapi) ?library.windows.Handle {
    _ = path;
    loads += 1;
    seen_mode = library.windows.GetThreadErrorMode();
    return null;
}

test "on Windows a library loads with the system's error boxes off, and the thread's mode is put back" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // Start from the mode a process gets when nothing quieted it — a test
    // runner started by `zig build` inherits a quiet one, a double-clicked
    // game or a runner started another way does not.
    var inherited: u32 = 0;
    try std.testing.expect(library.windows.SetThreadErrorMode(0, &inherited) != 0);
    defer _ = library.windows.SetThreadErrorMode(inherited, null);
    const before = library.windows.GetThreadErrorMode();
    try std.testing.expectEqual(@as(u32, 0), before);
    loads = 0;
    seen_mode = 0;
    try std.testing.expectError(error.LoadFailed, library.Library.openWith("C:\\nowhere\\zigame-native.dll", standInLoader));
    try std.testing.expectEqual(@as(usize, 1), loads);
    // SEM_FAILCRITICALERRORS: the loader's hard-error box ("Bad Image",
    // a missing dependency) is reported to the caller instead.
    try std.testing.expect(seen_mode & library.windows.sem_fail_critical_errors != 0);
    try std.testing.expect(seen_mode & library.windows.sem_no_open_file_error_box != 0);
    try std.testing.expectEqual(before, library.windows.GetThreadErrorMode());
}

test "a file that is not a library is refused as LoadFailed" {
    if (!library.supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = library.host_file_name, .data = "not a library, just some bytes" });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buffer);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}{c}{s}", .{ buffer[0..len], std.fs.path.sep, library.host_file_name });
    try std.testing.expectError(error.LoadFailed, library.Library.open(path));
}
