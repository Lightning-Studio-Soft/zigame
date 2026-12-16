//! The editor's icon on its window (docs/PACKAGING.md): what Windows' taskbar shows, and on Linux what a compositor that
//! asks for one (xdg-toplevel-icon) shows. macOS is left alone: its Dock
//! shows the `.app`'s icns, and SDL would replace that with a flat picture.
const std = @import("std");
const builtin = @import("builtin");
const sdl3 = @import("sdl3");
const editor_icon = @import("../package/editor_icon.zig");
const png = @import("../image/png.zig");

/// Whether the editor sets its window's icon on this platform.
pub const sets_icon = builtin.os.tag != .macos;

/// Give `window` the editor's icon (`editor_icon.window_png`). SDL copies the
/// pixels, so nothing here outlives the call.
pub fn apply(allocator: std.mem.Allocator, window: sdl3.video.Window) !void {
    if (comptime !sets_icon) return;
    var image = try png.decode(allocator, editor_icon.window_png);
    defer image.deinit(allocator);
    const surface = try sdl3.surface.Surface.initFrom(image.width, image.height, .array_rgba_32, image.rgba);
    defer surface.deinit();
    try window.setIcon(surface);
}
