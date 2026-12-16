//! **SubScenes** — the levels a persistent scene opens with (docs/PROJECT_FORMAT.md -> "Several scenes at once").
//!
//! The start scene holds what lasts the whole game — the player, the camera,
//! the `Screens` list and the `Variables` — and lists, here, the scenes loaded
//! UNDER it, additively, every time it is loaded as the base: by the game at
//! launch, by the editor when a person opens it, by a play test's `t.load`, by
//! a Retry that reloads it. So what a person edits is what the game starts
//! with, and a level is its own file with its own ids.
//!
//! ```json
//! "SubScenes": { "scenes": [ { "path": "scenes/level1.json" } ] }
//! ```
//!
//! Only the BASE scene's list is read (the lowest-id one, like `Screens` and
//! `Variables`); a level's own `SubScenes` is ignored while it is loaded under
//! another scene, so a list can never recurse. Moving on to the next level is
//! a `SceneLoader` in `swap` mode or a `load_scene` row with `swap`: the level
//! goes, the persistent scene stays.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;

/// Longest path a row names (`scenes/level1.json`) — the room a `Screens` row
/// has.
pub const max_path_len: usize = 63;
/// How many scenes one base may list: the base and seven more is every scene
/// a session can hold at once.
pub const capacity: usize = 7;
/// The name of the row table, for the generic row machinery.
pub const table_name = "scenes";

/// One scene loaded under the base.
pub const Row = struct {
    /// The scene file, project-relative.
    path: [max_path_len + 1]u8 = @splat(0),
    path_len: u8 = 0,

    pub fn getPath(self: *const Row) []const u8 {
        return self.path[0..self.path_len];
    }

    pub fn setPath(self: *Row, text: []const u8) void {
        const room = @min(text.len, max_path_len);
        @memcpy(self.path[0..room], text[0..room]);
        self.path[room] = 0;
        self.path_len = @intCast(room);
    }
};

pub const SubScenes = struct {
    /// The scenes loaded under this one, in load order.
    scenes: [capacity]Row = @splat(.{}),
    scene_count: u8 = 0,

    pub fn rows(self: *const SubScenes) []const Row {
        return self.scenes[0..@min(self.scene_count, capacity)];
    }
};

const row_fields = [_]FieldDescriptor{
    .{ .name = "path", .display_name = "Scene", .field_type = .string, .len_field = "path_len", .tooltip = "A scene file to load under this one, project-relative: scenes/level1.json." },
};

pub const rows_descriptor = RowsDescriptor{
    .name = table_name,
    .display_name = "Scenes",
    .row_name = "Scene",
    .count_field = "scene_count",
    .fields = &row_fields,
    .tooltip = "The scenes loaded under this one, additively, whenever it is opened: the levels under a persistent scene.",
};

pub const fields = [_]FieldDescriptor{};

pub const table = [_]RowsDescriptor{rows_descriptor};

pub const meta = component_meta.describeWithRows(SubScenes, .{
    .name = "SubScenes",
    .category = "Scene",
    .description = "The scenes loaded under this one whenever it is opened: the levels under a persistent scene that holds the player and the UI. One per scene, like Screens.",
}, &fields, &table);

/// The scene's list, or null. Lowest entity id wins — in a world holding
/// several scenes that is the base's, because the base keeps its file ids and
/// every scene loaded under it is numbered above them.
pub fn find(world: *const World) ?*const SubScenes {
    var found: ?Entity = null;
    for (world.entitiesWith(SubScenes)) |entity| {
        if (found == null or entity < found.?) found = entity;
    }
    const entity = found orelse return null;
    return world.getComponent(entity, SubScenes);
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("sub_scenes_tests.zig");
}
