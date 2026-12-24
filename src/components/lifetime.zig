//! **Lifetime** — this entity has this many seconds to live.
//!
//! The other half of a spawner: a bullet, a spark, a pickup that expires. When
//! the time is up it emits `death` about itself, its reactions run, and only
//! then is it destroyed — so a `death` row can still read the entity, add to a
//! variable, or spawn the sound of it going.
//!
//! `elapsed` is runtime state and never reaches the scene file (see `Timer`).
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const world_mod = @import("../ecs/world.zig");
const reactions = @import("reactions.zig");
const event_bus = @import("event_bus.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const World = world_mod.World;

pub const Lifetime = struct {
    /// How long the entity lives, in seconds.
    seconds: f32 = 1,
    /// Off leaves the entity alive when the time is up (the `death` event and
    /// the reactions still run), for something that should fade rather than go.
    destroy_on_end: bool = true,
    /// What happens as it dies.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    /// Runtime only (never serialised): seconds lived.
    elapsed: f32 = 0,
    /// Runtime only: the time is up, the `death` event is out, and `reap` will
    /// destroy it once every reaction has run.
    expired: bool = false,
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "seconds", .display_name = "Seconds", .field_type = .float, .min = 0.01, .max = 3600, .speed = 0.1, .tooltip = "How long this entity lives before it dies." },
    .{ .name = "destroy_on_end", .display_name = "Destroy", .field_type = .bool, .tooltip = "On destroys the entity when the time is up; off only runs the death reactions." },
};

pub const rows = [_]RowsDescriptor{reactions.rows_descriptor};

pub const meta = component_meta.describeWithRows(Lifetime, .{
    .name = "Lifetime",
    .category = "Behaviour",
    .description = "Destroys the entity after a number of seconds, running its death reactions first.",
    .also = "remove delete despawn",
}, &fields, &rows);

/// Age every lifetime; the ones that ran out emit `death` about themselves.
pub fn tick(ctx: *reactions.Context, dt: f32) void {
    if (dt <= 0) return;
    for (ctx.world.entitiesWith(Lifetime)) |entity| {
        const lifetime = ctx.world.getComponentMut(entity, Lifetime) orelse continue;
        if (lifetime.expired) continue;
        lifetime.elapsed += dt;
        if (lifetime.elapsed < lifetime.seconds) continue;
        lifetime.expired = true;
        ctx.bus.emitAbout(.death, entity, event_bus.null_entity, lifetime.elapsed);
    }
}

/// Destroy what died, **after** the reactions have run (`behaviours.tick`).
pub fn reap(world: *World) void {
    var doomed: [64]world_mod.Entity = undefined;
    var count: usize = 0;
    for (world.entitiesWith(Lifetime)) |entity| {
        const lifetime = world.getComponent(entity, Lifetime) orelse continue;
        if (!lifetime.expired or !lifetime.destroy_on_end) continue;
        if (count == doomed.len) break;
        doomed[count] = entity;
        count += 1;
    }
    for (doomed[0..count]) |entity| world.destroyEntity(entity);
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("lifetime_tests.zig");
}
