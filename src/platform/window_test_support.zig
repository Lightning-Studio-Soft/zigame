//! What a test of a real window asks first: whether SDL's video driver makes
//! one. Not a test file itself.
const std = @import("std");
const sdl3 = @import("sdl3");

/// SDL's drivers that show nothing. Their windows are enough to draw the
/// editor's panes through (docs/TESTING.md → "CI"), and have no icon and no
/// native handles.
const windowless = [_][]const u8{ "offscreen", "dummy" };

/// Whether `driver`, as SDL names it, is one of those.
pub fn isWindowless(driver: ?[]const u8) bool {
    const name = driver orelse return false;
    for (windowless) |one| if (std.mem.eql(u8, name, one)) return true;
    return false;
}

/// Skip the test when SDL's driver has no `what` ("window icons"). Every driver
/// that shows windows goes on. Call it after `sdl3.init(.{ .video = true })`.
pub fn needRealWindow(comptime what: []const u8) error{SkipZigTest}!void {
    const driver = sdl3.video.getCurrentDriverName();
    if (!isWindowless(driver)) return;
    std.debug.print("SDL's {s} video driver has no " ++ what ++ "; skipping\n", .{driver.?});
    return error.SkipZigTest;
}
