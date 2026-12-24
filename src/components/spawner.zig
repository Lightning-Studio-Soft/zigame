//! **Spawner** — makes copies of something: a burst at once, and on a clock.
//!
//! Point it at a template entity already in the scene, give it an interval and
//! a cap, and it fills the level with enemies, coins or particles-you-can-touch
//! without a line of code. Each copy emits `spawned` about the spawner (`other`
//! is the new entity), so a reaction row can count them or play a sound.
//!
//! **The template is an ordinary entity.** It keeps living its own life in the
//! scene — it moves if it has a `Mover`, it is drawn if it has a `MeshRenderer`
//! — so park it out of shot, or give it nothing but the components the copies
//! need. A prefab file (`prefab_path`) is a template that is not in the scene.
//!
//! **`max_alive` counts the copies, not the template.** The clock stops while
//! that many are still alive, which is what keeps a nest from filling the
//! world. `lifetime` gives each copy a `Lifetime` so it cleans itself up;
//! `count` caps how many are ever made.
//!
//! **A burst is many at once.** `burst` copies are made on the first frame of
//! play (and again on `spawn_now`), laid out by `layout` (a box, a grid, a
//! ring, a line) and varied by the `variations` rows, all drawn from `seed`:
//! copy 37 starts in the same spot with the same colour on every run, so the
//! editor draws the burst where it will start before Play
//! (`gpu/world_spawner_ghosts.zig`) and a 500-ball scene keeps one digest. A
//! burst is one `spawned` event: `other` is its first copy, the number how many.
//!
//! **Copies are derived, never saved.** Each one carries a hidden `SpawnCopy`
//! (never registered, so never saved, hashed, drawn or scripted) naming its
//! spawner: the spawner counts its copies by it, the hierarchy shows the
//! spawner as one row, and a click on a copy selects its spawner. The scene
//! file holds the spawner and its template; Stop takes the copies away with
//! the rest of the run. `unpack_spawner` turns a burst into ordinary entities.
//!
//! **A template never holds its spawner.** A spawner whose `prefab` is itself
//! or one of its ancestors makes nothing (each copy would be a working spawner
//! too); the clocks of a world make at most `max_spawns_per_tick` copies a
//! tick and the bursts `max_burst_per_tick`; the rest come a frame later.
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
pub const layout = @import("spawner_layout.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;
pub const Layout = layout.Layout;
pub const Variation = layout.Variation;

/// The most copies one burst makes.
pub const max_burst: u32 = 100_000;

pub const Spawner = struct {
    /// The entity to copy. Nothing is spawned without one (or `prefab_path`).
    prefab: Entity = sparse_set.null_entity,
    /// Optional prefab file path under `prefabs/` (takes precedence over `prefab` when non-empty).
    prefab_path: [128]u8 = @splat(0),
    prefab_path_len: u8 = 0,
    /// Seconds between one copy and the next.
    interval: f32 = 2,
    /// How many copies to make in all, the burst's included; 0 never stops.
    count: u32 = 0,
    /// How many copies the clock keeps alive at once.
    max_alive: u32 = 5,
    /// Seconds each copy lives before removing itself; 0 leaves it alone.
    lifetime: f32 = 0,
    /// Half-extents of the box copies are scattered in, in metres (round each
    /// point, for the other layouts). All zero puts every copy on its point.
    area: math.Vec = .{ 0, 0, 0, 0 },
    /// Where the layout sits relative to the spawner, in metres.
    offset: math.Vec = .{ 0, 0, 0, 0 },
    /// Off stops the clock and the burst at Play; `spawn_now` and a reaction still work.
    enabled: bool = true,
    /// What happens on `spawned`.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,
    /// Copies made all at once on the first frame of play, and on `spawn_now`.
    burst: u32 = 0,
    /// Where the copies go: scattered in a box, a grid, a ring or a line.
    layout: Layout = .box,
    /// Grid: how many along x, y and z; a 0 is worked out from the burst.
    grid: math.Vec = .{ 0, 0, 0, 0 },
    /// Grid: metres between neighbours.
    spacing: math.Vec = .{ 1, 1, 1, 0 },
    /// Ring: its radius in metres, round the y axis.
    radius: f32 = 1,
    /// Line: where it ends, relative to the spawner (it starts at `offset`).
    to: math.Vec = .{ 0, 0, 0, 0 },
    /// Picks the scatter and the variations; 0 uses the spawner's id.
    seed: u32 = 0,
    /// What each copy gets its own value of.
    variations: [layout.max_variations]Variation = @splat(.{}),
    variation_count: u8 = 0,

    /// Runtime only (never serialised): seconds into the current interval.
    elapsed: f32 = 0,
    /// Runtime only: how many copies have been made since the scene loaded.
    made: u32 = 0,
    /// Runtime only: how many of its copies are alive (counted each frame).
    alive_count: u32 = 0,
    /// Runtime only: it has had its first frame of play (the burst's moment).
    started: bool = false,
    /// Runtime only: copies of the first burst still to make (a frame over
    /// `max_burst_per_tick` leaves the rest to the next).
    burst_left: u32 = 0,
    /// Runtime only: the place in the layout of the first burst's next copy.
    burst_next: u32 = 0,

    pub fn getPrefabPath(self: *const Spawner) []const u8 {
        return self.prefab_path[0..self.prefab_path_len];
    }

    pub fn setPrefabPath(self: *Spawner, path: []const u8) void {
        const len = @min(path.len, self.prefab_path.len - 1);
        @memcpy(self.prefab_path[0..len], path[0..len]);
        self.prefab_path[len] = 0;
        self.prefab_path_len = @intCast(len);
    }

    /// The variation rows in use.
    pub fn variationRows(self: *const Spawner) []const Variation {
        return self.variations[0..@min(self.variation_count, layout.max_variations)];
    }

    /// Add a variation row (dropped past `layout.max_variations`).
    pub fn addVariation(self: *Spawner, row: Variation) void {
        if (self.variation_count >= layout.max_variations) return;
        self.variations[self.variation_count] = row;
        self.variation_count += 1;
    }

    /// What the layout reads.
    pub fn layoutSettings(self: *const Spawner) layout.Settings {
        return .{
            .layout = self.layout,
            .burst = self.burst,
            .count = self.count,
            .area = self.area,
            .offset = self.offset,
            .grid = self.grid,
            .spacing = self.spacing,
            .radius = self.radius,
            .to = self.to,
        };
    }

    /// The seed its draws use: its own, or its id.
    pub fn seedFor(self: *const Spawner, entity: Entity) u64 {
        return if (self.seed != 0) self.seed else entity;
    }
};

/// **What makes an entity one of a spawner's copies.** Hidden: never
/// registered, so never saved, hashed, drawn or scripted. Only the copy's
/// root carries it; its children come along under it.
pub const SpawnCopy = struct {
    /// The spawner that made it.
    spawner: Entity = sparse_set.null_entity,
    /// Which copy it is: its place in the layout and its variations.
    index: u32 = 0,
    /// How fast it starts, metres a second, given to its body by the physics
    /// step after the body is made (`ops/spawner_ops.launchCopies`).
    velocity: math.Vec = .{ 0, 0, 0, 0 },
    /// `velocity` is still to be given.
    launch: bool = false,
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "prefab", .display_name = "Prefab", .field_type = .entity, .tooltip = "The entity (and its children) to copy. Used when Prefab Path is empty." },
    .{ .name = "prefab_path", .display_name = "Prefab Path", .field_type = .string, .len_field = "prefab_path_len", .tooltip = "Optional prefab JSON file under prefabs/ to instantiate." },
    .{ .name = "interval", .display_name = "Interval", .field_type = .float, .min = 0.01, .max = 3600.0, .speed = 0.1, .tooltip = "Seconds between one copy and the next." },
    .{ .name = "count", .display_name = "Count", .field_type = .int, .min = 0.0, .max = 1000000.0, .tooltip = "How many copies to make in all, the burst's included; 0 never stops." },
    .{ .name = "max_alive", .display_name = "Max Alive", .field_type = .int, .min = 0.0, .max = 1000000.0, .tooltip = "How many copies the clock keeps alive at once (a burst makes all of its own)." },
    .{ .name = "lifetime", .display_name = "Lifetime", .field_type = .float, .min = 0.0, .max = 3600.0, .speed = 0.1, .tooltip = "Seconds each copy lives before removing itself; 0 leaves it alone." },
    .{ .name = "area", .display_name = "Area", .field_type = .vec3, .speed = 0.1, .tooltip = "Half-extents of the box copies are scattered in (round each point, for grid, ring and line). All zero puts them on the point." },
    .{ .name = "offset", .display_name = "Offset", .field_type = .vec3, .speed = 0.1, .tooltip = "Where the layout sits relative to the spawner, in metres (a line starts here)." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off stops the clock and the burst at Play; spawn_now and a reaction still work." },
    .{ .name = "burst", .display_name = "Burst", .field_type = .int, .min = 0.0, .max = @floatFromInt(max_burst), .omit_default = true, .since = "1.1.0", .tooltip = "Copies made all at once when the game starts, and again on spawn_now. The editor draws them where they will start; the scene file never holds them." },
    .{ .name = "layout", .display_name = "Layout", .field_type = .enum_field, .omit_default = true, .since = "1.1.0", .tooltip = "Where copies go: box scatters them in Area, grid lines them up (Grid, Spacing), ring puts them round a circle (Radius), line spreads them from Offset to To." },
    .{ .name = "grid", .display_name = "Grid", .field_type = .vec3, .speed = 1, .omit_default = true, .since = "1.1.0", .tooltip = "Grid layout: how many copies along x, y and z. A 0 is worked out from the burst (one layer, square on x and z)." },
    .{ .name = "spacing", .display_name = "Spacing", .field_type = .vec3, .speed = 0.05, .omit_default = true, .since = "1.1.0", .tooltip = "Grid layout: metres between neighbours on x, y and z." },
    .{ .name = "radius", .display_name = "Radius", .field_type = .float, .min = 0.0, .max = 100000.0, .speed = 0.1, .omit_default = true, .since = "1.1.0", .tooltip = "Ring layout: the circle's radius in metres, round the y axis." },
    .{ .name = "to", .display_name = "To", .field_type = .vec3, .speed = 0.1, .omit_default = true, .since = "1.1.0", .tooltip = "Line layout: where the line ends, relative to the spawner (it starts at Offset)." },
    .{ .name = "seed", .display_name = "Seed", .field_type = .int, .min = 0.0, .max = 4294967295.0, .omit_default = true, .since = "1.1.0", .tooltip = "Picks the scatter and the variations: the same seed gives the same copies everywhere. 0 uses the spawner's id." },
};

pub const rows = [_]RowsDescriptor{ reactions.rows_descriptor, layout.rows_descriptor };

pub const meta = component_meta.describeWithRows(Spawner, .{
    .name = "Spawner",
    .category = "Behaviour",
    .description = "Many similar things (balls, coins, crates) are one Spawner: it makes copies of a template, a burst at once when the game starts (in a box, grid, ring or line, each varied from a seed) and more on a clock.",
    .also = "enemies waves create",
}, &fields, &rows);

/// Copies the clocks of a world may make in one tick. A clock makes at most
/// one a tick, so a level feels it only when more than this many fire on
/// the same frame, and those wait a frame. Templates that carry each other's
/// spawners (A's copies B, B's copies A) doubled the world every tick without
/// it (pre-release review, 2026-12).
pub const max_spawns_per_tick: u32 = 64;

/// Copies the bursts of a world may make in one tick; the rest come a frame
/// later. A burst of copies that each burst again grows a frame at a time,
/// never all at once.
pub const max_burst_per_tick: u32 = 4096;

/// The most copies one spawner keeps alive: past it, nothing makes another.
pub const max_copies: u32 = 1_000_000;

/// One frame of every spawner: count the copies alive, make the burst (on
/// the first frame of play), then one more if the clock says so.
pub fn tick(ctx: *reactions.Context, dt: f32) void {
    if (dt <= 0) return;
    countAlive(ctx.world);
    // By index, reading the list again each time: a copy that carries a
    // Spawner grows this very list, which can move it, and a slice taken
    // before the loop then read freed memory. New spawners are appended, so
    // the first `count` stay where they are; the copies start next frame.
    const count = ctx.world.entitiesWith(Spawner).len;
    var budget = max_spawns_per_tick;
    var burst_budget = max_burst_per_tick;
    for (0..count) |index| {
        const list = ctx.world.entitiesWith(Spawner);
        if (index >= list.len) break;
        const entity = list[index];
        if (ctx.showsOnly(entity, meta.name)) continue;
        const wanted = blk: {
            const spawner = ctx.world.getComponentMut(entity, Spawner) orelse continue;
            if (!spawner.started) {
                spawner.started = true;
                spawner.burst_left = if (spawner.enabled) @min(spawner.burst, max_burst) else 0;
            }
            break :blk spawner.burst_left;
        };
        if (wanted > 0) {
            const share = @min(wanted, burst_budget);
            const made = makeMany(ctx, entity, share, ctx.world.getComponent(entity, Spawner).?.burst_next);
            burst_budget -= made.count;
            if (ctx.world.getComponentMut(entity, Spawner)) |spawner| {
                // A copy that could not be made is not waited for.
                spawner.burst_left = if (made.count < share) 0 else spawner.burst_left - made.count;
                spawner.burst_next +%= made.count;
            }
            if (made.first) |first| ctx.bus.emitAbout(.spawned, entity, first, @floatFromInt(made.count));
            // The clock starts once the burst is all made.
            continue;
        }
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

/// Make copies right now and run its `spawned` rows immediately — the
/// `spawn_now` op and the reaction that means "make one". A spawner with a
/// burst makes the whole burst again (one `spawned` event: `other` is its
/// first copy, the number how many); one without makes one copy, inside its
/// caps. Returns the first new entity, or null when there is no template,
/// the caps are full, or the world could not grow.
pub fn spawnNow(ctx: *reactions.Context, entity: Entity) ?Entity {
    countAliveFor(ctx.world, entity);
    const settings = ctx.world.getComponent(entity, Spawner) orelse return null;
    var made: Made = .{};
    if (settings.burst > 0) {
        made = makeMany(ctx, entity, @min(settings.burst, max_burst), settings.made);
    } else if (spawnOne(ctx, entity)) |one| {
        made = .{ .first = one, .count = 1 };
    }
    const first = made.first orelse return null;
    // A verb happens when it is called, so the event is delivered here rather
    // than queued for the next drain.
    var event = event_bus.Event{ .kind = .spawned, .source = entity, .other = first, .number = if (made.count > 1) @floatFromInt(made.count) else 0 };
    if (ctx.watch) |watch| watch.call(watch.ctx, &event);
    reactions.runFor(ctx, &event);
    return first;
}

/// What a run of copies made: the first, and how many.
pub const Made = struct { first: ?Entity = null, count: u32 = 0 };

/// Called for each copy `unpack` makes.
pub const EachCopy = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, copy: Entity) void,
};

/// **The burst as ordinary entities** (`unpack_spawner`): the copies Play
/// would make, made now where the editor draws them, without the marker, so
/// they are saved and edited like anything else; the spawner's `burst` goes
/// to 0 so Play does not make them again. No events: nothing happened in a
/// game. `each` sees every copy before it loses its marker (the ops layer
/// puts it in the spawner's scene).
pub fn unpack(ctx: *reactions.Context, entity: Entity, each: ?EachCopy) Made {
    const settings = ctx.world.getComponent(entity, Spawner) orelse return .{};
    const wanted = @min(settings.burst, max_burst);
    const before = settings.made;
    const made = makeMany(ctx, entity, wanted, 0);
    // Unmarked, they are the scene's own.
    unmark(ctx.world, entity, each);
    if (ctx.world.getComponentMut(entity, Spawner)) |spawner| {
        spawner.burst = 0;
        spawner.made = before;
        spawner.alive_count = 0;
    }
    return made;
}

/// Take the marker off every copy of `spawner`: they become ordinary
/// entities the scene saves (`unpack`, and a copy `spawn_now` makes while
/// the editor is stopped). `each` sees every one first.
pub fn unmark(world: *World, spawner: Entity, each: ?EachCopy) void {
    var index: usize = 0;
    while (index < world.entitiesWith(SpawnCopy).len) {
        const copy = world.entitiesWith(SpawnCopy)[index];
        const marker = world.getComponent(copy, SpawnCopy).?;
        if (marker.spawner == spawner) {
            if (each) |hook| hook.call(hook.ctx, copy);
            world.removeComponent(copy, SpawnCopy);
            continue;
        }
        index += 1;
    }
}
/// `wanted` copies in a row, past the clock's caps (a burst is what it says),
/// stopping at `max_copies` alive or when one cannot be made.
fn makeMany(ctx: *reactions.Context, entity: Entity, wanted: u32, first_index: u32) Made {
    var result: Made = .{};
    while (result.count < wanted) {
        const settings = ctx.world.getComponent(entity, Spawner) orelse break;
        if (settings.alive_count >= max_copies) break;
        const made = makeCopy(ctx, entity, first_index +% result.count) orelse break;
        if (result.first == null) result.first = made;
        result.count += 1;
    }
    return result;
}

/// One copy for the clock, inside its caps, with no events.
fn spawnOne(ctx: *reactions.Context, entity: Entity) ?Entity {
    const settings = ctx.world.getComponent(entity, Spawner) orelse return null;
    if (settings.count != 0 and settings.made >= settings.count) return null;
    const cap = @min(settings.max_alive, max_copies);
    if (cap == 0 or settings.alive_count >= cap) return null;
    return makeCopy(ctx, entity, settings.made);
}

/// The copy itself: the template copied, put on its point, varied, marked.
fn makeCopy(ctx: *reactions.Context, entity: Entity, index: u32) ?Entity {
    const world = ctx.world;
    const registry = ctx.registry;
    const settings = (world.getComponent(entity, Spawner) orelse return null).*;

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
    const seed = settings.seedFor(entity);
    if (world.getComponent(entity, Transform)) |at| {
        const here = at.position;
        if (world.getComponentMut(made, Transform)) |transform| {
            const position = layout.startPosition(here, settings.layoutSettings(), seed, index);
            transform.position = .{ position[0], position[1], position[2], transform.position[3] };
        }
    }
    var marker: SpawnCopy = .{ .spawner = entity, .index = index };
    vary(world, registry, made, &settings, seed, index, &marker);
    if (settings.lifetime > 0) {
        world.setComponent(made, lifetime_mod.Lifetime, .{ .seconds = settings.lifetime }) catch {};
    }
    world.setComponent(made, SpawnCopy, marker) catch {};

    const spawner = world.getComponentMut(entity, Spawner) orelse return made;
    spawner.made +%= 1;
    spawner.alive_count +|= 1;
    return made;
}

/// Give copy `index` its own value of every variation row's field. A row
/// that names nothing it can vary is skipped (the ops layer refuses one; a
/// hand-written file may still hold one).
fn vary(world: *World, registry: *const reactions.ComponentRegistry, made: Entity, settings: *const Spawner, seed: u64, index: u32, marker: *SpawnCopy) void {
    for (settings.variationRows(), 0..) |*row, row_index| {
        var reason: layout.Reason = .{};
        const target = layout.resolveTarget(registry, row.getField(), &reason) orelse continue;
        const lanes = layout.draw(seed, index, row_index, row);
        switch (target) {
            .velocity => {
                marker.velocity = .{ lanes[0], lanes[1], lanes[2], 0 };
                marker.launch = true;
            },
            .field => |field| {
                const bytes = world.ensureComponentByMeta(made, field.meta) catch continue;
                layout.write(bytes, field.descriptor, lanes);
            },
        }
    }
}

/// Every spawner's `alive_count`, counted from the copies' markers: one pass
/// over the copies, whatever the number.
fn countAlive(world: *World) void {
    for (world.entitiesWith(Spawner)) |entity| {
        if (world.getComponentMut(entity, Spawner)) |spawner| spawner.alive_count = 0;
    }
    for (world.entitiesWith(SpawnCopy)) |copy| {
        const marker = world.getComponent(copy, SpawnCopy) orelse continue;
        if (world.getComponentMut(marker.spawner, Spawner)) |spawner| spawner.alive_count +|= 1;
    }
}

/// One spawner's `alive_count`, counted from the markers.
fn countAliveFor(world: *World, entity: Entity) void {
    const spawner = world.getComponentMut(entity, Spawner) orelse return;
    spawner.alive_count = copiesOf(world, entity);
}

/// How many copies of `spawner` are alive.
pub fn copiesOf(world: *const World, spawner: Entity) u32 {
    var total: u32 = 0;
    for (world.entitiesWith(SpawnCopy)) |copy| {
        const marker = world.getComponent(copy, SpawnCopy) orelse continue;
        if (marker.spawner == spawner) total +|= 1;
    }
    return total;
}

/// One of `spawner`'s live copies (the first in the markers' order), or null.
pub fn firstCopy(world: *const World, spawner: Entity) ?Entity {
    for (world.entitiesWith(SpawnCopy)) |copy| {
        const marker = world.getComponent(copy, SpawnCopy) orelse continue;
        if (marker.spawner == spawner) return copy;
    }
    return null;
}

/// The spawner that made `entity`, when it is a live copy's root.
pub fn spawnerOf(world: *const World, entity: Entity) ?Entity {
    const marker = world.getComponent(entity, SpawnCopy) orelse return null;
    if (!world.hasComponent(marker.spawner, Spawner)) return null;
    return marker.spawner;
}

/// **How many copies the editor shows for `entity`**: the burst still to
/// come while it has not started (stopped, the copies are drawn, not made),
/// the copies alive once it has. 0 for an entity with no Spawner.
pub fn shownCopies(world: *const World, entity: Entity) u32 {
    const spawner = world.getComponent(entity, Spawner) orelse return 0;
    if (!spawner.started) return if (spawner.enabled) @min(spawner.burst, max_burst) else 0;
    return copiesOf(world, entity);
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("spawner_layout.zig");
    _ = @import("spawner_tests.zig");
}
