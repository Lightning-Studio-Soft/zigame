//! The editable coat maps must preserve all four lanes as authored.
//! Use the same checks on disk and in the renderer, including packaged assets.
const std = @import("std");
const png = @import("../image/png.zig");
const asset_path = @import("asset_path.zig");

/// Bound both the input and the expanded per-entity allocation before decode.
pub const max_side = 4096;
pub const max_bytes = 72 * 1024 * 1024;

/// Only plain asset paths, never a material, a glTF fragment or a sidecar.
pub fn validPath(path: []const u8) bool {
    return !asset_path.escapesProject(path) and (std.mem.startsWith(u8, path, "assets/") or std.mem.startsWith(u8, path, "assets\\")) and std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".png");
}

/// Caller owns the returned pixels.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8, allow_rgb: bool) !png.Image {
    const header = try png.readHeader(bytes);
    if (header.width > max_side or header.height > max_side) return error.FurMapTooLarge;
    if ((header.color_type != 6 and !(allow_rgb and header.color_type == 2)) or header.bit_depth != 8 or header.interlace != 0) return error.ExpectedRgba8;
    return png.decode(allocator, bytes);
}

/// Raw labels. Accept a grey picture or greys exported in RGB(A).
pub fn decodeRegions(allocator: std.mem.Allocator, bytes: []const u8) !png.Image {
    const header = try png.readHeader(bytes);
    if (header.width > max_side or header.height > max_side) return error.FurMapTooLarge;
    var image = try png.decode(allocator, bytes);
    errdefer image.deinit(allocator);
    if (header.color_type == 2 or header.color_type == 6) {
        for (std.mem.bytesAsSlice([4]u8, image.rgba)) |pixel| {
            if (pixel[0] != pixel[1] or pixel[0] != pixel[2]) return error.ExpectedGreyscale;
        }
    }
    return image;
}
