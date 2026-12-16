//! One bounded icon loader for settings validation, the game host and packaging.
const std = @import("std");
const png = @import("../image/png.zig");
const Project = @import("project.zig").Project;
const metadata = @import("metadata_settings.zig");

pub const max_file_bytes = 32 << 20;
pub const max_dimension = 4096;
pub const min_dimension = 16;
pub const Error = error{ OutOfMemory, InvalidIconPath, IconReadFailed, InvalidIconImage, InvalidIconSize };

/// What is wrong with a refused icon, in words a person can act on.
pub fn describe(err: Error) []const u8 {
    return switch (err) {
        error.InvalidIconPath => "the icon must be a .png under assets/ (a project-relative path, no ..)",
        error.IconReadFailed => "the icon file cannot be read (is it there?)",
        error.InvalidIconImage => "the icon is not a PNG the engine reads: it must be 8-bit (not 16-bit), non-interlaced RGB, RGBA or grayscale, up to 32 MiB",
        error.InvalidIconSize => "the icon must be square, from 16x16 to 4096x4096 pixels",
        error.OutOfMemory => "out of memory",
    };
}

pub fn load(allocator: std.mem.Allocator, project: *const Project, path: []const u8) Error!png.Image {
    if (path.len == 0 or !metadata.validIconPath(path)) return error.InvalidIconPath;
    const bytes = project.readFile(allocator, path, max_file_bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.IconReadFailed,
    };
    defer allocator.free(bytes);
    return decode(allocator, bytes);
}

/// Check every header before the decoder allocates from its dimensions. Exactly
/// one leading IHDR prevents a second oversized header overriding the first.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) Error!png.Image {
    if (bytes.len > max_file_bytes) return error.InvalidIconImage;
    var chunks = png.ChunkIterator.init(bytes) catch return error.InvalidIconImage;
    const header = (chunks.next() catch return error.InvalidIconImage) orelse return error.InvalidIconImage;
    if (!std.mem.eql(u8, &header.kind, "IHDR") or header.data.len != 13) return error.InvalidIconImage;
    const width = std.mem.readInt(u32, header.data[0..4], .big);
    const height = std.mem.readInt(u32, header.data[4..8], .big);
    if (width != height or width < min_dimension or width > max_dimension) return error.InvalidIconSize;
    while (chunks.next() catch return error.InvalidIconImage) |chunk| {
        if (std.mem.eql(u8, &chunk.kind, "IHDR")) return error.InvalidIconImage;
    }
    return png.decode(allocator, bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidIconImage,
    };
}
