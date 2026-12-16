//! **Spawner** — makes copies of something, on a clock.
//!
//! Point it at a template entity already in the scene, give it an interval and
//! a cap, and it fills the level with enemies, coins or particles-you-can-touch
//! without a line of code. Each copy emits `spawned` about the spawner (`other`
//! is the new entity), so a reaction row can count them or play a sound.
//!
//! **The template is an ordinary entity.** It keeps living its own life in the
//! scene — it moves if it has a `Mover`, it is drawn if it has a `MeshRenderer`
//! — so park it out of shot, or give it nothing but the components the copies
//! need. Phase 12's prefabs are the real answer to "a thing that exists only to
//! be copied"; until then this is honest about what it is.
//!
//! **`max_alive` counts the copies, not the template.** The spawner remembers
//! what it made and stops while that many are still alive, which is what keeps
//! a nest from filling the world. `lifetime` gives each copy a `Lifetime` so it
//! cleans itself up; `count` caps how many are ever made.
//!
//! **A template never holds its spawner.** A spawner whose `prefab` is itself
//! or one of its ancestors makes nothing (each copy would be a working spawner
//! too), and the whole world makes at most `max_spawns_per_tick` copies a tick;
//! the spawners over it make theirs a frame later.
//!
//! There is one op for it, `spawn_now`, because "make one right now" is a verb a
//! person and an agent both want at the moment they are looking at the thing.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const reactions = @import("reactions.zig");
const event_bus = @import("event_bus.zig");
const clone_mod = @import("clone.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const lifetime_mod = @import("lifetime.zig");
const Transform = @import("../math/transform.zig").Transform;

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;

/// How many live copies one spawner tracks. `max_alive` is clamped to it.
pub const max_tracked: usize = 16;

pub const Spawner = struct {
    /// The entity to copy. Nothing is spawned without one (or `prefab_path`).
    prefab: Entity = sparse_set.null_entity,
    /// Optional prefab file path under `prefabs/` (takes precedence over `prefab` when non-empty).
    prefab_path: [128]u8 = @splat(0),
    prefab_path_len: u8 = 0,
    /// Seconds between one copy and the next.
    interval: f32 = 2,
    /// How many copies to make in all; 0 never stops.
    count: u32 = 0,
    /// How many copies may be alive at once (at most 16).
    max_alive: u32 = 5,
    /// Seconds each copy lives before removing itself; 0 leaves it alone.
    lifetime: f32 = 0,
    /// Half-extents of the box copies are scattered in, in metres. All zero
    /// puts every copy on the spawner itself.
    area: math.Vec = .{ 0, 0, 0, 0 },
    /// Where that box sits relative to the spawner, in metres.
    offset: math.Vec = .{ 0, 0, 0, 0 },
    /// Off stops the clock; `spawn_now` and a reaction still work.
    enabled: bool = true,
    /// What happens on `spawned`.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    /// Runtime only (never serialised): seconds into the current interval.
    elapsed: f32 = 0,
    /// Runtime only: how many copies have been made since the scene loaded.
    made: u32 = 0,
    /// Runtime only: the copies still alive.
    alive: [max_tracked]Entity = @splat(sparse_set.null_entity),
    alive_count: u8 = 0,

    pub fn getPrefabPath(self: *const Spawner) []const u8 {
        return self.prefab_path[0..self.prefab_path_len];
    }

    pub fn setPrefabPath(self: *Spawner, path: []const u8) void {
        const len = @min(path.len, self.prefab_path.len - 1);
        @memcpy(self.prefab_path[0..len], path[0..len]);
        self.prefab_path[len] = 0;
        self.prefab_path_len = @intCast(len);
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "prefab", .display_name = "Prefab", .field_type = .entity, .tooltip = "The entity (and its children) to copy. Used when Prefab Path is empty." },
    .{ .name = "prefab_path", .display_name = "Prefab Path", .field_type = .string, .len_field = "prefab_path_len", .tooltip = "Optional prefab JSON file under prefabs/ to instantiate." },
    .{ .name = "interval", .display_name = "Interval", .field_type = .float, .min = 0.01, .max = 3600.0, .speed = 0.1, .tooltip = "Seconds between one copy and the next." },
    .{ .name = "count", .display_name = "Count", .field_type = .int, .min = 0.0, .max = 1000000.0, .tooltip = "How many copies to make in all; 0 never stops." },
    .{ .name = "max_alive", .display_name = "Max Alive", .field_type = .int, .min = 0.0, .max = 16.0, .tooltip = "How many copies may be alive at once (at most 16)." },
    .{ .name = "lifetime", .display_name = "Lifetime", .field_type = .float, .min = 0.0, .max = 3600.0, .speed = 0.1, .tooltip = "Seconds each copy lives before removing itself; 0 leaves it alone." },
    .{ .name = "area", .display_name = "Area", .field_type = .vec3, .speed = 0.1, .tooltip = "Half-extents of the box copies are scattered in. All zero stacks them on the spawner." },
    .{ .name = "offset", .display_name = "Offset", .field_type = .vec3, .speed = 0.1, .tooltip = "Where that box sits relative to the spawner, in metres." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off stops the clock; spawn_now and a reaction still work." },
};

pub const rows = [_]RowsDescriptor{reactions.rows_descriptor};

pub const meta = component_meta.describeWithRows(Spawner, .{
    .name = "Spawner",
    .category = "Behaviour",
    .description = "Copies a template entity on a clock, capped by how many are alive and how many in all.",
}, &fields, &rows);

/// Copies all the spawners of a world may make in one tick. A spawner makes at
/// most one a tick, so a level feels it only when more than this many fire on
/// the same frame, and those wait a frame. Templates that carry each other's
/// spawners (A's copies B, B's copies A) doubled the world every tick without
/// it (pre-release review, 2026-12).
pub const max_spawns_per_tick: u32 = 64;

/// One frame of every spawner: forget the dead, then make one if it is time.
pub fn tick(ctx: *reactions.Context, dt: f32) void {
    if (dt <= 0) return;
    // By index, reading the list again each time: a copy that carries a
    // Spawner grows this very list, which can move it, and a slice taken
    // before the loop then read freed memory. New spawners are appended, so
    // the first `count` stay where they are; the copies start next frame.
    const count = ctx.world.entitiesWith(Spawner).len;
    var budget = max_spawns_per_tick;
    for (0..count) |index| {
        const list = ctx.world.entitiesWith(Spawner);
        if (index >= list.len) break;
        const entity = list[index];
        compact(ctx.world, entity);
        const ready = blk: {
            const spawner = ctx.world.getComponentMut(entity, Spawner) orelse break :blk false;
            if (!spawner.enabled or spawner.interval <= 0) break :blk false;
            spawner.elapsed += dt;
            if (spawner.elapsed < spawner.interval) break :blk false;
            // Over this tick's budget: keep the time, make it next frame.
            if (budget == 0) break :blk false;
            spawner.elapsed -= spawner.interval;
            break :blk true;
        };
        if (!ready) continue;
        if (spawnOne(ctx, entity)) |made| {
            budget -= 1;
            ctx.bus.emitAbout(.spawned, entity, made, 0);
        }
    }
}

/// Make one copy right now and run its `spawned` rows immediately — the
/// `spawn_now` op and the reaction that means "make one". Returns the new
/// entity, or null when there is no template, the caps are full, or the world
/// could not grow.
pub fn spawnNow(ctx: *reactions.Context, entity: Entity) ?Entity {
    compact(ctx.world, entity);
    const made = spawnOne(ctx, entity) orelse return null;
    // A verb happens when it is called, so the event is delivered here rather
    // than queued for the next drain.
    var event = event_bus.Event{ .kind = .spawned, .source = entity, .other = made };
    if (ctx.watch) |watch| watch.call(watch.ctx, &event);
    reactions.runFor(ctx, &event);
    return made;
}

/// The copy itself, with no events: what both callers share.
fn spawnOne(ctx: *reactions.Context, entity: Entity) ?Entity {
    const world = ctx.world;
    const registry = ctx.registry;
    const settings = (world.getComponent(entity, Spawner) orelse return null).*;
    if (settings.count != 0 and settings.made >= settings.count) return null;
    const cap = @min(settings.max_alive, max_tracked);
    if (cap == 0 or settings.alive_count >= cap) return null;

    const made: Entity = blk: {
        const prefab_path = settings.getPrefabPath();
        if (prefab_path.len > 0) {
            const hook = ctx.spawn_prefab orelse return null;
            break :blk hook.call(hook.ctx, prefab_path) orelse return null;
        }
        if (settings.prefab == sparse_set.null_entity or !world.isAlive(settings.prefab)) return null;
        // A template that is this spawner or holds it would copy a working
        // spawner, and every copy would copy again: 2^16 entities in 16 ticks.
        if (hierarchy.isDescendant(world, settings.prefab, entity)) return null;
        break :blk clone_mod.cloneTree(world, registry, settings.prefab) orelse return null;
    };
    place(world, entity, made, settings);
    if (settings.lifetime > 0) {
        world.setComponent(made, lifetime_mod.Lifetime, .{ .seconds = settings.lifetime }) catch {};
    }

    const spawner = world.getComponentMut(entity, Spawner) orelse return made;
    spawner.made +%= 1;
    if (spawner.alive_count < max_tracked) {
        spawner.alive[spawner.alive_count] = made;
        spawner.alive_count += 1;
    }
    return made;
}

/// Put the copy somewhere inside the spawner's area — varied but repeatable, so
/// two runs of the same game place the same enemy in the same spot.
fn place(world: *World, entity: Entity, made: Entity, settings: Spawner) void {
    const here = (world.getComponent(entity, Transform) orelse return).position;
    const transform = world.getComponentMut(made, Transform) orelse return;
    const seed: u64 = entity;
    const index: u64 = settings.made;
    var position = here + settings.offset;
    position[0] += settings.area[0] * clone_mod.scatter(seed, index * 3 + 0);
    position[1] += settings.area[1] * clone_mod.scatter(seed, index * 3 + 1);
    position[2] += settings.area[2] * clone_mod.scatter(seed, index * 3 + 2);
    transform.position = .{ position[0], position[1], position[2], transform.position[3] };
}

/// Drop the copies that have died, keeping the order of the rest.
fn compact(world: *World, entity: Entity) void {
    const spawner = world.getComponentMut(entity, Spawner) orelse return;
    var kept: usize = 0;
    for (spawner.alive[0..@min(spawner.alive_count, max_tracked)]) |candidate| {
        if (!world.isAlive(candidate)) continue;
        spawner.alive[kept] = candidate;
        kept += 1;
    }
    for (spawner.alive[kept..]) |*slot| slot.* = sparse_set.null_entity;
    spawner.alive_count = @intCast(kept);
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("spawner_tests.zig");
}
