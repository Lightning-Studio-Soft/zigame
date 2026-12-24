//! **An entity that is still the same one later**: its id with its birth.
//!
//! The world hands a freed id out again at once, so an id that waits (for an
//! answer from the host, for the picture to get there, for the next frame) may
//! be somebody else's by the time it is used: the flag that stands where a
//! spark burnt out. **Whatever keeps an id past the tick it read it in keeps
//! one of these**, and asks `get` before it touches the entity.
const std = @import("std");
const sparse_set = @import("sparse_set.zig");
const World = @import("world.zig").World;

const Entity = sparse_set.Entity;

/// An id and the revision its entity was born at (`World.bornAfter`).
pub const EntityRef = struct {
    entity: Entity,
    born: u64,

    /// Nobody.
    pub const none = EntityRef{ .entity = sparse_set.null_entity, .born = 0 };

    /// The one that has `entity`'s id now.
    pub fn of(world: *const World, entity: Entity) EntityRef {
        return .{ .entity = entity, .born = world.entity_table.birth(entity) };
    }

    /// Its id while it is there; null once it is gone, whoever has the id.
    pub fn get(self: EntityRef, world: *const World) ?Entity {
        return if (self.isAlive(world)) self.entity else null;
    }

    pub fn isAlive(self: EntityRef, world: *const World) bool {
        return world.isAlive(self.entity) and world.entity_table.birth(self.entity) == self.born;
    }

    pub fn eql(self: EntityRef, other: EntityRef) bool {
        return self.entity == other.entity and self.born == other.born;
    }
};

test "an entity is itself until it goes, and the next one on its id is another" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const old = EntityRef.of(&world, try world.createEntity());
    try std.testing.expectEqual(@as(?Entity, old.entity), old.get(&world));
    world.destroyEntity(old.entity);
    try std.testing.expectEqual(@as(?Entity, null), old.get(&world));
    const new = EntityRef.of(&world, try world.createEntity());
    try std.testing.expectEqual(old.entity, new.entity);
    try std.testing.expect(!old.isAlive(&world) and new.isAlive(&world) and !old.eql(new));
}
