//! Whom a film, a conversation or a fall has in this tick, so that their agents do
//! not go their own way meanwhile (docs/STORY.md, docs/PHYSICS.md). Every tick
//! `ops/story_ops.zig` says who, and `ops/nav_ops.zig` who fell.
const std = @import("std");
const Entity = @import("../ecs/world.zig").Entity;

pub const Engaged = struct {
    /// A film puts them where they are: they take up afterwards what they were about.
    moved: []const Entity = &.{},
    /// Their body lies there, or gets up. So do they, from the ground.
    fallen: []const Entity = &.{},
    /// They speak: they stand where they are, and have their way for later.
    speaking: []const Entity = &.{},

    pub fn moves(self: *const Engaged, entity: Entity) bool {
        return std.mem.indexOfScalar(Entity, self.moved, entity) != null or self.fells(entity);
    }

    pub fn fells(self: *const Engaged, entity: Entity) bool {
        return std.mem.indexOfScalar(Entity, self.fallen, entity) != null;
    }

    pub fn halts(self: *const Engaged, entity: Entity) bool {
        return std.mem.indexOfScalar(Entity, self.speaking, entity) != null;
    }
};
