//! Whom a film or a conversation has in this tick, so that their agents do not go
//! their own way meanwhile (docs/STORY.md). `ops/story_ops.zig` says who, every tick.
const std = @import("std");
const Entity = @import("../ecs/world.zig").Entity;

pub const Engaged = struct {
    /// A film puts them where they are: as if their agents were switched off.
    moved: []const Entity = &.{},
    /// They speak: they stand where they are, and have their way for later.
    speaking: []const Entity = &.{},

    pub fn moves(self: *const Engaged, entity: Entity) bool {
        return std.mem.indexOfScalar(Entity, self.moved, entity) != null;
    }

    pub fn halts(self: *const Engaged, entity: Entity) bool {
        return std.mem.indexOfScalar(Entity, self.speaking, entity) != null;
    }
};
