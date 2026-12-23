//! **Whether an open scene has an edit its file does not**, for whoever is
//! about to replace that file with something else than a save (`upgrade_ops.zig`,
//! take). The two texts say nothing: a save writes a file in zigame's own
//! layout, and with today's names, whoever wrote it before. So what a save
//! would write of the scene as it is open is compared with what it would write
//! of the file, loaded into a world of its own.
const std = @import("std");
const ops_mod = @import("ops.zig");
const scene_ops = @import("scene_ops.zig");
const prefab_mod = @import("../scene/prefab.zig");
const scene_set = @import("../scene/scene_set.zig");
const serialization = @import("../scene/serialization.zig");
const World = @import("../ecs/world.zig").World;

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;

/// Those of `paths` that are open here with such an edit, in `arena`. Asked
/// while the game does not play.
pub fn among(session: *Session, arena: Allocator, paths: []const []const u8) error{OutOfMemory}![]const []const u8 {
    var edited: std.ArrayList([]const u8) = .empty;
    if (scene_ops.savesWholeWorld(session)) {
        const open = session.scene_path orelse return &.{};
        if (has(paths, open) and try differs(session, open, &session.world)) try edited.append(arena, try arena.dupe(u8, open));
        return edited.items;
    }
    for (session.scene_set.scenes[0..session.scene_set.count]) |*scene| {
        const path = scene.getPath();
        if (!has(paths, path)) continue;
        var own: World = .init(session.allocator);
        defer own.deinit();
        _ = try scene_set.extract(session.allocator, &session.scene_set, &session.world, &session.registry, scene.serial, &own);
        if (try differs(session, path, &own)) try edited.append(arena, try arena.dupe(u8, path));
    }
    return edited.items;
}

/// Whether a save of `world` says something else than the file at `path` does.
fn differs(session: *Session, path: []const u8, world: *const World) error{OutOfMemory}!bool {
    const bytes = session.project.readFile(session.allocator, path, serialization.max_scene_bytes) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else false;
    defer session.allocator.free(bytes);
    // Changed on the disk a moment ago and not read here yet: the file is the
    // newer of the two.
    if (session.scene_files.changedSince(path, bytes)) return false;
    var file: World = .init(session.allocator);
    defer file.deinit();
    var diag: serialization.Diag = .{};
    // One that does not load is not what is open here.
    prefab_mod.loadText(&session.prefabs, &file, bytes, &diag, null) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else false;
    const now = try written(session, world);
    defer session.allocator.free(now);
    const then = try written(session, &file);
    defer session.allocator.free(then);
    return !std.mem.eql(u8, now, then);
}

fn written(session: *Session, world: *const World) error{OutOfMemory}![]u8 {
    var notes: prefab_mod.Notes = .init(session.allocator);
    defer notes.deinit();
    return prefab_mod.writeDocument(session.allocator, &session.prefabs, world, &notes);
}

fn has(paths: []const []const u8, wanted: []const u8) bool {
    for (paths) |path| if (scene_set.samePath(path, wanted)) return true;
    return false;
}
