//! **The ground of a `Planet` or a `TerrainVolume`, solid** (docs/PROCGEN.md →
//! "Collision"): which of their chunks stand in the physics world, and when.
//!
//! **No clock in it.** A chunk is meshed when the frame's budget gets to it,
//! and that is another frame on another machine. So a game is never shown one
//! come: while it runs, its ground is exactly the chunks its own camera wants on
//! the tick, and one that does not stand yet is stood up before anything can
//! tell. Before a step, every chunk something moving may touch; before a ray, a
//! cast or an overlap looks, every chunk on its way. The others follow nearest
//! first, `per_tick` a tick, so that a question asked later seldom waits.
//!
//! **Bodies come from the tick alone**, in the order of their keys, never from
//! the frame around it: Jolt settles a tie between two contacts by the numbers
//! of their bodies, so a number handed out early is another game.
//!
//! - A chunk meshed again to the same triangles keeps its body: only a dig
//!   changes them, and the cache forgetting a chunk is the clock's doing.
//! - A `seamless` world is solid where it is drawn: its ground is the leaves the
//!   camera wants, joined to each other (`chunk_join.Cover`). When one beside a
//!   chunk that stands gives way to a finer or a coarser one, that chunk is
//!   `stale`: it stands as it was, among the `missing`, until something could
//!   tell or its turn comes.
//! - A Stop, a loaded save and a moved origin empty the physics world. The
//!   shapes are kept here, and stand again without being made again.
//! - What sleeps where the ground is dug or filled wakes with it.
//! - While stopped nothing is simulated: what the frame draws is solid, for the
//!   editor and for a console's ray, and the first tick begins with a physics
//!   world that never saw it.
const std = @import("std");
const zm = @import("zmath");
const ops_mod = @import("ops.zig");
const planet = @import("../procgen/planet.zig");
const chunk_world = @import("../procgen/chunk_world.zig");
const chunk_join = @import("../procgen/chunk_join.zig");
const edits_mod = @import("../procgen/edits.zig");
const physics = @import("../physics/physics.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const jobs = @import("../util/jobs.zig");
const log = @import("../util/log.zig").scoped(.procgen);

const Session = ops_mod.Session;
const Entity = @import("api.zig").Entity;
const Allocator = std.mem.Allocator;
const ChunkKey = planet.ChunkKey;
const Box = edits_mod.Box;
const Error = error{OutOfMemory};

/// How far from the camera ground stands on the tick that wants it, in finest
/// chunk sizes: what the game stands on, made in one go.
pub const reach_chunks: f32 = 2;
/// The chunks further off that are stood up each tick, though nothing asked.
pub const per_tick: usize = 4;
/// What reaches further than a body's own box: a wheel on its suspension, a
/// character's step down.
const moving_margin: f32 = 3;

/// The Session's voxel ground.
pub const State = struct {
    grounds: std.AutoArrayHashMapUnmanaged(Entity, Ground) = .empty,
    /// Bodies stand from while the game was stopped.
    looked: bool = false,
    warned_2d: bool = false,
    warned_scale: bool = false,
    warned_full: bool = false,
    /// Shapes made since the start: what a test counts.
    shapes_made: u64 = 0,

    /// Before the physics world goes: the shapes are its own.
    pub fn deinit(self: *State, allocator: Allocator) void {
        for (self.grounds.values()) |*ground| ground.deinit(allocator);
        self.grounds.deinit(allocator);
        self.* = undefined;
    }

    /// How many bodies `entity`'s chunks stand as.
    pub fn bodyCount(self: *const State, entity: Entity) u32 {
        const ground = self.grounds.getPtr(entity) orelse return 0;
        var count: u32 = 0;
        var solids = ground.solids.valueIterator();
        while (solids.next()) |solid| count += @intFromBool(solid.stands and solid.mesh != null);
        return count;
    }
};

/// The ground of one entity.
const Ground = struct {
    entity: Entity,
    /// The instance it is the ground of.
    serial: u64,
    position: [3]f32,
    rotation: [4]f32,
    /// What was made solid of what is wanted, by chunk key.
    solids: std.AutoHashMapUnmanaged(u64, Solid) = .empty,
    /// The chunks wanted that do not stand as they should, nearest to the camera
    /// first.
    missing: std.MultiArrayList(Missing) = .empty,
    /// Which chunks it is made of, which list of them it was last matched to,
    /// and the chunk world's `revision` and `lists` then.
    chosen: Chosen = .wanted,
    choice: u64 = never,
    revision: u64 = never,
    list: u64 = never,
    /// How often it had been dug or filled when what slept on it was last woken.
    changes: u64 = 0,

    const never = std.math.maxInt(u64);

    fn deinit(self: *Ground, allocator: Allocator) void {
        var solids = self.solids.valueIterator();
        while (solids.next()) |solid| if (solid.mesh) |mesh| mesh.release();
        self.solids.deinit(allocator);
        self.missing.deinit(allocator);
    }

    const Missing = struct {
        key: ChunkKey,
        /// How far from the camera it was when it was listed.
        away: f32,
        /// Where its triangles may be, in its world's own space: every query asks.
        box: Box,
    };

    /// Nearest first, and what is as near in key order.
    const NearestFirst = struct {
        keys: []const ChunkKey,
        away: []const f32,

        pub fn lessThan(order: NearestFirst, one: usize, other: usize) bool {
            if (order.away[one] != order.away[other]) return order.away[one] < order.away[other];
            return ChunkKey.lessThan({}, order.keys[one], order.keys[other]);
        }
    };

    fn stands(self: *const Ground, key: ChunkKey) bool {
        const solid = self.solids.getPtr(key.pack()) orelse return false;
        return solid.stands and !solid.stale;
    }

    /// A box of its own space where it stands: one of the world about it.
    fn placed(self: *const Ground, local: Box) Box {
        const half = [3]f32{ (local.max[0] - local.min[0]) * 0.5, (local.max[1] - local.min[1]) * 0.5, (local.max[2] - local.min[2]) * 0.5 };
        const middle = zm.rotate(self.rotation, zm.f32x4(local.min[0] + half[0], local.min[1] + half[1], local.min[2] + half[2], 0));
        const side_x = zm.rotate(self.rotation, zm.f32x4(half[0], 0, 0, 0));
        const side_y = zm.rotate(self.rotation, zm.f32x4(0, half[1], 0, 0));
        const side_z = zm.rotate(self.rotation, zm.f32x4(0, 0, half[2], 0));
        const across = @abs(side_x) + @abs(side_y) + @abs(side_z);
        var box: Box = undefined;
        inline for (0..3) |axis| {
            box.min[axis] = self.position[axis] + middle[axis] - across[axis];
            box.max[axis] = self.position[axis] + middle[axis] + across[axis];
        }
        return box;
    }
};

/// A chunk's box in its world's own space, with what its triangles may reach
/// past it.
fn grown(world: *const planet.ChunkWorld, key: ChunkKey) Box {
    var box = world.chunkBox(key);
    var past = chunk_join.Cover.reachOf(world, key);
    // Against a side of a window it ends on the map's samples: the nearest are up
    // to a step past it, and as high as the map goes there.
    if (world.currentSpec().window) |window| if (window.atFace(key)) {
        const ground = window.rangeOf(key);
        past = @max(past, window.step);
        box.min[1] = @min(box.min[1], ground.low);
        box.max[1] = @max(box.max[1], ground.high);
    };
    for (0..3) |axis| {
        box.min[axis] -= past;
        box.max[axis] += past;
    }
    return box;
}

/// A chunk that was made solid.
const Solid = struct {
    /// The chunk's build it was last compared with, what it was joined to then
    /// in a seamless world, and that mesh's digest.
    version: u32,
    joined_as: u64 = 0,
    digest: u64,
    /// Null for a chunk with no surface.
    mesh: ?physics.GroundMesh,
    /// It counts as ground now: its body, if it has a mesh, is in the world.
    stands: bool,
    /// What it is joined to is another since.
    stale: bool = false,
};

fn stateOf(session: *Session) *State {
    return &session.procgen.ground;
}

/// The 3D simulation, or null with one warning for a 2D project.
fn simulationOf(session: *Session) ?*physics.PhysicsWorld {
    const simulation = session.physics orelse return null;
    if (simulation.engine() == .three_d) return simulation;
    const state = stateOf(session);
    if (!state.warned_2d) {
        var instances = session.procgen.registry.iterator();
        while (instances.next()) |entry| if (entry.*.collision) {
            state.warned_2d = true;
            log.warn("entity {d}: a Planet or TerrainVolume has no collision in a 2D project (Box2D has no mesh bodies)", .{entry.*.entity});
            break;
        };
    }
    return null;
}

// ─── The doors ─────────────────────────────────────────────────────────────

/// From the tick, before anything else of it: a run begins with a physics world
/// that holds nothing from the look around before it.
pub fn beginTick(session: *Session) void {
    const state = stateOf(session);
    if (!state.looked) return;
    state.looked = false;
    const simulation = session.physics orelse return;
    simulation.reset();
    session.procgen.bodies_stale = true;
}

/// From the tick, once every instance wants what the game's camera asks for:
/// its ground is that. Answers whether there is any: `reach` and `beforeStep` are to
/// be called then, so that whatever asks the physics world finds the ground there.
pub fn tick(session: *Session) bool {
    const state = stateOf(session);
    if (session.procgen.registry.count() == 0 and state.grounds.count() == 0) return false;
    const simulation = simulationOf(session) orelse return false;
    match(session, simulation, .wanted) catch {
        outOfMemory();
        return true;
    };
    standNear(session, simulation) catch outOfMemory();
    return true;
}

/// What the game stands on, and the next few of the rest.
fn standNear(session: *Session, simulation: *physics.PhysicsWorld) Error!void {
    const state = stateOf(session);
    for (state.grounds.values()) |*ground| {
        const instance = session.procgen.registry.get(ground.entity) orelse continue;
        const world = &instance.world;
        const missing = ground.missing.items(.key);
        const near = reach_chunks * world.chunkSize(0);
        var count: usize = 0;
        while (count < missing.len and chunk_world.distanceToBox(world.camera, world.chunkBox(missing[count])) <= near) count += 1;
        try stand(session, simulation, instance, ground, missing[0..@min(count + per_tick, missing.len)]);
    }
}

/// From the middle of a tick: what is wanted is other ground than `tick` knew
/// (`held_ground_ops.zig`). Whatever asks from here on finds that.
pub fn wantedAgain(session: *Session) void {
    const simulation = simulationOf(session) orelse return;
    match(session, simulation, .wanted) catch return outOfMemory();
}

/// While stopped: what is drawn is solid.
pub fn look(session: *Session) void {
    const state = stateOf(session);
    if (session.procgen.registry.count() == 0 and state.grounds.count() == 0) return;
    const simulation = simulationOf(session) orelse return;
    match(session, simulation, .visible) catch return outOfMemory();
    for (state.grounds.values()) |*ground| {
        const instance = session.procgen.registry.get(ground.entity) orelse continue;
        stand(session, simulation, instance, ground, ground.missing.items(.key)) catch return outOfMemory();
        if (ground.solids.count() > 0) state.looked = true;
    }
}

/// A chunk was built or dropped by a dig, a loaded log or a peer's: the ground
/// that stands is what the chunks are now.
pub fn refresh(session: *Session) void {
    const state = stateOf(session);
    if (state.grounds.count() == 0) return;
    const simulation = simulationOf(session) orelse return;
    for (state.grounds.values()) |*ground| {
        const instance = session.procgen.registry.get(ground.entity) orelse continue;
        if (instance.serial != ground.serial) continue;
        // An edit can have a seamless world want leaves it did not.
        const settled = if (instance.world.currentSpec().seamless and ground.choice != Ground.never)
            follow(session, simulation, instance, ground)
        else
            renew(session, simulation, instance, ground);
        settled catch return outOfMemory();
        rouse(simulation, instance, ground);
    }
}

/// Every body went with the physics world they were in. The shapes stay.
pub fn fell(session: *Session) void {
    for (stateOf(session).grounds.values()) |*ground| {
        var solids = ground.solids.valueIterator();
        while (solids.next()) |solid| solid.stands = false;
        ground.choice = Ground.never;
    }
}

/// The physics world goes for good: the shapes with it.
pub fn forget(session: *Session) void {
    const state = stateOf(session);
    for (state.grounds.values()) |*ground| {
        if (session.procgen.registry.get(ground.entity)) |instance| if (instance.serial == ground.serial) {
            var solids = ground.solids.keyIterator();
            while (solids.next()) |packed_key| instance.world.hold(ChunkKey.unpack(packed_key.*), false);
        };
        ground.deinit(session.allocator);
    }
    state.grounds.clearRetainingCapacity();
}

/// After `fell` in the middle of a tick, once the entities are where they
/// belong: what stood stands again.
pub fn standAgain(session: *Session) void {
    const state = stateOf(session);
    if (state.grounds.count() == 0) return;
    const simulation = simulationOf(session) orelse return;
    for (state.grounds.values()) |*ground| {
        const instance = session.procgen.registry.get(ground.entity) orelse continue;
        if (instance.serial != ground.serial) continue;
        _ = place(session, ground);
        standKept(session, simulation, instance, ground) catch return outOfMemory();
    }
}

fn outOfMemory() void {
    log.warn("the ground's collision ran out of memory; some of it is not solid", .{});
}

// ─── What the simulation asks ──────────────────────────────────────────────

/// The chunks along `sweep`, before a query looks there.
pub fn reach(session: *Session, sweep: physics.Sweep) void {
    const simulation = simulationOf(session) orelse return;
    for (stateOf(session).grounds.values()) |*ground| {
        if (ground.missing.len == 0) continue;
        const instance = session.procgen.registry.get(ground.entity) orelse continue;
        if (instance.serial != ground.serial) continue;
        const local = localSweep(ground, sweep);
        var asked: std.ArrayList(ChunkKey) = .empty;
        defer asked.deinit(session.allocator);
        for (ground.missing.items(.key), ground.missing.items(.box)) |key, *box| {
            if (!local.meets(box.min, box.max)) continue;
            asked.append(session.allocator, key) catch return outOfMemory();
        }
        stand(session, simulation, instance, ground, asked.items) catch return outOfMemory();
    }
}

/// The chunks something may move onto in the next `dt` seconds.
pub fn beforeStep(session: *Session, dt: f32) void {
    const simulation = simulationOf(session) orelse return;
    for (stateOf(session).grounds.values()) |*ground| {
        if (ground.missing.len == 0) continue;
        const instance = session.procgen.registry.get(ground.entity) orelse continue;
        var asked: std.ArrayList(ChunkKey) = .empty;
        defer asked.deinit(session.allocator);
        for (ground.missing.items(.key), ground.missing.items(.box)) |key, local| {
            const box = ground.placed(local);
            if (!simulation.movingNear(box.min, box.max, dt, moving_margin)) continue;
            asked.append(session.allocator, key) catch return outOfMemory();
        }
        stand(session, simulation, instance, ground, asked.items) catch return outOfMemory();
    }
}

/// A world sweep in the space the chunks are in.
fn localSweep(ground: *const Ground, sweep: physics.Sweep) physics.Sweep {
    const back = zm.conjugate(ground.rotation);
    const from = zm.rotate(back, zm.f32x4(sweep.from[0] - ground.position[0], sweep.from[1] - ground.position[1], sweep.from[2] - ground.position[2], 0));
    const along = zm.rotate(back, zm.f32x4(sweep.along[0], sweep.along[1], sweep.along[2], 0));
    return .{ .from = .{ from[0], from[1], from[2] }, .along = .{ along[0], along[1], along[2] }, .grow = sweep.grow };
}

// ─── Matching the ground to the chunks ─────────────────────────────────────

/// Which chunks are ground: what the last camera asked for, or what is drawn
/// (those, and what stands in for one still to come).
const Chosen = enum { wanted, visible };

/// Every instance that collides has a ground, in entity order, holding what is
/// `chosen` and nothing else; what is not made yet is in `missing`.
fn match(session: *Session, simulation: *physics.PhysicsWorld, chosen: Chosen) Error!void {
    const state = stateOf(session);
    const allocator = session.allocator;
    const registry = &session.procgen.registry;
    // What lost its instance, or got another, takes its bodies along.
    var index = state.grounds.count();
    while (index > 0) {
        index -= 1;
        const ground = &state.grounds.values()[index];
        if (registry.get(ground.entity)) |instance| {
            if (instance.collision and instance.serial == ground.serial) continue;
            try clear(session, simulation, instance, ground);
        } else try clear(session, simulation, null, ground);
        ground.deinit(allocator);
        state.grounds.orderedRemoveAt(index);
    }
    var instances = registry.iterator();
    var added = false;
    while (instances.next()) |entry| {
        const instance = entry.*;
        if (!instance.collision or state.grounds.contains(instance.entity)) continue;
        const at = placeOf(session, instance.entity);
        try state.grounds.put(allocator, instance.entity, .{ .entity = instance.entity, .serial = instance.serial, .position = at.position, .rotation = at.rotation, .changes = instance.world.changes.count });
        added = true;
    }
    if (added) state.grounds.sort(ByEntity{ .entities = state.grounds.keys() });
    for (state.grounds.values()) |*ground| {
        const instance = registry.get(ground.entity) orelse continue;
        if (place(session, ground)) moveBodies(simulation, ground);
        ground.chosen = chosen;
        if (!instance.world.currentSpec().seamless) try renew(session, simulation, instance, ground);
        try follow(session, simulation, instance, ground);
        rouse(simulation, instance, ground);
    }
}

/// Wake what sleeps where the ground was dug or filled since the last look: nothing
/// else tells a body at rest that what it lies on is gone. Ground that came or went
/// with its level of detail wakes nothing.
fn rouse(simulation: *physics.PhysicsWorld, instance: *const planet.Instance, ground: *Ground) void {
    const changes = &instance.world.changes;
    var held: [chunk_world.Changes.kept]Box = undefined;
    for (changes.since(ground.changes, &held)) |changed| {
        var box = changed;
        for (&box.min, &box.max) |*low, *high| {
            // It may be everywhere, which has no middle.
            low.* = @max(low.* - 0.1, -1e9);
            high.* = @min(high.* + 0.1, 1e9);
        }
        const at = ground.placed(box);
        simulation.wakeIn(at.min, at.max);
    }
    ground.changes = changes.count;
}

const ByEntity = struct {
    entities: []const Entity,

    pub fn lessThan(self: ByEntity, a: usize, b: usize) bool {
        return self.entities[a] < self.entities[b];
    }
};

const Place = struct { position: [3]f32, rotation: [4]f32 };

fn placeOf(session: *Session, entity: Entity) Place {
    const state = stateOf(session);
    const transform = hierarchy.worldTransform(&session.world, entity);
    if (!state.warned_scale and (@abs(transform.scale[0] - 1) > 1e-4 or @abs(transform.scale[1] - 1) > 1e-4 or @abs(transform.scale[2] - 1) > 1e-4)) {
        state.warned_scale = true;
        log.warn("entity {d}: a scaled Planet or TerrainVolume collides at scale 1; use radius or size instead", .{entity});
    }
    return .{
        .position = .{ transform.position[0], transform.position[1], transform.position[2] },
        .rotation = .{ transform.rotation[0], transform.rotation[1], transform.rotation[2], transform.rotation[3] },
    };
}

/// Take where the entity is now. Answers whether it moved.
fn place(session: *Session, ground: *Ground) bool {
    const at = placeOf(session, ground.entity);
    if (std.meta.eql(ground.position, at.position) and std.meta.eql(ground.rotation, at.rotation)) return false;
    ground.position = at.position;
    ground.rotation = at.rotation;
    return true;
}

fn moveBodies(simulation: *physics.PhysicsWorld, ground: *const Ground) void {
    var solids = ground.solids.iterator();
    while (solids.next()) |entry| {
        if (!entry.value_ptr.stands or entry.value_ptr.mesh == null) continue;
        simulation.moveStaticMesh(bodyKey(ground.entity, entry.key_ptr.*), ground.position, ground.rotation);
    }
}

/// Take down what is not chosen any more, and list what is and does not stand.
fn follow(session: *Session, simulation: *physics.PhysicsWorld, instance: *planet.Instance, ground: *Ground) Error!void {
    // Without the memory for all of it, all of it again on the next tick.
    errdefer ground.choice = Ground.never;
    const world = &instance.world;
    const seamless = world.currentSpec().seamless;
    // The same walk of the octree wants the same leaves, and the same settling
    // draws the same ones.
    const choice = switch (ground.chosen) {
        .wanted => world.choices * 2,
        .visible => world.settlings * 2 + 1,
    };
    if (choice == ground.choice) {
        if (seamless and try rejoin(session, simulation, instance, ground)) try listMissing(session, world, ground);
        return;
    }
    ground.choice = choice;
    const keys = switch (ground.chosen) {
        .wanted => world.wantedChunks(),
        .visible => world.visibleChunks(),
    };
    const allocator = session.allocator;
    var gone: std.ArrayList(u64) = .empty;
    defer gone.deinit(allocator);
    var solids = ground.solids.keyIterator();
    while (solids.next()) |packed_key| {
        if (!holds(keys, packed_key.*)) try gone.append(allocator, packed_key.*);
    }
    takeDown(simulation, instance, ground, gone.items);
    if (seamless) _ = try rejoin(session, simulation, instance, ground);
    try listMissing(session, world, ground);
}

/// What is chosen and does not stand as it should, nearest to the camera first.
fn listMissing(session: *Session, world: *const planet.ChunkWorld, ground: *Ground) Error!void {
    const keys = switch (ground.chosen) {
        .wanted => world.wantedChunks(),
        .visible => world.visibleChunks(),
    };
    ground.missing.clearRetainingCapacity();
    try ground.missing.ensureTotalCapacity(session.allocator, keys.len);
    for (keys) |key| {
        if (ground.stands(key)) continue;
        ground.missing.appendAssumeCapacity(.{ .key = key, .away = chunk_world.distanceToBox(world.camera, world.chunkBox(key)), .box = grown(world, key) });
    }
    // No two are equal, so the quick sort gives one order; the stable one is an
    // insertion sort in this std.
    ground.missing.sortUnstable(Ground.NearestFirst{ .keys = ground.missing.items(.key), .away = ground.missing.items(.away) });
}

/// `renew` for a seamless world, once what is not chosen is down: what was dug
/// stands as it is now, and what is only joined to something else is marked
/// `stale`. Answers whether any was.
fn rejoin(session: *Session, simulation: *physics.PhysicsWorld, instance: *planet.Instance, ground: *Ground) Error!bool {
    const world = &instance.world;
    const list = switch (ground.chosen) {
        .wanted => world.lists * 2,
        .visible => world.settlings * 2 + 1,
    };
    if (world.revision == ground.revision and list == ground.list) return false;
    const allocator = session.allocator;
    const count: usize = ground.solids.count();
    if (count == 0) {
        ground.revision = world.revision;
        ground.list = list;
        return false;
    }
    const keys = try allocator.alloc(ChunkKey, count);
    defer allocator.free(keys);
    const joined = try allocator.alloc(u64, count);
    defer allocator.free(joined);
    var solids = ground.solids.keyIterator();
    for (keys) |*key| key.* = ChunkKey.unpack(solids.next().?.*);
    std.mem.sort(ChunkKey, keys, {}, ChunkKey.lessThan);
    (try coverOf(world, ground.chosen)).signaturesOf(session.procgen.poolOf(session), keys, joined);
    var changed: std.ArrayList(ChunkKey) = .empty;
    defer changed.deinit(allocator);
    var any = false;
    for (keys, joined) |key, now| {
        const solid = ground.solids.getPtr(key.pack()).?;
        const chunk = world.chunkAt(key);
        if (chunk == null or chunk.?.version != solid.version) {
            // One that only waits for its body is compared when it gets it.
            if (solid.stands) try changed.append(allocator, key);
            continue;
        }
        const stale = solid.joined_as != now;
        if (stale and !solid.stale) any = true;
        solid.stale = stale;
    }
    ground.revision = world.revision;
    ground.list = list;
    try stand(session, simulation, instance, ground, changed.items);
    return any;
}

/// The chunks a seamless ground's are joined to.
fn coverOf(world: *planet.ChunkWorld, chosen: Chosen) Error!chunk_join.Cover {
    return switch (chosen) {
        .wanted => try world.seams.wanted(world),
        .visible => world.seams.drawn(world),
    };
}

/// Whether `keys`, in key order, hold the chunk packed as `packed_key`.
fn holds(keys: []const ChunkKey, packed_key: u64) bool {
    return std.sort.binarySearch(ChunkKey, keys, packed_key, struct {
        fn order(wanted: u64, key: ChunkKey) std.math.Order {
            return std.math.order(wanted, key.pack());
        }
    }.order) != null;
}

/// Drop the bodies and the shapes of `packed_keys`, lowest first.
fn takeDown(simulation: *physics.PhysicsWorld, instance: ?*planet.Instance, ground: *Ground, packed_keys: []u64) void {
    std.mem.sort(u64, packed_keys, {}, std.sort.asc(u64));
    for (packed_keys) |packed_key| {
        const removed = ground.solids.fetchRemove(packed_key) orelse continue;
        if (removed.value.mesh) |mesh| {
            if (removed.value.stands) simulation.removeStaticMesh(bodyKey(ground.entity, packed_key));
            mesh.release();
        }
        if (instance) |live| live.world.hold(ChunkKey.unpack(packed_key), false);
    }
}

fn clear(session: *Session, simulation: *physics.PhysicsWorld, instance: ?*planet.Instance, ground: *Ground) Error!void {
    var all: std.ArrayList(u64) = .empty;
    defer all.deinit(session.allocator);
    var solids = ground.solids.keyIterator();
    while (solids.next()) |packed_key| try all.append(session.allocator, packed_key.*);
    takeDown(simulation, instance, ground, all.items);
    ground.missing.clearRetainingCapacity();
}

/// The chunks that stand and were built or dropped since the last look stand as
/// they are now.
fn renew(session: *Session, simulation: *physics.PhysicsWorld, instance: *planet.Instance, ground: *Ground) Error!void {
    const world = &instance.world;
    if (world.revision == ground.revision) return;
    var changed: std.ArrayList(ChunkKey) = .empty;
    defer changed.deinit(session.allocator);
    var solids = ground.solids.iterator();
    while (solids.next()) |entry| {
        if (!entry.value_ptr.stands) continue;
        const key = ChunkKey.unpack(entry.key_ptr.*);
        if (world.chunkAt(key)) |chunk| if (chunk.version == entry.value_ptr.version) continue;
        try changed.append(session.allocator, key);
    }
    ground.revision = world.revision;
    try stand(session, simulation, instance, ground, changed.items);
}

/// Every chunk that has a shape and no body gets its body back.
fn standKept(session: *Session, simulation: *physics.PhysicsWorld, instance: *planet.Instance, ground: *Ground) Error!void {
    var kept: std.ArrayList(ChunkKey) = .empty;
    defer kept.deinit(session.allocator);
    var solids = ground.solids.iterator();
    while (solids.next()) |entry| {
        if (!entry.value_ptr.stands) try kept.append(session.allocator, ChunkKey.unpack(entry.key_ptr.*));
    }
    try stand(session, simulation, instance, ground, kept.items);
}

// ─── Standing chunks up ────────────────────────────────────────────────────

/// Have the chunks at `keys` stand as they are now: meshed where they were not,
/// their shapes made on the pool, their bodies made here in key order. One there is
/// no memory for stands as it did, and is looked at again on the next tick.
fn stand(session: *Session, simulation: *physics.PhysicsWorld, instance: *planet.Instance, ground: *Ground, asked: []const ChunkKey) Error!void {
    if (asked.len == 0) return;
    errdefer ground.revision = Ground.never;
    const allocator = session.allocator;
    const world = &instance.world;
    const keys = try allocator.dupe(ChunkKey, asked);
    defer allocator.free(keys);
    std.mem.sort(ChunkKey, keys, {}, ChunkKey.lessThan);
    // What is drawn is built, and so is all it is joined to.
    if (ground.chosen == .wanted) try world.ensureJoined(keys) else try world.ensure(keys);
    try ground.solids.ensureUnusedCapacity(allocator, @intCast(keys.len));
    const made = try allocator.alloc(Made, keys.len);
    defer allocator.free(made);
    const cover: ?chunk_join.Cover = if (world.currentSpec().seamless) try coverOf(world, ground.chosen) else null;
    var shapes = Shapes{ .world = world, .cover = cover, .solids = &ground.solids, .keys = keys, .made = made };
    if (session.procgen.poolOf(session)) |pool| {
        pool.run(keys.len, @intCast(keys.len), &shapes, Shapes.partition);
    } else shapes.partition(0, 0, keys.len);
    for (keys, made) |key, result| {
        if (result.failed) {
            ground.revision = Ground.never;
            outOfMemory();
            continue;
        }
        const slot = ground.solids.getOrPutAssumeCapacity(key.pack());
        const solid = slot.value_ptr;
        const body = bodyKey(ground.entity, key.pack());
        if (!slot.found_existing) solid.* = .{ .version = 0, .digest = 0, .mesh = null, .stands = false };
        solid.version = result.version;
        solid.joined_as = result.joined_as;
        solid.stale = false;
        world.hold(key, true);
        if (!result.kept) {
            if (solid.mesh) |old| {
                if (solid.stands) simulation.removeStaticMesh(body);
                old.release();
            }
            solid.digest = result.digest;
            solid.mesh = result.mesh;
            if (result.mesh != null) stateOf(session).shapes_made += 1;
            solid.stands = false;
        }
        if (solid.stands) continue;
        if (solid.mesh) |mesh| simulation.setGroundMesh(body, ground.entity, mesh, ground.position, ground.rotation) catch |err| {
            const state = stateOf(session);
            if (!state.warned_full) log.warn("entity {d}: some of its chunks are not solid ({s})", .{ ground.entity, @errorName(err) });
            state.warned_full = true;
            continue;
        };
        solid.stands = true;
    }
    var left: usize = 0;
    for (0..ground.missing.len) |index| {
        if (ground.stands(ground.missing.items(.key)[index])) continue;
        if (left != index) ground.missing.set(left, ground.missing.get(index));
        left += 1;
    }
    ground.missing.shrinkRetainingCapacity(left);
}

/// What a chunk comes to.
const Made = struct {
    version: u32,
    joined_as: u64 = 0,
    digest: u64 = 0,
    /// Its triangles are those of the shape there already.
    kept: bool = false,
    failed: bool = false,
    mesh: ?physics.GroundMesh = null,
};

/// The shapes of a run of chunks, a partition a chunk.
const Shapes = struct {
    world: *const planet.ChunkWorld,
    /// What the chunks of a seamless world are joined to.
    cover: ?chunk_join.Cover,
    solids: *const std.AutoHashMapUnmanaged(u64, Solid),
    keys: []const ChunkKey,
    made: []Made,

    fn partition(self: *Shapes, _: u32, start: usize, end: usize) void {
        for (self.keys[start..end], self.made[start..end]) |key, *out| out.* = self.shapeOf(key);
    }

    fn shapeOf(self: *const Shapes, key: ChunkKey) Made {
        const chunk = self.world.chunkAt(key) orelse return .{ .version = 0 };
        const before = self.solids.getPtr(key.pack());
        const cover = self.cover orelse {
            if (before) |solid| if (solid.version == chunk.version) return .{ .version = chunk.version, .kept = true };
            return shapeFrom(if (chunk.mesh) |*mesh| mesh else null, before, .{ .version = chunk.version });
        };
        const at = cover.placeOf(chunk);
        const made = Made{ .version = chunk.version, .joined_as = at.signature };
        if (before) |solid| if (solid.version == chunk.version and solid.joined_as == at.signature) return .{ .version = made.version, .joined_as = made.joined_as, .kept = true };
        if (at.signature == 0) return shapeFrom(null, before, made);
        // What is drawn of it, or about to be, is this very mesh once the camera's
        // chunks are all built.
        if (chunk.joined_as == at.signature) return shapeFrom(if (chunk.joined) |*mesh| mesh else null, before, made);
        if (chunk.next.made_as == at.signature) return shapeFrom(if (chunk.next.mesh) |*mesh| mesh else null, before, made);
        var mesh = chunk_join.join(cover, chunk, &at.around) catch return .{ .version = chunk.version, .failed = true };
        defer if (mesh) |*joined| joined.deinit();
        return shapeFrom(if (mesh) |*joined| joined else null, before, made);
    }

    /// `made` with the shape of `mesh`, or the one there is already.
    fn shapeFrom(mesh: ?*const planet.ChunkMesh, before: ?*const Solid, made: Made) Made {
        var out = made;
        const live = mesh orelse return out;
        out.digest = live.digest();
        if (before) |solid| if (solid.mesh != null and solid.digest == out.digest) {
            out.kept = true;
            return out;
        };
        // Joined chunks are one surface, and one for what rolls over it.
        const Vertex = @TypeOf(live.vertices[0]);
        const marks: ?[]physics.ground_border.Mark = if (made.joined_as != 0) physics.ground_border.marksOf(Vertex, live.allocator, live.vertices, live.solid()) catch return .{ .version = made.version, .failed = true } else null;
        defer if (marks) |said| live.allocator.free(said);
        // One with no triangle left once its slivers go is no ground.
        out.mesh = physics.GroundMesh.build(Vertex, live.vertices, live.solid(), marks) catch null;
        return out;
    }
};

/// What the physics world knows a chunk's body by.
fn bodyKey(entity: Entity, packed_chunk: u64) u64 {
    var hasher: std.hash.Wyhash = .init(0xB0D1_0000_0000_0027);
    hasher.update(std.mem.asBytes(&entity));
    hasher.update(std.mem.asBytes(&packed_chunk));
    return hasher.final();
}

test {
    _ = @import("voxel_ground_ops_tests.zig");
}
