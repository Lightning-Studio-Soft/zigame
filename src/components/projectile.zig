//! **Projectile** — a thing that flies in a straight line and hurts what it
//! reaches.
//!
//! It carries its own damage rather than borrowing a `Damage` component,
//! because a bullet is the simplest thing in a game and should need one
//! component and four numbers: how fast, which way, how long it lives, how much
//! it takes off. `gravity` bends the line into an arc for a grenade.
//!
//! `direction` is in the entity's **local** space, so a projectile fired from a
//! turret that has turned goes where the turret is pointing; a `Shooter` copies
//! its own rotation onto every bullet it makes, which is all "aim" means here.
//!
//! A hit emits `hit` about the **victim** (the `Health` that was hurt), exactly
//! like a `Hitbox` does, so the same reaction row works whichever hurt it. The
//! projectile's own `reactions` run on that hit too — the `on: hit` rows of a
//! projectile fire when it lands, which is where "explode" goes.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const reactions = @import("reactions.zig");
const event_bus = @import("event_bus.zig");
const volume = @import("volume.zig");
const health_mod = @import("health.zig");
const damage_mod = @import("damage.zig");
const Transform = @import("../math/transform.zig").Transform;

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;

/// Metres per second squared, straight down: the same number the physics
/// engines use, so a grenade arcs the way a crate falls.
pub const gravity_acceleration: f32 = 9.81;

/// How many things one projectile may hit in the frame it lands.
pub const max_hits: usize = 4;

pub const Projectile = struct {
    /// Metres per second along `direction`.
    speed: f32 = 10,
    /// Which way it goes, in the entity's own local space.
    direction: math.Vec = math.vec3_forward,
    /// Seconds before it removes itself, hit or not.
    lifetime: f32 = 3,
    /// How much `Health` a hit takes off.
    damage: f32 = 10,
    /// How close it has to get, in metres.
    radius: f32 = 0.3,
    /// Only entities carrying this `Tag` are hit; empty hits anything with a
    /// `Health`.
    hit_tag: [damage_mod.max_tag_len + 1]u8 = @splat(0),
    hit_tag_len: u8 = 0,
    /// Pull it down as it flies.
    gravity: bool = false,
    /// Remove it when it hits something.
    destroy_on_hit: bool = true,
    /// What happens on `hit`.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    /// Runtime only (never serialised): metres per second in world space.
    velocity: math.Vec = .{ 0, 0, 0, 0 },
    /// Runtime only: whether `velocity` has been worked out yet.
    launched: bool = false,
    /// Runtime only: seconds since it was made.
    age: f32 = 0,
    /// Runtime only: who fired it, so it never shoots itself.
    owner: Entity = sparse_set.null_entity,
    /// Runtime only: it has landed and is waiting to be removed.
    spent: bool = false,
    /// Runtime only: the picture of a shot another machine decides (the own
    /// shot of a player who is not the host): it lands, and hurts nobody.
    pictured: bool = false,

    /// The tag this hits ("" = anything with a Health).
    pub fn getHitTag(self: *const Projectile) []const u8 {
        return self.hit_tag[0..self.hit_tag_len];
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "speed", .display_name = "Speed", .field_type = .float, .min = 0.0, .max = 10000.0, .speed = 0.5, .tooltip = "Metres per second along Direction." },
    .{ .name = "direction", .display_name = "Direction", .field_type = .vec3, .speed = 0.05, .tooltip = "Which way it goes, in the entity's own local space." },
    .{ .name = "lifetime", .display_name = "Lifetime", .field_type = .float, .min = 0.01, .max = 600.0, .speed = 0.1, .tooltip = "Seconds before it removes itself, hit or not." },
    .{ .name = "damage", .display_name = "Damage", .field_type = .float, .min = 0.0, .max = 1000000.0, .speed = 1.0, .tooltip = "How much Health a hit takes off." },
    .{ .name = "radius", .display_name = "Radius", .field_type = .float, .min = 0.001, .max = 100.0, .speed = 0.01, .tooltip = "How close it has to get, in metres." },
    .{ .name = "hit_tag", .display_name = "Only tag", .field_type = .string, .len_field = "hit_tag_len", .tooltip = "Only entities carrying this Tag are hit; empty hits anything with a Health." },
    .{ .name = "gravity", .display_name = "Gravity", .field_type = .bool, .tooltip = "Pull it down as it flies, so it arcs." },
    .{ .name = "destroy_on_hit", .display_name = "Destroy On Hit", .field_type = .bool, .tooltip = "Remove it when it hits something." },
};

pub const rows = [_]RowsDescriptor{reactions.rows_descriptor};

