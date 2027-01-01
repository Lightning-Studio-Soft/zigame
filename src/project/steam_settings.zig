//! An optional desktop runtime. The trust scan and the player must agree
//! about which library a project names, including on a malformed setting.
const std = @import("std");
const builtin = @import("builtin");
const asset_path = @import("../assets/asset_path.zig");

/// Only desktop players can load Steam. The browser always answers offline.
pub const enabled = switch (builtin.os.tag) {
    .windows, .macos, .linux => @import("native_build").steam,
    else => false,
};

/// The game may choose a directory, never an arbitrary library name.
pub const file_name = switch (builtin.os.tag) {
    .windows => if (@sizeOf(usize) == 8) "steam_api64.dll" else "steam_api.dll",
    .macos => "libsteam_api.dylib",
    else => "libsteam_api.so",
};

/// A null path means beside the executable. Otherwise it is project-relative.
pub const Settings = struct { app_id: u32, path: ?[]const u8 };

/// Read the optional section without making a bad value prevent offline play.
/// The path belongs to the caller's arena.
pub fn settings(arena: std.mem.Allocator, manifest: std.json.Value) !?Settings {
    if (manifest != .object) return error.InvalidSettings;
    const section = manifest.object.get("steam") orelse return null;
    if (section != .object) return error.InvalidSettings;
    const number = section.object.get("app_id") orelse return error.InvalidSettings;
    if (number != .integer or number.integer <= 0 or number.integer > std.math.maxInt(u32)) return error.InvalidSettings;
    const path = if (section.object.get("directory")) |dir| path: {
        if (dir != .string or dir.string.len == 0 or asset_path.escapesProject(dir.string) or
            std.mem.indexOfAny(u8, dir.string, ":\\") != null or dir.string.len > 1024) return error.InvalidDirectory;
        break :path try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir.string, file_name });
    } else null;
    return .{ .app_id = @intCast(number.integer), .path = path };
}

/// Read the same manifest text the project has already accepted.
pub fn read(arena: std.mem.Allocator, bytes: []const u8) !?Settings {
    const today = try @import("manifest.zig").today(arena, bytes);
    return settings(arena, try std.json.parseFromSliceLeaky(std.json.Value, arena, today, .{}));
}
