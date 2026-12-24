//! **Health** — how much this thing can take, and what happens when it cannot.
//!
//! `current` falls when a `Hitbox` or a `Projectile` applies `Damage` to it.
//! Every hit emits `hit` about **the thing that was hurt** (`other` is what hurt
//! it, `number` the amount), and reaching zero emits `death` — so "flash red
//! when hit" and "add 1 to score when it dies" are two reaction rows.
//!
//! **Invulnerability is on the victim, not the weapon.** `invulnerable` is the
//! window in seconds after a hit during which nothing can hurt this entity
//! again; it is what stops a player standing in a fire taking damage sixty
//! times a second. The attacker's own `Damage.cooldown` is a separate, weaker
//! rule (one attacker, one target), and both apply.
//!
//! **Dying and coming back.** `destroy_on_death` removes the entity once its
//! `death` reactions have run — unless it has a `Respawn`, which is what a
//! player has instead: it is put back at the last `Checkpoint` after a delay.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const reactions = @import("reactions.zig");
const event_bus = @import("event_bus.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;

pub const Health = struct {
    /// The full bar, and what a `Respawn` refills to.
    max: f32 = 100,
    /// How much is left. Never below 0 or above `max`.
    current: f32 = 100,
    /// Seconds after a hit during which nothing can hurt this entity again.
    invulnerable: f32 = 0.5,
    /// Remove the entity when it dies (after its `death` reactions have run).
    /// Ignored when the entity has a `Respawn`.
    destroy_on_death: bool = true,
    /// What happens on `hit` and `death`.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    /// Runtime only (never serialised): seconds of invulnerability left.
    shield: f32 = 0,
    /// Runtime only: this entity has already emitted its `death`.
    dead: bool = false,

    /// Whether anything can hurt it right now.
    pub fn vulnerable(self: *const Health) bool {
        return !self.dead and self.shield <= 0;
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "max", .display_name = "Max", .field_type = .float, .min = 0.0, .max = 1000000.0, .speed = 1.0, .tooltip = "The full bar, and what a Respawn refills to." },
    .{ .name = "current", .display_name = "Current", .field_type = .float, .min = 0.0, .max = 1000000.0, .speed = 1.0, .tooltip = "How much is left right now." },
    .{ .name = "invulnerable", .display_name = "Invulnerable", .field_type = .float, .min = 0.0, .max = 60.0, .speed = 0.05, .tooltip = "Seconds after a hit during which nothing can hurt this entity again." },
    .{ .name = "destroy_on_death", .display_name = "Destroy On Death", .field_type = .bool, .tooltip = "Remove the entity once its death reactions have run. Ignored when it has a Respawn." },
};

pub const rows = [_]RowsDescriptor{reactions.rows_descriptor};

pub const meta = component_meta.describeWithRows(Health, .{
    .name = "Health",
    .category = "Behaviour",
    .description = "How much damage this can take. Emits hit and death, with an invulnerability window.",
    .also = "hp life lives hit points die",
}, &fields, &rows);

/// Take `amount` off `victim`'s health because of `source`. Returns whether the
/// hit landed — a shielded, dead or healthy-again entity refuses it, and the
/// caller uses that to decide whether its bullet was spent.
///
/// The `hit` and `death` events go onto the bus about the victim, so the rows
/// that run are the victim's own.
pub fn applyDamage(
    ctx: *reactions.Context,
    victim: Entity,
    source: Entity,
    amount: f32,
) bool {
    const health = ctx.world.getComponentMut(victim, Health) orelse return false;
    if (!health.vulnerable()) return false;
    if (amount <= 0) return false;
    health.current = @max(0, health.current - amount);
    health.shield = health.invulnerable;
    const died = health.current <= 0;
    if (died) health.dead = true;
    ctx.bus.emitAbout(.hit, victim, source, amount);
    if (died) ctx.bus.emitAbout(.death, victim, source, 0);
    return true;
}

/// Put `amount` back, up to `max`. Never revives something already dead — that
/// is `Respawn`'s job, and a heal that resurrected would make "0 health" mean
/// two different things.
pub fn heal(world: *World, entity: Entity, amount: f32) bool {
    const health = world.getComponentMut(entity, Health) orelse return false;
    if (health.dead or amount <= 0) return false;
    health.current = @min(health.max, health.current + amount);
    return true;
}

/// Count the invulnerability windows down. Death and destruction are handled by
/// `reap`, after the `death` rows have run.
pub fn tick(ctx: *reactions.Context, dt: f32) void {
    if (dt <= 0) return;
    for (ctx.world.entitiesWith(Health)) |entity| {
        const health = ctx.world.getComponentMut(entity, Health) orelse continue;
        if (health.shield > 0) health.shield = @max(0, health.shield - dt);
        if (health.current > health.max) health.current = health.max;
    }
}

/// Most entities one frame may reap. A wipe bigger than this finishes on the
/// next frame rather than growing a list mid-tick.
pub const max_reaped_per_frame: usize = 64;

/// Remove what died, once its rows have run. An entity carrying `Respawn` is
/// left alone: it comes back instead. The component type is a parameter so this
/// file never has to import the one that resurrects things.
pub fn reap(world: *World, comptime Respawn: type) void {
    var doomed: [max_reaped_per_frame]Entity = undefined;
    var count: usize = 0;
    for (world.entitiesWith(Health)) |entity| {
        const health = world.getComponent(entity, Health) orelse continue;
        if (!health.dead or !health.destroy_on_death) continue;
        if (world.getComponent(entity, Respawn) != null) continue;
        if (count == doomed.len) break;
        doomed[count] = entity;
        count += 1;
    }
    for (doomed[0..count]) |entity| _ = world.destroyEntity(entity);
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("health_tests.zig");
}