pub const meta = component_meta.describeWithRows(Projectile, .{
    .name = "Projectile",
    .category = "Behaviour",
    .description = "Flies in a straight line (or an arc) and takes Health off what it reaches.",
    .also = "bullet arrow missile",
}, &fields, &rows);

/// Launch a copy the way a `Shooter` means it: give it the shooter's rotation,
/// remember who fired, and reset the flight.
pub fn launch(world: *World, entity: Entity, owner: Entity) void {
    const projectile = world.getComponentMut(entity, Projectile) orelse return;
    projectile.launched = false;
    projectile.age = 0;
    projectile.spent = false;
    projectile.owner = owner;
}

/// Fly, then look for something to hit.
pub fn tick(ctx: *reactions.Context, dt: f32) void {
    if (dt <= 0) return;
    for (ctx.world.entitiesWith(Projectile)) |entity| {
        const settings = blk: {
            const projectile = ctx.world.getComponentMut(entity, Projectile) orelse continue;
            if (projectile.spent) continue;
            if (!projectile.launched) {
                const transform = ctx.world.getComponent(entity, Transform) orelse continue;
                const local = projectile.direction;
                const aimed = if (math.length3(local)[0] > 1e-6)
                    math.rotate(transform.rotation, math.normalize3(local))
                else
                    math.vec3_zero;
                projectile.velocity = aimed * math.splat(projectile.speed);
                projectile.launched = true;
            }
            if (projectile.gravity) projectile.velocity[1] -= gravity_acceleration * dt;
            projectile.age += dt;
            break :blk projectile.*;
        };

        if (settings.age >= settings.lifetime) {
            const projectile = ctx.world.getComponentMut(entity, Projectile) orelse continue;
            projectile.spent = true;
            continue;
        }
        {
            const transform = ctx.world.getComponentMut(entity, Transform) orelse continue;
            const step = settings.velocity * math.splat(dt);
            transform.position += .{ step[0], step[1], step[2], 0 };
        }

        const box = volume.boxOf(ctx.world, entity, math.vec3_zero, math.splat3(settings.radius)) orelse continue;
        var victims: [max_hits]Entity = undefined;
        const count = ctx.meet(&.{
            .entity = entity,
            .striker = settings.owner,
            .box = box,
            .tag = settings.getHitTag(),
            .from = firedFrom(&settings, box.centre, dt),
            .flies = true,
        }, &victims);
        var landed = false;
        for (victims[0..count]) |victim| {
            if (victim == settings.owner) continue;
            if (settings.pictured) {
                if (!landsOn(ctx, victim)) continue;
                reactions.showFor(ctx, &.{ .kind = .hit, .source = entity, .other = victim, .number = settings.damage });
                landed = true;
                continue;
            }
            if (ctx.world.getComponent(victim, health_mod.Health) == null) continue;
            if (!health_mod.applyDamage(ctx, victim, entity, settings.damage)) continue;
            // The victim's `hit` came from `applyDamage`; this one is the
            // projectile's own, so "explode where you landed" is a row on the
            // bullet rather than on whatever it hit.
            ctx.bus.emitAbout(.hit, entity, victim, settings.damage);
            landed = true;
        }
        if (!landed) continue;
        const projectile = ctx.world.getComponentMut(entity, Projectile) orelse continue;
        if (projectile.destroy_on_hit) projectile.spent = true;
    }
}

/// Where a shot that is at `at` now set out: back along its velocity, without
/// what gravity has put into it since.
fn firedFrom(shot: *const Projectile, at: math.Vec, dt: f32) math.Vec {
    var from = at - shot.velocity * math.splat(shot.age);
    if (shot.gravity) from[1] -= gravity_acceleration * shot.age * (shot.age - dt) / 2;
    return from;
}

/// Whether a pictured shot ends at `victim`: what `applyDamage` would answer.
fn landsOn(ctx: *const reactions.Context, victim: Entity) bool {
    if (ctx.world.getComponent(victim, health_mod.Health)) |health| return health.vulnerable();
    const hook = ctx.actions orelse return false;
    return hook.lands(hook.ctx, victim);
}

/// Remove what has landed or timed out, after its rows have run.
pub fn reap(world: *World) void {
    var doomed: [health_mod.max_reaped_per_frame]Entity = undefined;
    var count: usize = 0;
    for (world.entitiesWith(Projectile)) |entity| {
        const projectile = world.getComponent(entity, Projectile) orelse continue;
        if (!projectile.spent) continue;
        if (count == doomed.len) break;
        doomed[count] = entity;
        count += 1;
    }
    for (doomed[0..count]) |entity| _ = world.destroyEntity(entity);
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("projectile_tests.zig");
}
