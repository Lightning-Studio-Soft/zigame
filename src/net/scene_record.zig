//! **A scene as the host's game came to it** (docs/NETWORKING.md → "The next
//! level"): what whoever loads the same scene has without being told. The host
//! keeps one of the scene the match began in, which every joiner loads, and one
//! of the scene it is in now.
const std = @import("std");
const components = @import("../components/mod.zig");
const description = @import("description.zig");
const ops_mod = @import("../ops/ops.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const world_mod = @import("../ecs/world.zig");

const Allocator = std.mem.Allocator;
const Entity = sparse_set.Entity;
const EntityRef = @import("../ecs/entity_ref.zig").EntityRef;
const Session = ops_mod.Session;
const World = world_mod.World;

pub const SceneRecord = struct {
    /// Which scene it is (`keyOf`).
    key: u64 = 0,
    /// The world's `write_revision` then: what is no younger came with the
    /// scene, on one id for everyone who loads it.
    began: u64 = 0,
    /// Its `Replicated` things that are in the match still, and their births.
    here: std.AutoHashMapUnmanaged(Entity, u64) = .empty,
    /// Those that are gone: who loads the scene later is told that they are,
    /// before anything that appeared, so an id the world handed out again
    /// arrives as the new entity.
    gone: std.AutoHashMapUnmanaged(Entity, void) = .empty,
    /// The parts each of them came with, of those that have any.
    parts: std.AutoHashMapUnmanaged(Entity, []const EntityRef) = .empty,

    /// The scene in `session` as it is now: loaded, and no tick run in it.
    pub fn of(allocator: Allocator, session: *Session) error{OutOfMemory}!SceneRecord {
        const world = &session.world;
        var self = SceneRecord{ .key = keyOf(session), .began = world.write_revision };
        errdefer self.deinit(allocator);
        for (world.entitiesWith(components.Replicated)) |entity| {
            try self.here.put(allocator, entity, world.entity_table.birth(entity));
            const parts = try description.allParts(allocator, world, entity);
            if (parts.len == 0) continue;
            errdefer allocator.free(parts);
            try self.parts.put(allocator, entity, parts);
        }
        return self;
    }

    pub fn deinit(self: *SceneRecord, allocator: Allocator) void {
        self.here.deinit(allocator);
        self.gone.deinit(allocator);
        var lists = self.parts.valueIterator();
        while (lists.next()) |list| allocator.free(list.*);
        self.parts.deinit(allocator);
        self.* = undefined;
    }

    pub fn partsOf(self: *const SceneRecord, entity: Entity) []const EntityRef {
        return self.parts.get(entity) orelse &.{};
    }

    /// The thing born `birth` on `entity` is not there any more. It may be none
    /// of the scene's.
    pub fn lose(self: *SceneRecord, allocator: Allocator, entity: Entity, birth: u64) error{OutOfMemory}!void {
        const born = self.here.get(entity) orelse return;
        if (born != birth) return;
        try self.gone.put(allocator, entity, {});
        _ = self.here.remove(entity);
    }

    /// Whatever of it `world` has not any more is gone.
    pub fn review(self: *SceneRecord, allocator: Allocator, world: *const World) error{OutOfMemory}!void {
        var lost: std.ArrayList(Entity) = .empty;
        defer lost.deinit(allocator);
        var all = self.here.iterator();
        while (all.next()) |entry| {
            const entity = entry.key_ptr.*;
            const same = world.isAlive(entity) and world.entity_table.birth(entity) == entry.value_ptr.*;
            if (!same or world.getComponent(entity, components.Replicated) == null) try lost.append(allocator, entity);
        }
        for (lost.items) |entity| try self.lose(allocator, entity, self.here.get(entity).?);
    }
};

/// What two machines call the scene they are in, by its path; 0 is none.
pub fn keyOf(session: *const Session) u64 {
    return if (session.scene_path) |path| keyOfPath(path) else 0;
}

/// Its slashes may lean either way: a path from a Windows command line is the
/// one a script on another machine names.
pub fn keyOfPath(path: []const u8) u64 {
    var hasher = std.hash.Wyhash.init(0);
    for (path) |byte| hasher.update(&.{if (byte == '\\') '/' else byte});
    return hasher.final() | 1;
}

/// Which world this is: a scene that replaces the others makes a new one.
pub fn epochOf(world: *const World) u64 {
    return world.write_revision >> world_mod.world_epoch_shift;
}
