//! **Respawn** — dying is not the end.
//!
//! Put it next to a `Health` and death stops meaning "the entity is removed"
//! and starts meaning "wait `delay`, go back to the last `Checkpoint`, fill the
//! bar up". `Health.reap` leaves anything carrying this component alone, which
//! is the whole coupling between the two.
//!
//! `point` is where it comes back to. A `Checkpoint` writes it as the player
//! walks past, so it is an ordinary field a person can also set in the drawer —
//! and because it is a field, Stop restores it and a save file keeps it.
//! Untouched (`has_point` off) the entity goes back to where the scene put it.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const reactions = @import("reactions.zig");
const health_mod = @import("health.zig");
const Transform = @import("../math/transform.zig").Transform;

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;

/// The event a respawn emits, by name, so `zigame.on("respawn", …)` and an
/// `on: custom` row both find it.
pub const event_name = "respawn";

/// The event the death after the last life emits, once: what a game over is
/// a reaction row to (`on: custom, event: out_of_lives, do: show_screen`).
pub const out_of_lives_event = "out_of_lives";

pub const Respawn = struct {
    /// Seconds between dying and coming back.
    delay: f32 = 1,
    /// Fill `Health` back up to its maximum on the way back.
    reset_health: bool = true,
    /// Where it comes back to, in world metres. A `Checkpoint` writes this.
    point: math.Vec = .{ 0, 0, 0, 0 },
    /// Whether `point` has been set; off means "back where the scene put it".
    has_point: bool = false,
    /// How many times it may come back; 0 is forever.
    lives: u32 = 0,
    /// What happens on the `respawn` event.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    /// Runtime only (never serialised): where the scene put it.
    home: math.Vec = .{ 0, 0, 0, 0 },
    /// Runtime only: whether `home` has been captured.
    home_set: bool = false,
    /// Runtime only: seconds left of the wait; 0 means not waiting.
    waiting: f32 = 0,
    /// Runtime only: it is dead and counting down.
    pending: bool = false,
    /// Runtime only: how many times it has come back.
    used: u32 = 0,
    /// Runtime only: the death after the last life has been announced.
    announced: bool = false,
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "delay", .display_name = "Delay", .field_type = .float, .min = 0.0, .max = 600.0, .speed = 0.1, .tooltip = "Seconds between dying and coming back." },
    .{ .name = "reset_health", .display_name = "Reset Health", .field_type = .bool, .tooltip = "Fill Health back up to its maximum on the way back." },
    .{ .name = "point", .display_name = "Point", .field_type = .vec3, .speed = 0.05, .tooltip = "Where it comes back to, in world metres. A Checkpoint writes this." },
    .{ .name = "has_point", .display_name = "Has Point", .field_type = .bool, .tooltip = "Off means it goes back to where the scene put it, ignoring Point." },
    .{ .name = "lives", .display_name = "Lives", .field_type = .int, .min = 0.0, .max = 1000000.0, .tooltip = "How many times it may come back; 0 is forever." },
};

pub const rows = [_]RowsDescriptor{reactions.rows_descriptor};

pub const meta = component_meta.describeWithRows(Respawn, .{
    .name = "Respawn",
    .category = "Behaviour",
    .description = "Brings the entity back at the last Checkpoint after a delay, instead of removing it.",
    .also = "die death again",
}, &fields, &rows);

/// Count the wait down and bring back whatever is ready.
pub fn tick(ctx: *reactions.Context, dt: f32) void {
    for (ctx.world.entitiesWith(Respawn)) |entity| {
        capture(ctx.world, entity);
        var out_of_lives = false;
        const ready = blk: {
            const respawn = ctx.world.getComponentMut(entity, Respawn) orelse continue;
            const dead = if (ctx.world.getComponent(entity, health_mod.Health)) |health| health.dead else false;
            if (!respawn.pending) {
                if (!dead) break :blk false;
                if (respawn.lives != 0 and respawn.used >= respawn.lives) {
                    // The last life is gone: say so once, so a game over is a
                    // row and not a script counting deaths.
                    if (!respawn.announced) {
                        respawn.announced = true;
                        out_of_lives = true;
                    }
                    break :blk false;
                }
                respawn.pending = true;
                respawn.waiting = respawn.delay;
            }
            respawn.waiting = @max(0, respawn.waiting - dt);
            if (respawn.waiting > 0) break :blk false;
            respawn.pending = false;
            respawn.used +%= 1;
            break :blk true;
        };
        if (out_of_lives) ctx.bus.emitNamed(.custom, out_of_lives_event, entity, 0);
        if (!ready) continue;
        revive(ctx.world, entity);
        ctx.bus.emitNamed(.custom, event_name, entity, 0);
    }
}

/// Remember where the scene put it, the first time it is seen.
fn capture(world: *World, entity: Entity) void {
    const respawn = world.getComponentMut(entity, Respawn) orelse return;
    if (respawn.home_set) return;
    const transform = world.getComponent(entity, Transform) orelse return;
    respawn.home = transform.position;
    respawn.home_set = true;
}

/// Put it back and fill the bar.
fn revive(world: *World, entity: Entity) void {
    const settings = (world.getComponent(entity, Respawn) orelse return).*;
    const back = if (settings.has_point) settings.point else settings.home;
    if (world.getComponentMut(entity, Transform)) |transform| {
        transform.position = .{ back[0], back[1], back[2], transform.position[3] };
    }
    const health = world.getComponentMut(entity, health_mod.Health) orelse return;
    health.dead = false;
    if (settings.reset_health) health.current = health.max;
    // A moment of grace so the thing that killed it does not kill it again in
    // the frame it lands.
    health.shield = @max(health.invulnerable, 0);
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("respawn_tests.zig");
}
