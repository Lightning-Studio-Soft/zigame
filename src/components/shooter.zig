//! **Shooter** — presses of a button become copies of a bullet.
//!
//! It is a `Spawner` with aim: it copies a `Projectile` template, puts it at the
//! muzzle, hands it the shooter's own rotation and starts its flight. `rate` is
//! shots per second; `action` is the name of an input action (`fire` by
//! default), so rebinding the key never touches the entity; `auto` makes a
//! turret that fires without anyone pressing anything.
//!
//! Every shot emits `fire` about the shooter (`other` is the bullet), which is
//! where the muzzle flash and the sound go as reaction rows.
//!
//! **A template in the scene is a bullet itself**: it flies off, and after its
//! own `lifetime` there is nothing left to copy. A prefab file (`prefab_path`)
//! is a template that is not in the scene, and is always there.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const reactions = @import("reactions.zig");
const clone_mod = @import("clone.zig");
const projectile_mod = @import("projectile.zig");
const Transform = @import("../math/transform.zig").Transform;

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;

/// Longest action name a shooter can be bound to.
pub const max_action_len: usize = 23;

pub const Shooter = struct {
    /// The `Projectile` entity to copy. Nothing is fired without one.
    projectile: Entity = sparse_set.null_entity,
    /// Shots per second while the action is held.
    rate: f32 = 3,
    /// Where the bullet appears, relative to the shooter and in its own local
    /// space, in metres.
    muzzle: math.Vec = .{ 0, 0, -1, 0 },
    /// The input action that fires it. Empty fires on nothing but `auto`.
    action: [max_action_len + 1]u8 = component_meta.fixedString(max_action_len + 1, "fire"),
    action_len: u8 = 4,
    /// Fire on the clock without any input — a turret.
    auto: bool = false,
    /// Off stops it firing at all.
    enabled: bool = true,
    /// What happens on `fire`.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,
    /// Optional prefab file under `prefabs/` to fire copies of; it comes before
    /// `projectile`.
    prefab_path: [128]u8 = @splat(0),
    prefab_path_len: u8 = 0,

    /// Runtime only (never serialised): seconds until the next shot is allowed.
    cooldown: f32 = 0,

    /// The action name this fires on ("" = only `auto`).
    pub fn getAction(self: *const Shooter) []const u8 {
        return self.action[0..self.action_len];
    }

    /// The prefab file it fires ("" = `projectile`).
    pub fn getPrefabPath(self: *const Shooter) []const u8 {
        return self.prefab_path[0..self.prefab_path_len];
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "projectile", .display_name = "Projectile", .field_type = .entity, .tooltip = "The Projectile entity to copy. Nothing is fired without one." },
    .{ .name = "rate", .display_name = "Rate", .field_type = .float, .min = 0.01, .max = 100.0, .speed = 0.1, .tooltip = "Shots per second while the action is held." },
    .{ .name = "muzzle", .display_name = "Muzzle", .field_type = .vec3, .speed = 0.05, .tooltip = "Where the bullet appears, relative to the shooter in its own local space." },
    .{ .name = "action", .display_name = "Action", .field_type = .string, .len_field = "action_len", .tooltip = "The input action that fires it (fire, jump, interact). Empty fires on nothing but Auto." },
    .{ .name = "auto", .display_name = "Auto", .field_type = .bool, .tooltip = "Fire on the clock with no input at all — a turret." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off stops it firing." },
    .{ .name = "prefab_path", .display_name = "Prefab Path", .field_type = .string, .len_field = "prefab_path_len", .omit_default = true, .since = "1.1.0", .tooltip = "A prefab file under prefabs/ with a Projectile on its root, fired instead of Projectile. A bullet in the scene flies off itself and is gone after its lifetime; a file is always there." },
};

pub const rows = [_]RowsDescriptor{reactions.rows_descriptor};

pub const meta = component_meta.describeWithRows(Shooter, .{
    .name = "Shooter",
    .category = "Behaviour",
    .description = "Fires copies of a Projectile on an input action or on a clock, at a fixed rate.",
    .also = "gun weapon turret bullet",
}, &fields, &rows);

/// One frame of every shooter.
pub fn tick(ctx: *reactions.Context, dt: f32) void {
    if (dt <= 0) return;
    // By index, reading the list again each time: an action runs in the middle
    // of it and brings back the guns a client has put away (`net/shelf.zig`),
    // which can move the list. Those come after the first `count`, and are
    // gone again when it is over.
    const count = ctx.world.entitiesWith(Shooter).len;
    for (0..count) |index| {
        const list = ctx.world.entitiesWith(Shooter);
        if (index >= list.len) break;
        const entity = list[index];
        const wants = blk: {
            const shooter = ctx.world.getComponentMut(entity, Shooter) orelse continue;
            if (shooter.cooldown > 0) shooter.cooldown = @max(0, shooter.cooldown - dt);
            if (!shooter.enabled or shooter.rate <= 0) break :blk false;
            if (shooter.cooldown > 0) break :blk false;
            if (shooter.auto) break :blk true;
            const action = shooter.getAction();
            if (action.len == 0) break :blk false;
            break :blk ctx.actionDownFor(entity, action);
        };
        if (!wants) continue;
        if (ctx.showsOnly(entity, meta.name)) continue;
        if (ctx.asks(entity)) {
            ctx.act("@shoot", entity, entity, "");
            const asked = ctx.world.getComponentMut(entity, Shooter) orelse continue;
            // Asked for and not shown here: not again in every tick.
            if (asked.cooldown <= 0) asked.cooldown = 1.0 / asked.rate;
            continue;
        }
        if (!ctx.isToDo(.shot, entity, entity)) continue;
        if (fireOne(ctx, entity)) |bullet| {
            ctx.did(.shot, entity, entity, bullet);
            ctx.bus.emitAbout(.fire, entity, bullet, 0);
        }
    }
}

/// Make one bullet and start its flight. Returns it, or null when there is no
/// template or the world could not grow.
pub fn fireOne(ctx: *reactions.Context, entity: Entity) ?Entity {
    const settings = (ctx.world.getComponent(entity, Shooter) orelse return null).*;
    const bullet = blk: {
        const path = settings.getPrefabPath();
        if (path.len > 0) {
            const hook = ctx.spawn_prefab orelse return null;
            break :blk hook.call(hook.ctx, path) orelse return null;
        }
        if (settings.projectile == sparse_set.null_entity) return null;
        if (!ctx.world.isAlive(settings.projectile)) return null;
        break :blk clone_mod.cloneEntity(ctx.world, ctx.registry, settings.projectile) orelse return null;
    };

    if (ctx.world.getComponent(entity, Transform)) |from| {
        const rotation = from.rotation;
        const muzzle = math.rotate(rotation, settings.muzzle);
        const position = from.position + muzzle;
        if (ctx.world.getComponentMut(bullet, Transform)) |transform| {
            transform.position = .{ position[0], position[1], position[2], transform.position[3] };
            transform.rotation = rotation;
        }
    }
    projectile_mod.launch(ctx.world, bullet, entity);

    const shooter = ctx.world.getComponentMut(entity, Shooter) orelse return bullet;
    shooter.cooldown = 1.0 / shooter.rate;
    return bullet;
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("shooter_tests.zig");
}
