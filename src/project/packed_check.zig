//! **`zigame check`'s line for a packed model in the project** (docs/ASSETS.md →
//! "Compressed models"): one put there by hand, which no import door has
//! rewritten. It says what the file holds and the command that converts it.
const std = @import("std");
const at_import = @import("../assets/compressed/at_import.zig");
const asset_path = @import("../assets/asset_path.zig");
const blocking_io = @import("../util/blocking_io.zig");
const folder_walk = @import("../util/folder_walk.zig");
const Project = @import("project.zig").Project;

const Allocator = std.mem.Allocator;

/// Add a warning for each model under `assets/` the engine can't read whole.
pub fn checkProject(allocator: Allocator, project: *const Project, collector: anytype) error{OutOfMemory}!void {
    const io = blocking_io.io();
    const root = project.resolve(allocator, asset_path.assets_dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PathEscapesProject => unreachable, // A constant name inside the root.
    };
    defer allocator.free(root);
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var walker = dir.walk(allocator) catch return error.OutOfMemory;
    defer folder_walk.end(&walker, io);
    var found: std.ArrayList([]u8) = .empty;
    defer {
        for (found.items) |path| allocator.free(path);
        found.deinit(allocator);
    }
    while (walker.next(io) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    }) |entry| {
        if (entry.kind != .file) continue;
        const extension = std.fs.path.extension(entry.path);
        if (!std.ascii.eqlIgnoreCase(extension, ".glb") and !std.ascii.eqlIgnoreCase(extension, ".gltf")) continue;
        const path = try allocator.dupe(u8, entry.path);
        errdefer allocator.free(path);
        if (std.fs.path.sep == '\\') std.mem.replaceScalar(u8, path, '\\', '/');
        try found.append(allocator, path);
    }
    // A folder is read in any order; the report has one.
    std.mem.sort([]u8, found.items, {}, earlier);
    for (found.items) |path| {
        const absolute = try std.fs.path.join(allocator, &.{ root, path });
        defer allocator.free(absolute);
        const held = try at_import.lookAt(allocator, io, absolute);
        if (!held.any()) continue;
        const named = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ asset_path.assets_dir, path });
        defer allocator.free(named);
        const quote = if (std.mem.indexOfScalar(u8, named, ' ') != null) "\"" else "";
        try collector.add(.warn, named, null, "it holds {f}, which a game doesn't read; `zigame asset <dir> add {s}{s}{s}` converts it where it is", .{ held, quote, named, quote });
    }
}

fn earlier(_: void, one: []u8, other: []u8) bool {
    return std.mem.lessThan(u8, one, other);
}

test {
    _ = @import("packed_check_tests.zig");
}
