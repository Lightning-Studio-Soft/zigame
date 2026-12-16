//! Shared reading and platform representations of saved game identity.
const std = @import("std");
const launch = @import("launch.zig");
const model = @import("../project/metadata_settings.zig");

pub fn read(allocator: std.mem.Allocator, io: std.Io, bundle_dir: []const u8) !std.json.Parsed(launch.Config) {
    const path = try std.fs.path.join(allocator, &.{ bundle_dir, launch.file_name });
    defer allocator.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(launch.max_bytes));
    defer allocator.free(bytes);
    const parsed = try launch.parse(allocator, bytes);
    errdefer parsed.deinit();
    try (model.Settings{ .version = parsed.value.version, .author = parsed.value.author, .icon = parsed.value.icon }).validate();
    return parsed;
}

/// Native numeric version fields have narrower ranges than the game's version
/// string. Keep that string verbatim in launch/manifest and descriptive fields;
/// fill absent numbers with zero, drop suffixes, and saturate native fields.
pub fn versionParts(text: []const u8) [4]u16 {
    var result: [4]u16 = @splat(0);
    const numeric = std.mem.sliceTo(std.mem.sliceTo(text, '+'), '-');
    var parts = std.mem.splitScalar(u8, numeric, '.');
    for (&result) |*part| {
        const next = parts.next() orelse break;
        part.* = @intCast(@min(std.fmt.parseInt(u64, next, 10) catch 0, 65535));
    }
    return result;
}

pub fn windowsVersion(buffer: *[24]u8, text: []const u8) []const u8 {
    const parts = versionParts(text);
    return std.fmt.bufPrint(buffer, "{d}.{d}.{d}.{d}", .{ parts[0], parts[1], parts[2], parts[3] }) catch unreachable;
}

pub fn macVersion(buffer: *[24]u8, text: []const u8) []const u8 {
    const parts = versionParts(text);
    return std.fmt.bufPrint(buffer, "{d}.{d}.{d}", .{ @min(parts[0], 9999), @min(parts[1], 99), @min(parts[2], 99) }) catch unreachable;
}

/// Apple's build version requires a positive first number; the release version
/// and ZigameGameVersion still identify a zero-major development release.
pub fn macBuildVersion(buffer: *[24]u8, text: []const u8) []const u8 {
    const parts = versionParts(text);
    return std.fmt.bufPrint(buffer, "{d}.{d}.{d}", .{ @max(1, @min(parts[0], 9999)), @min(parts[1], 99), @min(parts[2], 99) }) catch unreachable;
}

pub fn xml(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    for (text) |byte| switch (byte) {
        '&' => try out.writer.writeAll("&amp;"),
        '<' => try out.writer.writeAll("&lt;"),
        '>' => try out.writer.writeAll("&gt;"),
        '"' => try out.writer.writeAll("&quot;"),
        '\'' => try out.writer.writeAll("&apos;"),
        else => try out.writer.writeByte(byte),
    };
    return out.toOwnedSlice();
}

/// Inno section values use doubled opening braces for literal constants.
pub fn innoText(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    for (text) |byte| {
        if (byte < 32 or byte == 127) return error.InvalidMetadataText;
        if (byte == '{') try out.writer.writeByte('{');
        try out.writer.writeByte(byte);
    }
    return out.toOwnedSlice();
}
