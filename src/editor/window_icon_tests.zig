//! The editor's window icon (`window_icon.zig`) on a hidden native window.
const std = @import("std");
const builtin = @import("builtin");
const window_icon = @import("window_icon.zig");

test "the editor's window gets the editor's icon on Windows and Linux, not on macOS" {
    const sdl3 = @import("sdl3");
    try std.testing.expectEqual(builtin.os.tag != .macos, window_icon.sets_icon);
    try sdl3.init(.{ .video = true });
    // Only the reference taken here: `sdl3.shutdown()` (`SDL_Quit`) would tear
    // down the video subsystem `headless.sharedDevice` holds for the whole test
    // binary (see `platform/gamepad_tests.zig`).
    defer sdl3.quit(.{ .video = true });
    if (window_icon.sets_icon) try @import("../platform/window_test_support.zig").needRealWindow("window icons");
    const window = try sdl3.video.Window.init("Editor icon", 100, 100, .{ .hidden = true });
    defer window.deinit();
    if (builtin.os.tag == .windows) {
        const native = struct {
            extern "user32" fn SendMessageW(?*anyopaque, u32, usize, isize) callconv(.winapi) isize;
        };
        const hwnd = (try window.getProperties()).win32_hwnd.?.value;
        // WM_GETICON / ICON_BIG: the window owns a copy after the PNG and the
        // surface are freed.
        try window_icon.apply(std.testing.allocator, window);
        try std.testing.expect(native.SendMessageW(hwnd, 0x7f, 1, 0) != 0);
    } else {
        // No platform API reads a window's icon back; that it installs
        // without an error is what can be checked here.
        try window_icon.apply(std.testing.allocator, window);
    }
}
