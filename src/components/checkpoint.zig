//! **Checkpoint** — where you come back to.
//!
//! A box (`volume.zig`'s) that, when something carrying a `Respawn` walks into
//! it, writes its own position into that entity's `Respawn.point`. That is the
//! whole component: the flag remembers nothing, the player remembers where the
//! flag was — which is what makes a save file that keeps your progress one
//! field rather than a system.
//!
//! It emits `enter` about itself, so "play a chime and light the flag up" is two
//! reaction rows.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const reactions = @import("reactions.zig");
const volume = @import("volume.zig");
const respawn_mod = @import("respawn.zig");
const Transform = @import("../math/transform.zig").Transform;

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;

/// Longest tag a checkpoint filters on.
pub const max_tag_len: usize = 31;
/// How many things one checkpoint notices at once.
pub const max_inside: usize = 4;

pub const Checkpoint = struct {
    /// Half-extents of the box, in metres.
    size: math.Vec = .{ 0.5, 1, 0.5, 0 },
    /// Where the box sits relative to the entity, in metres.
    offset: math.Vec = .{ 0, 0, 0, 0 },
    /// Where the entity is put back, relative to this one, in metres.
    respawn_offset: math.Vec = .{ 0, 0, 0, 0 },
    /// Only entities carrying this `Tag` set their point here.
    filter_tag: [max_tag_len + 1]u8 = component_meta.fixedString(max_tag_len + 1, "player"),
    filter_tag_len: u8 = 6,
    /// Off makes it an ornament.
    enabled: bool = true,
    /// What happens on `enter`.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    /// Runtime only (never serialised): who is standing in it.
    inside: [max_inside]Entity = @splat(sparse_set.null_entity),
    inside_count: u8 = 0,

    /// The tag this filters on ("" = anything with a Respawn).
    pub fn getFilterTag(self: *const Checkpoint) []const u8 {
        return self.filter_tag[0..self.filter_tag_len];
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "size", .display_name = "Size", .field_type = .vec3, .speed = 0.05, .tooltip = "Half-extents of the box in metres." },
    .{ .name = "offset", .display_name = "Offset", .field_type = .vec3, .speed = 0.05, .tooltip = "Where the box sits relative to the entity, in metres." },
    .{ .name = "respawn_offset", .display_name = "Respawn Offset", .field_type = .vec3, .speed = 0.05, .tooltip = "Where the entity is put back, relative to this one, in metres." },
    .{ .name = "filter_tag", .display_name = "Only tag", .field_type = .string, .len_field = "filter_tag_len", .tooltip = "Only entities carrying this Tag set their respawn point here." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off makes it an ornament." },
};

pub const rows = [_]RowsDescriptor{reactions.rows_descriptor};

pub const meta = component_meta.describeWithRows(Checkpoint, .{
    .name = "Checkpoint",
    .category = "Behaviour",
    .description = "Sets the respawn point of whatever walks into it, and emits enter.",
    .also = "save point",
}, &fields, &rows);

/// Notice arrivals and hand each one its new respawn point.
pub fn tick(ctx: *reactions.Context, dt: f32) void {
    _ = dt;
    for (ctx.world.entitiesWith(Checkpoint)) |entity| {
        const settings = (ctx.world.getComponent(entity, Checkpoint) orelse continue).*;
        var found: [max_inside]Entity = @splat(sparse_set.null_entity);
        var count: usize = 0;
        if (settings.enabled) {
            const box = volume.boxOf(ctx.world, entity, settings.offset, settings.size) orelse continue;
            count = volume.gather(ctx.world, box, settings.getFilterTag(), entity, &found);
        }

        const here = (ctx.world.getComponent(entity, Transform) orelse continue).position;
        const point = here + settings.respawn_offset;
        const previous_count = @min(settings.inside_count, max_inside);
        for (found[0..count]) |candidate| {
            if (volume.contains(settings.inside[0..previous_count], candidate)) continue;
            const respawn = ctx.world.getComponentMut(candidate, respawn_mod.Respawn) orelse continue;
            respawn.point = .{ point[0], point[1], point[2], 0 };
            respawn.has_point = true;
            ctx.bus.emitAbout(.enter, entity, candidate, 0);
        }
        const checkpoint = ctx.world.getComponentMut(entity, Checkpoint) orelse continue;
        @memcpy(checkpoint.inside[0..count], found[0..count]);
        checkpoint.inside_count = @intCast(count);
    }
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("checkpoint_tests.zig");
}
