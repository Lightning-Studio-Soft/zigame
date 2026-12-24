//! **Hitbox** — the volume that hurts what stands in it.
//!
//! It is a box (`volume.zig`'s, the same one `Trigger` uses) that applies its
//! entity's `Damage` to every `Health` inside it. A spike, a lava pool, an
//! enemy's body, a sword during a swing: all the same component, turned on and
//! off by a reaction row when the swing starts and ends.
//!
//! `from_collider` takes the box from the entity's `Collider` instead of
//! `size`, so a shape authored once for physics is not authored twice — and a
//! `Collider` shape with no box (a sphere or a capsule) contributes its own
//! bounding box, which is what "roughly this big" means here.
//!
//! Re-hits are held off by two independent rules: `Health.invulnerable` on the
//! victim, and `Damage.cooldown` per attacker-and-victim pair, remembered in a
//! small runtime table on this component.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const reactions = @import("reactions.zig");
const volume = @import("volume.zig");
const damage_mod = @import("damage.zig");
const health_mod = @import("health.zig");
const collider_mod = @import("collider.zig");
const Transform = @import("../math/transform.zig").Transform;

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;

/// How many victims one hitbox remembers a cooldown for. The ninth thing in one
/// swing is hit without a cooldown rather than growing the component.
pub const max_tracked: usize = 8;

/// One remembered victim and how long until this hitbox may hurt it again.
const Recent = struct {
    entity: Entity = sparse_set.null_entity,
    left: f32 = 0,
};

pub const Hitbox = struct {
    /// Half-extents of the box in metres, when `from_collider` is off.
    size: math.Vec = .{ 0.5, 0.5, 0.5, 0 },
    /// Where the box sits relative to the entity, in metres.
    offset: math.Vec = .{ 0, 0, 0, 0 },
    /// Take the box from this entity's `Collider` instead of `size`.
    from_collider: bool = false,
    /// Off makes the hitbox harmless (a sword between swings).
    enabled: bool = true,

    /// Runtime only (never serialised): who was hit lately, and when this box
    /// may hurt them again.
    recent: [max_tracked]Recent = @splat(.{}),
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "size", .display_name = "Size", .field_type = .vec3, .speed = 0.05, .tooltip = "Half-extents of the box in metres: 0.5 is a one-metre cube." },
    .{ .name = "offset", .display_name = "Offset", .field_type = .vec3, .speed = 0.05, .tooltip = "Where the box sits relative to the entity, in metres." },
    .{ .name = "from_collider", .display_name = "From Collider", .field_type = .bool, .tooltip = "Take the box from this entity's Collider instead of Size." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off makes the hitbox harmless — a sword between swings." },
};

pub const meta = component_meta.describe(Hitbox, .{
    .name = "Hitbox",
    .category = "Behaviour",
    .description = "A box that applies this entity's Damage to every Health standing in it.",
    .also = "attack sword punch hurt",
}, &fields);

/// The box a hitbox covers this frame.
pub fn boxOf(world: *const World, entity: Entity) ?volume.Box {
    const hitbox = world.getComponent(entity, Hitbox) orelse return null;
    var half = hitbox.size;
    if (hitbox.from_collider) {
        if (world.getComponent(entity, collider_mod.Collider)) |collider| {
            half = colliderHalfExtents(collider.*);
        }
    }
    return volume.boxOf(world, entity, hitbox.offset, half);
}

/// The bounding half-extents of a collider shape — what "roughly this big"
/// means for a sphere or a capsule.
fn colliderHalfExtents(collider: collider_mod.Collider) math.Vec {
    return switch (collider.shape) {
        .box => collider.size,
        .sphere => math.splat3(collider.radius),
        .capsule => math.vec3(collider.radius, @max(collider.radius, collider.height * 0.5), collider.radius),
        // A plane is not a hitbox shape; give it something harmless.
        .plane => math.splat3(0),
        .mesh, .convex => math.splat3(@max(collider.radius, 0.5)),
    };
}

/// Apply every enabled hitbox's damage to what is standing in it.
pub fn tick(ctx: *reactions.Context, dt: f32) void {
    for (ctx.world.entitiesWith(Hitbox)) |entity| {
        if (ctx.showsOnly(entity, meta.name)) continue;
        countdown(ctx.world, entity, dt);
        const enabled = (ctx.world.getComponent(entity, Hitbox) orelse continue).enabled;
        if (!enabled) continue;
        const hurt = ctx.world.getComponent(entity, damage_mod.Damage) orelse continue;
        const amount = hurt.amount;
        const cooldown = hurt.cooldown;
        const destroy_self = hurt.destroy_on_hit;
        const knockback = hurt.knockback;
        var filter_buffer: [damage_mod.max_tag_len + 1]u8 = undefined;
        const filter_len = hurt.tag_filter_len;
        @memcpy(filter_buffer[0..filter_len], hurt.tag_filter[0..filter_len]);
        const filter = filter_buffer[0..filter_len];

        const box = boxOf(ctx.world, entity) orelse continue;
        var victims: [max_tracked]Entity = undefined;
        const count = ctx.meet(&.{ .entity = entity, .striker = entity, .box = box, .tag = filter, .from = box.centre, .flies = false }, &victims);

        var landed = false;
        for (victims[0..count]) |victim| {
            if (ctx.world.getComponent(victim, health_mod.Health) == null) continue;
            if (onCooldown(ctx.world, entity, victim)) continue;
            if (!health_mod.applyDamage(ctx, victim, entity, amount)) continue;
            // The victim's `hit` came from `applyDamage`; this one is the
            // hitbox's own, so "play a clang when the spike gets someone" is a
            // row on the spike rather than on the player.
            ctx.bus.emitAbout(.hit, entity, victim, amount);
            landed = true;
            remember(ctx.world, entity, victim, cooldown);
            if (knockback > 0) push(ctx.world, entity, victim, knockback, dt);
        }
        if (landed and destroy_self) _ = ctx.world.destroyEntity(entity);
    }
}

fn countdown(world: *World, entity: Entity, dt: f32) void {
    const hitbox = world.getComponentMut(entity, Hitbox) orelse return;
    for (&hitbox.recent) |*slot| {
        if (slot.left <= 0) continue;
        slot.left -= dt;
        if (slot.left <= 0) slot.* = .{};
    }
}

fn onCooldown(world: *World, entity: Entity, victim: Entity) bool {
    const hitbox = world.getComponent(entity, Hitbox) orelse return false;
    for (hitbox.recent) |slot| {
        if (slot.entity == victim and slot.left > 0) return true;
    }
    return false;
}

fn remember(world: *World, entity: Entity, victim: Entity, cooldown: f32) void {
    if (cooldown <= 0) return;
    const hitbox = world.getComponentMut(entity, Hitbox) orelse return;
    var free: ?*Recent = null;
    for (&hitbox.recent) |*slot| {
        if (slot.entity == victim) {
            slot.left = cooldown;
            return;
        }
        if (free == null and slot.left <= 0) free = slot;
    }
    if (free) |slot| slot.* = .{ .entity = victim, .left = cooldown };
}

/// Shove the victim away from the hit, in metres per second.
fn push(world: *World, entity: Entity, victim: Entity, speed: f32, dt: f32) void {
    const from = (world.getComponent(entity, Transform) orelse return).position;
    const transform = world.getComponentMut(victim, Transform) orelse return;
    var away = transform.position - from;
    away[1] = 0;
    if (math.length3(away)[0] < 1e-4) return;
    const step = math.normalize3(away) * math.splat(speed * dt);
    transform.position += .{ step[0], step[1], step[2], 0 };
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("hitbox_tests.zig");
}
