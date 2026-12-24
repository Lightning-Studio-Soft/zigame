//! **A file an import makes out of another one** (docs/ASSETS.md → "A file an
//! import converts"): the one way a converted file gets into a project, whatever
//! made it. The caller has the bytes the engine reads; this puts them in
//! `assets/<kind>/` under the original's name, and writes in the sidecar what
//! they were made from. The same original imported again **replaces** what it
//! made the last time, in place: the scenes that use it, its size and its other
//! import settings stay.
//!
//! The sidecar holds the original's file name (`source`) and a hash of its whole
//! path (`source_id`), never the path: a project is shared, a home folder isn't.
const std = @import("std");
const asset_path = @import("asset_path.zig");
const import_mod = @import("import.zig");
const import_settings = @import("import_settings.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.assets);
const folder_walk = @import("../util/folder_walk.zig");

pub const Request = struct {
    /// The original, where it was read from.
    source_path: []const u8,
    kind: import_mod.Kind = .model,
    /// What the engine reads, and the extension that says so.
    bytes: []const u8,
    extension: []const u8 = ".glb",
};

pub const Outcome = enum {
    /// A new file, with a sidecar that names its original.
    new,
    /// The project already had these bytes; nothing was written.
    same,
    /// The original had changed: the file it made before now holds `bytes`.
    replaced,
};

pub const Placed = struct {
    /// Project-relative; the caller frees it.
    path: []u8,
    outcome: Outcome,
};

/// Put `request.bytes` in the project.
pub fn place(allocator: Allocator, project: *const project_mod.Project, request: Request) import_mod.PlaceError!Placed {
    const id = try idOf(allocator, request.source_path);
    if (try findMade(allocator, project, id, request.extension)) |path| {
        errdefer allocator.free(path);
        if (try holds(allocator, project, path, request.bytes)) return .{ .path = path, .outcome = .same };
        project.writeFile(path, request.bytes) catch |err| return placeError(err);
        return .{ .path = path, .outcome = .replaced };
    }

    const original = baseName(request.source_path);
    const wanted = try std.fmt.allocPrint(allocator, "{s}{s}", .{ original[0 .. original.len - std.fs.path.extension(original).len], request.extension });
    defer allocator.free(wanted);
    const placement = try import_mod.place(allocator, project, request.kind, wanted, request.bytes);
    if (placement.deduplicated) return .{ .path = placement.path, .outcome = .same };
    var settings = import_settings.read(allocator, project, placement.path);
    settings.source = .of(original);
    settings.source_id = id;
    import_settings.write(allocator, project, placement.path, settings) catch |err| {
        // The file is in and works; only a re-import will not find it.
        log.warn("{s}: import settings not written ({s})", .{ placement.path, @errorName(err) });
    };
    return .{ .path = placement.path, .outcome = .new };
}

/// What stands for the original's whole path: never 0, which is "none".
pub fn idOf(allocator: Allocator, source_path: []const u8) error{OutOfMemory}!u64 {
    const absolute: ?[:0]const u8 = std.Io.Dir.cwd().realPathFileAlloc(blocking_io.io(), source_path, allocator) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    defer if (absolute) |path| allocator.free(path);
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(if (absolute) |path| path else source_path, &digest, .{});
    return @max(1, std.mem.readInt(u64, digest[0..8], .little));
}

/// The file under `assets/` whose sidecar says it was made from `id`, wherever
/// in the project it has been moved since; null for none. The caller frees it.
pub fn findMade(allocator: Allocator, project: *const project_mod.Project, id: u64, extension: []const u8) error{OutOfMemory}!?[]u8 {
    const io = blocking_io.io();
    const root = project.resolve(allocator, asset_path.assets_dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A constant relative name never leaves the root.
        error.PathEscapesProject => unreachable,
    };
    defer allocator.free(root);
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var walker = dir.walk(allocator) catch return error.OutOfMemory;
    defer folder_walk.end(&walker, io);
    while (walker.next(io) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    }) |entry| {
        if (entry.kind != .file) continue;
        const asset = import_settings.assetOfSidecar(entry.path) orelse continue;
        if (!std.ascii.endsWithIgnoreCase(asset, extension)) continue;
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ asset_path.assets_dir, asset });
        for (path) |*byte| {
            if (byte.* == '\\') byte.* = '/';
        }
        if (import_settings.read(allocator, project, path).source_id == id and project.exists(path)) return path;
        allocator.free(path);
    }
    return null;
}

fn holds(allocator: Allocator, project: *const project_mod.Project, path: []const u8, bytes: []const u8) error{OutOfMemory}!bool {
    const have = project.readFile(allocator, path, import_mod.max_asset_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer allocator.free(have);
    return std.mem.eql(u8, have, bytes);
}

/// A write that failed, as an import says it.
pub fn placeError(err: anyerror) import_mod.PlaceError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.ReadOnlyProject => error.ReadOnlyProject,
        else => error.WriteFailed,
    };
}

/// The last part of a path written on any machine.
fn baseName(path: []const u8) []const u8 {
    const cut = std.mem.lastIndexOfAny(u8, path, "/\\") orelse return path;
    return path[cut + 1 ..];
}

test {
    _ = @import("converted_import_tests.zig");
}
