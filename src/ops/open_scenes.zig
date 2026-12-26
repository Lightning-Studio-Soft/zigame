//! **The open scenes as they are open** (docs/STORY.md → "Checking"). Somebody puts a guard
//! into the scene, writes what the guard says and asks `check` before anything is saved: so
//! what a scene plays is asked of the world that is open, not of its file. Each of several
//! scenes is taken by itself, as a save would write it. While the game plays they are the
//! ones Play began with. The open world is only read.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const scene_set = @import("../scene/scene_set.zig");
const serialization = @import("../scene/serialization.zig");
const Open = @import("../project/story_check.zig").Open;
const packed_files = @import("../project/packed_files.zig");
const validate = @import("../project/validate.zig");

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const World = scene_set.World;
const Oom = error{OutOfMemory};

/// `validate.validateProject` for the project of `session`, with its open scenes.
pub fn check(allocator: Allocator, session: *const Session) Oom![]api.Diagnostic {
    var scenes: OpenScenes = .{ .allocator = allocator };
    defer scenes.deinit();
    try scenes.read(session);
    // One that draws frames stands still meanwhile.
    const patience: ?packed_files.Patience = if (session.history_start.host_steps) packed_files.Patience.of_editor else null;
    return validate.validateOpen(allocator, &session.project, &session.registry, scenes.list[0..scenes.count], patience);
}

const OpenScenes = struct {
    allocator: Allocator,
    list: [scene_set.max_loaded]Open = undefined,
    count: usize = 0,
    /// The copies `list` points at: all scenes in one world, then each by itself.
    copies: [scene_set.max_loaded + 1]World = undefined,
    copy_count: usize = 0,

    fn deinit(self: *OpenScenes) void {
        for (self.copies[0..self.copy_count]) |*world| world.deinit();
    }

    fn read(self: *OpenScenes, session: *const Session) Oom!void {
        const began: ?[]const u8 = if (session.play_state == .stopped) null else session.snapshot;
        const kept: ?*const scene_set.Snapshot = if (began == null) null else if (session.scene_set_snapshot) |*held| held else null;
        const set = if (kept) |held| &held.set else &session.scene_set;
        const path = (if (began == null) session.scene_path else session.snapshot_scene_path) orelse return;
        const is_alone = set.count == 0 or set.baseIsIdentity();
        if (is_alone and began == null) return self.add(path, &session.world);

        const text = began orelse try serialization.worldToJson(self.allocator, &session.world, &session.registry);
        defer if (began == null) self.allocator.free(text);
        const all = self.copy();
        var diag: serialization.Diag = .{};
        serialization.worldFromJsonDiag(self.allocator, all, &session.registry, text, &diag) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory;
        if (is_alone) return self.add(path, all);

        // Whose everybody is goes beside the text (`scene_set.Snapshot`).
        if (kept) |held| {
            var again: scene_set.SceneSet = .{};
            try scene_set.restore(held, &again, all);
        } else for (session.world.entitiesWith(scene_set.SceneMember)) |entity| {
            const member = session.world.getComponent(entity, scene_set.SceneMember) orelse continue;
            all.setComponent(entity, scene_set.SceneMember, member.*) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        }
        for (set.slice()) |*loaded| {
            const part = self.copy();
            _ = try scene_set.extract(self.allocator, set, all, &session.registry, loaded.serial, part);
            self.add(loaded.getPath(), part);
        }
    }

    fn copy(self: *OpenScenes) *World {
        const world = &self.copies[self.copy_count];
        world.* = World.init(self.allocator);
        self.copy_count += 1;
        return world;
    }

    fn add(self: *OpenScenes, path: []const u8, world: *const World) void {
        self.list[self.count] = .{ .rel = path, .world = world };
        self.count += 1;
    }
};

test {
    _ = @import("open_scenes_tests.zig");
}
