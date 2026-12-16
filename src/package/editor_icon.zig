//! **The editor's icon**: the z with the accent dot.
//! Its source is `brand/zigame-icon.svg`; the PNGs beside it are
//! made from it by `tools/brand/render_icon.sh` and embedded here, so what a
//! download carries is exactly what the renderer drew (docs/PACKAGING.md). Core-only: no window, no platform API.
const std = @import("std");
const builtin = @import("builtin");
const icon_formats = @import("icon_formats.zig");
const png = @import("../image/png.zig");

const Allocator = std.mem.Allocator;
/// The icon is the desktop editor's: none of it is in a browser game's download.
const web = builtin.cpu.arch.isWasm();

/// Apple's icon grid (the square is 824 of 1024, with its shadow), 1024 px:
/// the icns, which shrinks it to every size Finder asks for.
pub const grid_1024_png = if (web) "" else @embedFile("brand/zigame-icon-1024.png");

/// The same at 256 px, drawn at that size: the AppImage's icon and a Linux
/// window's.
pub const grid_256_png = if (web) "" else @embedFile("brand/zigame-icon-256.png");

/// The square alone, edge to edge and without the shadow, 256 px: Windows,
/// whose icons fill their box (the zip's `zigame.exe` and the window).
pub const square_256_png = if (web) "" else @embedFile("brand/zigame-icon-square-256.png");

/// The macOS icon file (`Contents/Resources/zigame.icns`). Caller frees.
pub fn icns(allocator: Allocator) ![]u8 {
    var image = try png.decode(allocator, grid_1024_png);
    defer image.deinit(allocator);
    return icon_formats.icns(allocator, image);
}

/// The Windows icon file (every size `icon_formats.ico_sizes` lists). Caller
/// frees.
pub fn ico(allocator: Allocator) ![]u8 {
    var image = try png.decode(allocator, square_256_png);
    defer image.deinit(allocator);
    return icon_formats.ico(allocator, image);
}

/// What the editor's window shows on `os`: the full-bleed square on Windows,
/// the grid elsewhere. (macOS's Dock shows the `.app`'s icns; the editor does
/// not set a window icon there: `editor/window_icon.zig`.)
pub fn windowPng(os: std.Target.Os.Tag) []const u8 {
    return if (os == .windows) square_256_png else grid_256_png;
}

/// `windowPng` for this build.
pub const window_png = windowPng(builtin.os.tag);
