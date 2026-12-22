//! **Volumes set into a landscape** (docs/PROCGEN.md → "A volume set into a
//! height map"): which square of which height map a `TerrainVolume` with
//! `cuts_terrain` is the ground of, and the window its chunks are built in.
//!
//! - **From the components alone.** The terrain is the lowest entity with a height
//!   map whose square the volume's middle is over, and the opening follows from
//!   the two transforms and the volume's size: the same on every machine.
//! - **Turned as the terrain, and not scaled**: the volume's cells lie on the
//!   map's samples. Whatever cannot be set in stands as a volume of its own, and
//!   the log says why, once.
//! - **One square, one ground.** Of two volumes whose squares overlap the lower
//!   entity has it.
//! - **Made when something changed.** A window copies the samples it covers, so
//!   the one an instance has is kept while its place is the same.
const std = @import("std");
const zm = @import("zmath");
const ops_mod = @import("ops.zig");
const planet = @import("../procgen/planet.zig");
const terrain_window = @import("../procgen/terrain_window.zig");
const window_ground = @import("../procgen/window_ground.zig");
const window_place = @import("../procgen/window_place.zig");
const height_terrain_ops = @import("height_terrain_ops.zig");
const components = @import("../components/mod.zig");
const height_map = @import("../terrain/height_map.zig");
const opening_mod = @import("../terrain/opening.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const log = @import("../util/log.zig").scoped(.procgen);

const Session = ops_mod.Session;
const Entity = @import("api.zig").Entity;
const Allocator = std.mem.Allocator;
const Terrain = components.Terrain;
const TerrainVolume = components.TerrainVolume;
const Window = terrain_window.Window;
const Opening = opening_mod.Opening;
const Why = window_place.Why;

/// Plain rock: what a volume without a graph is made of in a landscape.
pub const rock_json =
    \\{"surface": "level", "nodes": [{"name": "level", "kind": "constant", "value": 0}]}
;

pub const State = struct {
    /// Why a volume is not set in, for those the log has told.
    told: std.AutoHashMapUnmanaged(Entity, Why) = .empty,
    /// The volumes that ask to be, lowest first, and the squares given to those
    /// before in this look over them.
    asking: std.ArrayList(Entity) = .empty,
    taken: std.ArrayList(Taken) = .empty,
    /// Looks over the volumes since the start: what a test counts.
    looks: u64 = 0,

    const Taken = struct { terrain: Entity, opening: Opening };

    pub fn deinit(self: *State, allocator: Allocator) void {
        self.told.deinit(allocator);
        self.asking.deinit(allocator);
        self.taken.deinit(allocator);
        self.* = undefined;
    }
};

/// What becomes of a volume with `cuts_terrain`.
pub const Answer = union(enum) {
    /// It stands by itself (the log says why).
    alone,
    /// Its landscape is still being read: whatever there is of it stays.
    waits,
    set: Set,
};

/// A volume's window: the one its instance has, or one just made for it.
pub const Set = struct {
    window: *Window,
    terrain: Entity,
    made: bool,

    /// Nobody took it.
    pub fn drop(self: Set) void {
        if (self.made) self.window.destroy();
    }

    /// `instance` is what this window would make of it: its own is as good.
    pub fn adopt(self: Set, instance: *planet.Instance) void {
        instance.terrain = self.terrain;
        if (!self.made) return;
        if (instance.window) |window| window.place = self.window.place;
        self.window.destroy();
    }
};

/// Begin a look over the volumes that ask to be set in, lowest entity first:
/// each is to be settled once, in that order.
pub fn begin(session: *Session) []const Entity {
    const state = &session.procgen.windows;
    const allocator = session.allocator;
    state.asking.clearRetainingCapacity();
    state.taken.clearRetainingCapacity();
    state.looks += 1;
    for (session.world.entitiesWith(TerrainVolume)) |entity| {
        const volume = session.world.getComponent(entity, TerrainVolume) orelse continue;
        if (!volume.cuts_terrain or session.world.hasComponent(entity, components.Planet)) continue;
        state.asking.append(allocator, entity) catch break;
    }
    std.mem.sort(Entity, state.asking.items, {}, std.sort.asc(Entity));
    return state.asking.items;
}

/// Set the volume of `entity` into its landscape. `spec` is what it is by itself.
pub fn settle(session: *Session, entity: Entity, spec: planet.Spec) Answer {
    const state = &session.procgen.windows;
    const allocator = session.allocator;
    const found = switch (placeOf(session, entity, spec)) {
        .waits => return .waits,
        .refused => |why| return refuse(session, entity, why),
        .found => |found| found,
    };
    var beside: usize = 0;
    for (state.taken.items) |taken| {
        if (taken.terrain != found.terrain) continue;
        if (taken.opening.overlaps(found.place.opening)) return refuse(session, entity, .overlaps);
        beside += 1;
    }
    if (beside == opening_mod.most_openings) return refuse(session, entity, .many);
    state.taken.append(allocator, .{ .terrain = found.terrain, .opening = found.place.opening }) catch return refuse(session, entity, .memory);
    _ = state.told.remove(entity);
    if (session.procgen.registry.get(entity)) |instance| if (instance.window) |window| {
        if (window.place.same(found.place)) return .{ .set = .{ .window = window, .terrain = found.terrain, .made = false } };
    };
    const window = Window.create(session.procgen.registry.allocator, found.map, found.place) catch return refuse(session, entity, .memory);
    return .{ .set = .{ .window = window, .terrain = found.terrain, .made = true } };
}

fn refuse(session: *Session, entity: Entity, why: Why) Answer {
    const slot = session.procgen.windows.told.getOrPut(session.allocator, entity) catch return .alone;
    if (!slot.found_existing or slot.value_ptr.* != why) log.warn("entity {d}: cuts_terrain, but {s}; it stands as a volume of its own", .{ entity, why.text() });
    slot.value_ptr.* = why;
    return .alone;
}

const Found = struct { terrain: Entity, map: *const height_map.HeightMap, place: terrain_window.Place };
const Where = union(enum) { waits, refused: Why, found: Found };

fn placeOf(session: *Session, entity: Entity, spec: planet.Spec) Where {
    const world = &session.world;
    const volume = hierarchy.worldTransform(world, entity);
    var best: ?Entity = null;
    var under: height_terrain_ops.Standing = .none;
    var offset: [3]f32 = undefined;
    for (world.entitiesWith(Terrain)) |candidate| {
        if (best) |before| if (before < candidate) continue;
        const terrain = world.getComponent(candidate, Terrain) orelse continue;
        const standing = height_terrain_ops.standingOf(session, terrain);
        if (standing == .none) continue;
        offset = window_place.over(volume, hierarchy.worldTransform(world, candidate), terrain) orelse continue;
        best = candidate;
        under = standing;
    }
    const terrain_entity = best orelse return .{ .refused = .nothing_under };
    const handle = switch (under) {
        .none => unreachable,
        .reading => return .waits,
        .map => |handle| handle,
    };
    const terrain = world.getComponent(terrain_entity, Terrain).?;
    const ground = hierarchy.worldTransform(world, terrain_entity);
    if (window_place.refusal(volume, ground)) |why| return .{ .refused = why };
    const wide = ground.scale[0];

    const scale = height_map.Scale.of(terrain.size, terrain.height);
    const step = scale.step(handle.map) * wide;
    const corner = [2]f32{ -scale.size * 0.5 * wide - offset[0], -scale.size * 0.5 * wide - offset[2] };
    const opening = Opening.over(handle.map.quads(), .{ -corner[0] / step, -corner[1] / step }, .{ spec.size[0] / step, spec.size[2] / step }) orelse return .{ .refused = .small_map };
    return .{ .found = .{ .terrain = terrain_entity, .map = handle.map, .place = .{
        .map = handle.id,
        .opening = opening,
        .corner = corner,
        .step = step,
        .unit = scale.unit() * ground.scale[1],
        .lift = -offset[1],
        .height = spec.size[1],
        .resolution = spec.resolution,
        .cell = spec.volumeCell(),
    } } };
}

/// The topmost ground in the world and the way it faces.
pub const Ground = @import("../scripting/runtime.zig").ScriptRuntime.HeightMapHook.Ground;

/// The ground of `terrain` at a place of it, in its own metres, where a volume is
/// set into it, with all that was dug and heaped there; null where the map says it.
/// Every instance is there (`procgen_ops.needInstances`).
pub fn groundAt(session: *Session, terrain: Entity, x: f32, z: f32) ?Ground {
    const component = session.world.getComponent(terrain, Terrain) orelse return null;
    const part = window_ground.partOf(.of(component.size, component.height), .{ x, z });
    const spot = window_ground.spotAt(&session.procgen.registry, terrain, part[0], part[1]) orelse return null;
    const top = window_ground.topAt(spot);
    const transform = hierarchy.worldTransform(&session.world, spot.instance.entity);
    const at = zm.rotate(transform.rotation, zm.f32x4(spot.x, top.height, spot.z, 0));
    const normal = zm.rotate(transform.rotation, zm.f32x4(top.normal[0], top.normal[1], top.normal[2], 0));
    return .{ .height = at[1] + transform.position[1], .normal = .{ normal[0], normal[1], normal[2] } };
}

test {
    _ = @import("terrain_window_ops_tests.zig");
}
