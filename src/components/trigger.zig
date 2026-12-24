//! **Trigger** — a volume that notices things.
//!
//! An axis-aligned box around the entity: whatever is inside it emits `enter`
//! once, `stay` every frame after that, and `exit` when it leaves. A `Reactions`
//! row turns any of those into "load the next scene", "add to a variable" or
//! "play a sound", and a script can subscribe to the same three events.
//!
//! **What counts as inside** is deliberately simple and deliberately written
//! down: an entity is inside when its `Transform.position` is inside the box.
//! No physics, no shapes, no rotation — which means a trigger works in a scene
//! with no `RigidBody` anywhere (the top-down template has none), costs one
//! comparison per candidate, and behaves the same on every machine. Physics
//! sensors are docs/PHYSICS.md's `is_trigger` and stay that way.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const reactions = @import("reactions.zig");
const tag_mod = @import("tag.zig");
const Transform = @import("../math/transform.zig").Transform;

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;

/// Longest tag a trigger filters on.
pub const max_tag_len: usize = 31;
/// How many entities a trigger tracks at once. The eleventh thing to stand in
/// one box is ignored rather than growing the component; a trigger is a door,
/// not a crowd counter.
pub const max_inside: usize = 10;

pub const Trigger = struct {
    /// Half-extents of the box, in metres (so the default is a 1 m cube).
    /// `Transform.scale` does not change it — the same rule `Collider` follows.
    size: math.Vec = .{ 0.5, 0.5, 0.5, 0 },
    /// Where the box sits relative to the entity, in metres.
    offset: math.Vec = .{ 0, 0, 0, 0 },
    /// Only entities with this `Tag` are noticed; empty notices everything.
    filter_tag: [max_tag_len + 1]u8 = @splat(0),
    filter_tag_len: u8 = 0,
    /// Off makes the trigger blind (everything inside leaves first).
    enabled: bool = true,
    /// On fires `enter` only the first time, ever: a one-shot door.
    once: bool = false,
    /// What happens on enter, exit or stay.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    /// Runtime only (never serialised): who is inside right now.
    inside: [max_inside]Entity = @splat(0),
    inside_count: u8 = 0,
    /// Runtime only: a `once` trigger has already fired.
    spent: bool = false,

    /// The tag this trigger filters on ("" = anything).
    pub fn getFilterTag(self: *const Trigger) []const u8 {
        return self.filter_tag[0..self.filter_tag_len];
    }

    /// Whether `entity` is in the tracked set.
    pub fn holds(self: *const Trigger, entity: Entity) bool {
        for (self.inside[0..@min(self.inside_count, max_inside)]) |candidate| {
            if (candidate == entity) return true;
        }
        return false;
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "size", .display_name = "Size", .field_type = .vec3, .speed = 0.1, .tooltip = "Half-extents of the box in metres: 0.5 is a one-metre cube." },
    .{ .name = "offset", .display_name = "Offset", .field_type = .vec3, .speed = 0.1, .tooltip = "Where the box sits relative to the entity, in metres." },
    .{ .name = "filter_tag", .display_name = "Only tag", .field_type = .string, .len_field = "filter_tag_len", .tooltip = "Only entities carrying this Tag are noticed; empty notices everything." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off makes the trigger blind; whatever was inside leaves first." },
    .{ .name = "once", .display_name = "Once", .field_type = .bool, .tooltip = "On fires enter only the first time, ever." },
};

pub const rows = [_]RowsDescriptor{reactions.rows_descriptor};

pub const meta = component_meta.describeWithRows(Trigger, .{
    .name = "Trigger",
    .category = "Behaviour",
    .description = "A box that emits enter, stay and exit for whatever is inside it, and runs its reactions.",
    .also = "zone area sensor touch overlap",
}, &fields, &rows);

/// Update every trigger: emit `enter` for what arrived, `stay` for what is
/// still there, `exit` for what left or died.
pub fn tick(ctx: *reactions.Context, dt: f32) void {
    _ = dt;
    const world = ctx.world;
    for (world.entitiesWith(Trigger)) |entity| {
        var found: [max_inside]Entity = @splat(0);
        var found_count: usize = 0;
        const enabled = blk: {
            const trigger = world.getComponent(entity, Trigger) orelse break :blk false;
            break :blk trigger.enabled;
        };
        if (enabled) {
            const box = boxOf(world, entity) orelse continue;
            const filter = (world.getComponent(entity, Trigger) orelse continue).getFilterTag();
            var iter = world.entityIterator();
            while (iter.next()) |candidate| {
                if (candidate == entity) continue;
                if (found_count == max_inside) break;
                if (filter.len != 0) {
                    const tag = world.getComponent(candidate, tag_mod.Tag) orelse continue;
                    if (!std.mem.eql(u8, tag.slice(), filter)) continue;
                }
                const transform = world.getComponent(candidate, Transform) orelse continue;
                if (!box.holds(transform.position)) continue;
                found[found_count] = candidate;
                found_count += 1;
            }
        }

        // Compare with last frame, then adopt the new set. The events go out
        // in entity order (the iterator's), so two runs agree on the order.
        const trigger = world.getComponentMut(entity, Trigger) orelse continue;
        const previous_count = @min(trigger.inside_count, max_inside);
        var previous: [max_inside]Entity = @splat(0);
        @memcpy(previous[0..previous_count], trigger.inside[0..previous_count]);

        for (previous[0..previous_count]) |candidate| {
            if (containsEntity(found[0..found_count], candidate)) continue;
            ctx.bus.emitAbout(.exit, entity, candidate, 0);
        }
        for (found[0..found_count]) |candidate| {
            if (containsEntity(previous[0..previous_count], candidate)) {
                ctx.bus.emitAbout(.stay, entity, candidate, 0);
                continue;
            }
            if (trigger.once) {
                if (trigger.spent) continue;
                trigger.spent = true;
            }
            ctx.bus.emitAbout(.enter, entity, candidate, 0);
        }
        @memcpy(trigger.inside[0..found_count], found[0..found_count]);
        trigger.inside_count = @intCast(found_count);
    }
}

fn containsEntity(list: []const Entity, entity: Entity) bool {
    for (list) |candidate| {
        if (candidate == entity) return true;
    }
    return false;
}

/// The world-space box of one trigger.
const Box = struct {
    centre: math.Vec,
    half: math.Vec,

    fn holds(self: Box, point: math.Vec) bool {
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

fn boxOf(world: *const World, entity: Entity) ?Box {
    const trigger = world.getComponent(entity, Trigger) orelse return null;
    const transform = world.getComponent(entity, Transform) orelse return null;
    return .{ .centre = transform.position + trigger.offset, .half = trigger.size };
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("trigger_tests.zig");
}
