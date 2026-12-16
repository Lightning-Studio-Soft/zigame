//! **The box every behaviour notices things with.**
//!
//! `Trigger`, `Hitbox`, `Checkpoint`, `Switch` and `SceneLoader` all ask the
//! same question — "what is standing in this box right now" — and they all
//! answer it the same deliberately simple way: an axis-aligned box around the
//! entity's `Transform.position` plus an offset, and an entity is inside when
//! its own `Transform.position` is inside the box.
//!
//! No physics, no shapes, no rotation. That means a behaviour works in a scene
//! with no `RigidBody` anywhere (the top-down template has none), costs one
//! comparison per candidate, and behaves the same on every machine. Physics
//! sensors are docs/PHYSICS.md's business and stay there.
//!
//! Written once here so the five components cannot drift apart, and so a change
//! to what "inside" means is a change to one file.
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const tag_mod = @import("tag.zig");
const Transform = @import("../math/transform.zig").Transform;

pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;

/// An axis-aligned box in world metres.
pub const Box = struct {
    centre: math.Vec,
    half: math.Vec,

    /// Whether a point is inside (inclusive on the faces).
    pub fn holds(self: Box, point: math.Vec) bool {
        // Vectors are indexed at comptime only, so the three lanes are compared
        // as arrays (this is the whole of the containment test).
        const where: [4]f32 = point;
        const centre: [4]f32 = self.centre;
        const half: [4]f32 = self.half;
        for (0..3) |lane| {
            if (@abs(where[lane] - centre[lane]) > @abs(half[lane])) return false;
        }
        return true;
    }
};

/// The box `half`-extents around `entity`'s position plus `offset`, or null when
/// the entity has no `Transform`.
pub fn boxOf(world: *const World, entity: Entity, offset: math.Vec, half: math.Vec) ?Box {
    const transform = world.getComponent(entity, Transform) orelse return null;
    return .{ .centre = transform.position + offset, .half = half };
}

/// Whether `entity` carries the `Tag` named by `filter`. An empty filter matches
/// everything, which is what "no filter" means in the drawer.
pub fn matchesTag(world: *const World, entity: Entity, filter: []const u8) bool {
    if (filter.len == 0) return true;
    const tag = world.getComponent(entity, tag_mod.Tag) orelse return false;
    return std.mem.eql(u8, tag.slice(), filter);
}

/// Fill `out` with the entities inside `box` that pass `filter`, skipping
/// `self_entity`, and return how many were found. Walks the world in entity
/// order, so two runs of the same game find them in the same order.
pub fn gather(
    world: *World,
    box: Box,
    filter: []const u8,
    self_entity: Entity,
    out: []Entity,
) usize {
    var count: usize = 0;
    var iter = world.entityIterator();
    while (iter.next()) |candidate| {
        if (count == out.len) break;
        if (candidate == self_entity) continue;
        if (!matchesTag(world, candidate, filter)) continue;
        const transform = world.getComponent(candidate, Transform) orelse continue;
        if (!box.holds(transform.position)) continue;
        out[count] = candidate;
        count += 1;
    }
    return count;
}

/// Whether `list` names `entity`.
pub fn contains(list: []const Entity, entity: Entity) bool {
    for (list) |candidate| {
        if (candidate == entity) return true;
    }
    return false;
}

test "a box holds what is inside it and nothing else" {
    const box = Box{ .centre = math.vec3(1, 0, 0), .half = math.vec3(0.5, 0.5, 0.5) };
    try std.testing.expect(box.holds(math.vec3(1, 0, 0)));
    try std.testing.expect(box.holds(math.vec3(1.5, 0.5, -0.5)));
    try std.testing.expect(!box.holds(math.vec3(1.51, 0, 0)));
    try std.testing.expect(!box.holds(math.vec3(1, 0, 2)));
}
