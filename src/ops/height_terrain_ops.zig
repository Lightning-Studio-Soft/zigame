//! **The height maps behind `Terrain.heightmap`** (docs/RENDERING.md → "Height
//! maps", docs/PHYSICS.md → "Height maps"): the Session's side table of loaded
//! maps and of their collision shapes, one map however many terrains name the
//! file, and one shape for each size it is stood on at.
//!
//! - **Read off the frame.** `prepare`, once a frame, asks a worker for a map
//!   that is not here yet; the ground is drawn when it comes. A file that
//!   changed is read the same way while the old one is still drawn.
//! - **Waited for where it counts.** A tick, a picture and a script's question
//!   claim the map they need, so what a frame simulates never depends on how
//!   fast a disk was.
//! - **Solid from the tick alone.** A terrain's body is put in the physics
//!   world by the tick, before any other body of that frame, so a game played
//!   after a long look around and a replay of it make the same bodies in the
//!   same order.
//!
//! The renderer finds a map by the hidden `height_map.Handle` on the entity.
const std = @import("std");
const zm = @import("zmath");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");

const height_files = @import("../terrain/height_files.zig");
const height_map = @import("../terrain/height_map.zig");
const opening_mod = @import("../terrain/opening.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const terrain_window_ops = @import("terrain_window_ops.zig");
const loader_mod = @import("../assets/loader.zig");
const physics = @import("../physics/physics.zig");
const blocking_io = @import("../util/blocking_io.zig");
const bench = @import("../harness/bench.zig");
const log = @import("../util/log.zig").scoped(.terrain);

const Session = ops_mod.Session;
const Entity = @import("api.zig").Entity;
const Allocator = std.mem.Allocator;
const HeightMap = height_map.HeightMap;
const Opening = opening_mod.Opening;
const Handle = height_map.Handle;
const Terrain = components.Terrain;

/// The Session's height maps.
pub const State = struct {
    /// Null until the first map is asked for, and always in a build without
    /// threads.
    loader: ?*loader_mod.Loader = null,
    loader_failed: bool = !loader_mod.available,
    maps: std.ArrayList(*Map) = .empty,
    /// What is in the physics world, by terrain: its shape and where it stands.
    grounds: Grounds = .empty,
    last_id: u64 = 0,
    warned_2d: bool = false,
    /// How long this game stood still, in milliseconds, the first time a volume set into
    /// a map came, moved or went in it. The log said it then; nothing reads it.
    stood_still_ms: ?f64 = null,

    const Ground = struct { shapes: *Shapes, position: [3]f32, rotation: [4]f32 };
    pub const Grounds = std.AutoHashMapUnmanaged(Entity, Ground);

    /// The grounds as they were; the physics world has gone back already.
    pub fn rewind(self: *State, session: *Session, to: *const Grounds) error{OutOfMemory}!void {
        self.grounds.clearRetainingCapacity();
        try self.grounds.ensureUnusedCapacity(workAllocator(session), to.count());
        var grounds = to.iterator();
        while (grounds.next()) |entry| self.grounds.putAssumeCapacity(entry.key_ptr.*, entry.value_ptr.*);
    }

    /// Before the physics world goes: the shapes are its own.
    pub fn deinit(self: *State, allocator: Allocator) void {
        if (self.loader) |loader| {
            loader.stop();
            while (loader.takeQueued()) |_| {}
            while (loader.takeDone()) |job| Work.of(job).done = true;
            loader.destroy();
        }
        self.grounds.deinit(allocator);
        for (self.maps.items) |map| map.destroy();
        self.maps.deinit(allocator);
        self.* = undefined;
    }

    /// The map a terrain names, newest first: ready, or whatever there is.
    fn find(self: *State, terrain: *const Terrain) ?*Map {
        var newest: ?*Map = null;
        for (self.maps.items) |map| {
            if (!map.isOf(terrain)) continue;
            if (newest == null or map.id > newest.?.id) newest = map;
        }
        return newest;
    }

    /// The newest one that can be drawn.
    fn findReady(self: *State, terrain: *const Terrain) ?*Map {
        var newest: ?*Map = null;
        for (self.maps.items) |map| {
            if (!map.work.done or map.value == null or !map.isOf(terrain)) continue;
            if (newest == null or map.id > newest.?.id) newest = map;
        }
        return newest;
    }

    /// Hand `work` to the worker, or do it here in a build without one.
    fn start(self: *State, allocator: Allocator, work: *Work) void {
        if (self.loader == null and !self.loader_failed) {
            self.loader = loader_mod.Loader.create(allocator) catch blk: {
                self.loader_failed = true;
                break :blk null;
            };
        }
        if (self.loader) |loader| return loader.submit(&work.node);
        work.node.run(&work.node, blocking_io.io());
        work.done = true;
    }

    /// Have `work` done before answering.
    fn finish(self: *State, work: *Work) void {
        if (work.done) return;
        if (self.loader) |loader| loader.claim(&work.node, blocking_io.io());
        work.done = true;
    }

    fn collect(self: *State) void {
        const loader = self.loader orelse return;
        while (loader.takeDone()) |job| Work.of(job).done = true;
    }
};

/// A piece of work on the worker's thread.
const Work = struct {
    node: loader_mod.Job,
    /// Set on the owner's thread once it has the result back.
    done: bool = false,

    fn of(job: *loader_mod.Job) *Work {
        return @alignCast(@fieldParentPtr("node", job));
    }
};

/// One file (or tiled set) with its samples joined one way, read once.
const Map = struct {
    allocator: Allocator,
    /// Never the same twice in a Session: a file read again is another map.
    id: u64,
    /// What the component says, as it says it.
    spec: []u8,
    /// `Terrain.curve`, as it says it.
    curve: u32,
    root: []const u8,
    work: Work = .{ .node = .{ .run = read } },
    /// Null when it would not load (`report` says why).
    value: ?HeightMap = null,
    plan: ?height_files.Plan = null,
    report: height_files.Report = .{},
    reported: bool = false,
    /// One of its files changed since it was asked for.
    dirty: bool = false,
    shapes: std.ArrayList(*Shapes) = .empty,
    wanted: bool = true,

    fn isOf(self: *const Map, terrain: *const Terrain) bool {
        return self.curve == terrain.curve and std.mem.eql(u8, self.spec, terrain.getHeightmap());
    }

    fn read(job: *loader_mod.Job, io: std.Io) void {
        const self: *Map = @alignCast(@fieldParentPtr("work", Work.of(job)));
        const files = height_files.Files{ .io = io, .root = self.root };
        const plan = height_files.inspect(self.allocator, files, self.spec, &self.report) catch return;
        self.plan = plan;
        self.value = height_files.loadPlan(self.allocator, files, &plan, self.curve, &self.report) catch return;
    }

    fn destroy(self: *Map) void {
        const allocator = self.allocator;
        for (self.shapes.items) |shapes| shapes.destroy();
        self.shapes.deinit(allocator);
        if (self.value) |*value| value.deinit();
        allocator.free(self.spec);
        allocator.destroy(self);
    }

    /// Say once what is wrong with it.
    fn tell(self: *Map) void {
        if (self.reported or !self.work.done) return;
        self.reported = true;
        if (self.report.warning().len > 0) log.warn("{s}", .{self.report.warning()});
        if (self.value != null) return;
        if (self.report.problem().len > 0) log.warn("{s}; the terrain has no ground", .{self.report.problem()}) else log.warn("the height map '{s}' does not fit in memory; the terrain has no ground", .{self.spec});
    }
};

/// A map's collision shape at one size and left open in some squares, built on
/// the loader's thread.
const Shapes = struct {
    allocator: Allocator,
    map: *const HeightMap,
    scale: height_map.Scale,
    stretch: [3]f32,
    /// The squares it is left open in.
    openings: []const Opening,
    work: Work = .{ .node = .{ .run = build } },
    field: ?*physics.HeightField = null,
    wanted: bool = true,

    fn build(job: *loader_mod.Job, _: std.Io) void {
        const self: *Shapes = @alignCast(@fieldParentPtr("work", Work.of(job)));
        self.field = physics.HeightField.build(self.allocator, self.map, self.scale, self.stretch, self.openings) catch null;
    }

    fn destroy(self: *Shapes) void {
        if (self.field) |field| field.destroy();
        self.allocator.free(self.openings);
        self.allocator.destroy(self);
    }
};

// ─── The doors ─────────────────────────────────────────────────────────────

/// Once a frame, every play state: ask for what the terrains name, take what
/// has come, drop what nothing names any more.
pub fn prepare(session: *Session) void {
    match(session, false);
    if (session.play_state == .playing) return;
    // The shapes Play will want, so it starts at once. One set at a time: a
    // size being dragged asks for another every frame.
    const state = stateOf(session);
    if (state.maps.items.len == 0) return;
    const simulation = session.physics orelse return;
    if (simulation.heightFieldCount() == 0) {
        state.grounds.clearRetainingCapacity();
        state.stood_still_ms = null;
    }
    for (state.maps.items) |map| for (map.shapes.items) |shapes| {
        if (!shapes.work.done) return;
        shapes.wanted = false;
    };
    for (session.world.entitiesWith(Terrain)) |entity| if (shapesOf(session, entity)) |shapes| {
        shapes.wanted = true;
    };
    sweepShapes(state);
}

/// Whether a match is played that may go back a few ticks: nothing it could
/// stand on again is freed until it is over.
pub fn goesBack(session: *const Session) bool {
    const simulation = session.physics orelse return false;
    return session.play_state == .playing and simulation.canGoBack();
}

/// Every map a terrain names is loaded (or refused) when this answers: before
/// a picture, a script's question, a test.
pub fn load(session: *Session) void {
    match(session, true);
}

/// From the tick, before the physics step and before any other body is made:
/// every mapped terrain is solid, the whole of it, when this answers.
pub fn tick(session: *Session) void {
    load(session);
    const state = stateOf(session);
    const simulation = session.physics orelse return;
    const terrains = session.world.entitiesWith(Terrain);
    if (state.maps.items.len == 0 and state.grounds.count() == 0) return;
    if (simulation.engine() == .two_d) {
        if (!state.warned_2d and state.maps.items.len > 0) log.warn("a Terrain's height map is not solid in a 2D project (Box2D has no height fields)", .{});
        state.warned_2d = true;
        return;
    }
    // Stop, a scene, a save and a moved origin make the physics world again.
    if (simulation.heightFieldCount() == 0) state.grounds.clearRetainingCapacity();
    const allocator = workAllocator(session);
    for (state.maps.items) |map| for (map.shapes.items) |shapes| {
        shapes.wanted = false;
    };
    for (terrains) |entity| {
        var clock = bench.Stopwatch.startOn(session.perfClock());
        const shapes = shapesOf(session, entity) orelse {
            drop(state, simulation, entity);
            continue;
        };
        shapes.wanted = true;
        state.finish(&shapes.work);
        const field = shapes.field orelse {
            log.warn("entity {d}: the height map's ground was not built", .{entity});
            drop(state, simulation, entity);
            continue;
        };
        const transform = hierarchy.worldTransform(&session.world, entity);
        const ground = State.Ground{
            .shapes = shapes,
            .position = .{ transform.position[0], transform.position[1], transform.position[2] },
            .rotation = .{ transform.rotation[0], transform.rotation[1], transform.rotation[2], transform.rotation[3] },
        };
        const before = state.grounds.get(entity);
        if (before) |stands| if (std.meta.eql(stands, ground)) continue;
        const reopened = if (before) |stands| opening_mod.digestOf(stands.shapes.openings) != opening_mod.digestOf(shapes.openings) else false;
        state.grounds.ensureUnusedCapacity(allocator, 1) catch return;
        simulation.setHeightField(entity, field, ground.position, ground.rotation) catch |err| {
            log.warn("entity {d}: the height map's ground was not built ({s})", .{ entity, @errorName(err) });
            continue;
        };
        state.grounds.putAssumeCapacity(entity, ground);
        if (!reopened or state.stood_still_ms != null) continue;
        const took = @as(f64, @floatFromInt(clock.lap())) / std.time.ns_per_ms;
        state.stood_still_ms = took;
        log.warn("entity {d}: a volume set into its height map came, moved or went while the game plays, and the game stood still for {d:.0} ms: the whole map's collision was made again. Put the volume in the scene and leave it there; digging in it costs no such wait", .{ entity, took });
    }
    // A terrain that went away takes its ground with it.
    while (gone(session, state)) |entity| drop(state, simulation, entity);
    if (goesBack(session)) return;
    sweepShapes(state);
    // A map whose ground was still standing when `load` looked.
    sweepMaps(state);
}

/// The physics world goes for good: the shapes with it.
pub fn forget(session: *Session) void {
    const state = stateOf(session);
    state.grounds.clearRetainingCapacity();
    for (state.maps.items) |map| {
        for (map.shapes.items) |shapes| {
            state.finish(&shapes.work);
            shapes.destroy();
        }
        map.shapes.clearRetainingCapacity();
    }
}

/// The bytes Jolt holds for the ground standing now, by its own count: what
/// a test measures.
pub fn groundBytes(session: *Session) u64 {
    var total: u64 = 0;
    var grounds = stateOf(session).grounds.valueIterator();
    while (grounds.next()) |ground| if (ground.shapes.field) |field| {
        total += field.bytes();
    };
    return total;
}

/// A file under `assets/` changed: a map it is part of is read again, once the
/// reading of it under way is over (a tool writing a tiled set changes many).
pub fn onAssetChanged(session: *Session, path: []const u8) void {
    for (stateOf(session).maps.items) |map| {
        if (height_files.couldName(map.spec, path)) map.dirty = true;
    }
}

/// The map a terrain stands on, loaded, or null: for a script and a crowd.
pub fn mapOf(session: *Session, entity: Entity) ?*const HeightMap {
    const terrain = session.world.getComponent(entity, Terrain) orelse return null;
    if (terrain.getHeightmap().len == 0) return null;
    load(session);
    const map = stateOf(session).findReady(terrain) orelse return null;
    return &map.value.?;
}

/// What a terrain stands on at this moment: no height map, one that is being
/// read, or one that is here.
pub const Standing = union(enum) { none, reading, map: Handle };

pub fn standingOf(session: *Session, terrain: *const Terrain) Standing {
    if (terrain.getHeightmap().len == 0) return .none;
    const state = stateOf(session);
    if (state.findReady(terrain)) |ready| return .{ .map = .{ .map = &ready.value.?, .id = ready.id } };
    const asked = state.find(terrain) orelse return .reading;
    return if (asked.work.done) .none else .reading;
}

/// `ScriptRuntime.height_map_hook`.
pub fn scriptMap(ctx: *anyopaque, entity: Entity) ?*const HeightMap {
    return mapOf(@ptrCast(@alignCast(ctx)), entity);
}

// ─── A crowd's ground ──────────────────────────────────────────────────────

/// Whether any terrain stands on a map.
pub fn any(session: *Session) bool {
    for (session.world.entitiesWith(Terrain)) |entity| {
        const terrain = session.world.getComponent(entity, Terrain) orelse continue;
        if (terrain.getHeightmap().len > 0) return true;
    }
    return false;
}

/// What the ground of every mapped terrain depends on.
pub fn crowdSignature(session: *Session, hasher: *std.hash.Wyhash) void {
    for (session.world.entitiesWith(Terrain)) |entity| {
        const terrain = session.world.getComponent(entity, Terrain) orelse continue;
        if (terrain.getHeightmap().len == 0) continue;
        load(session);
        const map = stateOf(session).findReady(terrain) orelse continue;
        const transform = hierarchy.worldTransform(&session.world, entity);
        hasher.update(std.mem.asBytes(&map.id));
        hasher.update(std.mem.asBytes(&terrain.size));
        hasher.update(std.mem.asBytes(&terrain.height));
        for ([_][4]f32{ transform.position, transform.rotation, transform.scale }) |lanes| hasher.update(std.mem.asBytes(&lanes));
    }
}

/// The world height of the first mapped terrain over or under a point: the ground
/// of the volume set into it there, or its map's.
pub fn crowdHeightAt(session: *Session, x: f32, z: f32) ?f32 {
    for (session.world.entitiesWith(Terrain)) |entity| {
        const map = mapOf(session, entity) orelse continue;
        const terrain = session.world.getComponent(entity, Terrain) orelse continue;
        const transform = hierarchy.worldTransform(&session.world, entity);
        const away = zm.f32x4(x - transform.position[0], 0, z - transform.position[2], 0);
        const local = zm.rotate(zm.conjugate(transform.rotation), away);
        const at = [2]f32{ local[0] / transform.scale[0], local[2] / transform.scale[2] };
        const height = map.heightAt(.of(terrain.size, terrain.height), at[0], at[1]) orelse continue;
        if (terrain_window_ops.groundAt(session, entity, at[0], at[1])) |ground| return ground.height;
        return transform.position[1] + height * transform.scale[1];
    }
    return null;
}

// ─── The table ─────────────────────────────────────────────────────────────

fn stateOf(session: *Session) *State {
    return &session.procgen.height_maps;
}

/// The host's own allocator: the worker allocates too, on its own schedule, and
/// counting it would race the frame's counter.
fn workAllocator(session: *Session) Allocator {
    return session.host_allocator;
}

/// The map a terrain names, asked for now whatever is there already.
fn ask(session: *Session, terrain: *const Terrain) error{OutOfMemory}!*Map {
    const state = stateOf(session);
    const allocator = workAllocator(session);
    try state.maps.ensureUnusedCapacity(allocator, 1);
    const map = try allocator.create(Map);
    errdefer allocator.destroy(map);
    state.last_id += 1;
    map.* = .{ .allocator = allocator, .id = state.last_id, .spec = try allocator.dupe(u8, terrain.getHeightmap()), .curve = terrain.curve, .root = session.project.root };
    state.maps.appendAssumeCapacity(map);
    state.start(allocator, &map.work);
    return map;
}

fn match(session: *Session, wait: bool) void {
    const state = stateOf(session);
    const world = &session.world;
    const terrains = world.entitiesWith(Terrain);
    if (state.maps.items.len == 0 and !any(session) and world.entitiesWith(Handle).len == 0) return;
    state.collect();
    for (state.maps.items) |map| map.wanted = false;
    for (terrains) |entity| {
        const terrain = world.getComponent(entity, Terrain) orelse continue;
        if (terrain.getHeightmap().len == 0) continue;
        var newest = state.find(terrain) orelse ask(session, terrain) catch return;
        if (wait) state.finish(&newest.work);
        if (newest.dirty and newest.work.done) {
            newest.wanted = true;
            newest = ask(session, terrain) catch return;
            if (wait) state.finish(&newest.work);
        }
        newest.wanted = true;
        newest.tell();
        // The one before it is drawn until it comes.
        if (state.findReady(terrain)) |ready| ready.wanted = true;
    }
    // The handles first: nothing keeps a pointer to a map about to go.
    for (terrains) |entity| {
        const terrain = world.getComponent(entity, Terrain) orelse continue;
        const ready = state.findReady(terrain) orelse continue;
        const wanted = Handle{ .map = &ready.value.?, .id = ready.id };
        if (world.getComponent(entity, Handle)) |held| if (std.meta.eql(held.*, wanted)) continue;
        world.setComponent(entity, Handle, wanted) catch return;
    }
    while (strayHandle(session, state)) |entity| world.removeComponent(entity, Handle);
    if (!goesBack(session)) sweepMaps(state);
}

/// Free the maps no terrain names any more.
fn sweepMaps(state: *State) void {
    var index: usize = 0;
    while (index < state.maps.items.len) {
        const map = state.maps.items[index];
        if (map.wanted or !map.work.done or inUse(state, map)) {
            index += 1;
            continue;
        }
        state.maps.swapRemove(index).destroy();
    }
}

/// An entity whose handle names no map of ours, or which names none itself.
fn strayHandle(session: *Session, state: *State) ?Entity {
    for (session.world.entitiesWith(Handle)) |entity| {
        const held = session.world.getComponent(entity, Handle) orelse continue;
        const terrain = session.world.getComponent(entity, Terrain) orelse return entity;
        const ready = state.findReady(terrain) orelse return entity;
        if (held.id != ready.id) return entity;
    }
    return null;
}

/// Whether the physics world or the worker still needs a map nothing names.
fn inUse(state: *State, map: *const Map) bool {
    for (map.shapes.items) |shapes| if (shapesInUse(state, shapes)) return true;
    return false;
}

fn shapesInUse(state: *State, shapes: *const Shapes) bool {
    if (!shapes.work.done) return true;
    var grounds = state.grounds.valueIterator();
    while (grounds.next()) |ground| if (ground.shapes == shapes) return true;
    return false;
}

/// Free the shapes of a size no terrain has any more.
fn sweepShapes(state: *State) void {
    for (state.maps.items) |map| {
        var index: usize = 0;
        while (index < map.shapes.items.len) {
            const shapes = map.shapes.items[index];
            if (shapes.wanted or shapesInUse(state, shapes)) index += 1 else map.shapes.swapRemove(index).destroy();
        }
    }
}

/// The shapes a terrain stands on at its size, asked for when they are not
/// there; null without a map, or without a world that has height fields.
fn shapesOf(session: *Session, entity: Entity) ?*Shapes {
    const state = stateOf(session);
    const simulation = session.physics orelse return null;
    if (simulation.engine() == .two_d) return null;
    const terrain = session.world.getComponent(entity, Terrain) orelse return null;
    const map = state.findReady(terrain) orelse return null;
    const transform = hierarchy.worldTransform(&session.world, entity);
    const scale = height_map.Scale.of(terrain.size, terrain.height);
    const scaled: [4]f32 = transform.scale;
    const stretch = height_map.stretchOf(.{ scaled[0], scaled[1], scaled[2] });
    var squares: [opening_mod.most_openings]Opening = undefined;
    const openings = session.procgen.registry.openingsOf(entity, .solid, &squares);
    const digest = opening_mod.digestOf(openings);
    for (map.shapes.items) |shapes| {
        if (std.meta.eql(shapes.scale, scale) and std.meta.eql(shapes.stretch, stretch) and opening_mod.digestOf(shapes.openings) == digest) return shapes;
    }
    const allocator = workAllocator(session);
    map.shapes.ensureUnusedCapacity(allocator, 1) catch return null;
    const shapes = allocator.create(Shapes) catch return null;
    const kept = allocator.dupe(Opening, openings) catch {
        allocator.destroy(shapes);
        return null;
    };
    shapes.* = .{ .allocator = allocator, .map = &map.value.?, .scale = scale, .stretch = stretch, .openings = kept };
    map.shapes.appendAssumeCapacity(shapes);
    state.start(allocator, &shapes.work);
    return shapes;
}

/// A terrain with ground in the physics world and no map any more: the lowest
/// entity, so that two that go in one tick always go in the same order.
fn gone(session: *Session, state: *State) ?Entity {
    var lowest: ?Entity = null;
    var entities = state.grounds.keyIterator();
    while (entities.next()) |entity| {
        if (session.world.getComponent(entity.*, Terrain)) |terrain| {
            if (state.findReady(terrain) != null) continue;
        }
        lowest = @min(lowest orelse entity.*, entity.*);
    }
    return lowest;
}

fn drop(state: *State, simulation: *physics.PhysicsWorld, entity: Entity) void {
    if (state.grounds.remove(entity)) simulation.removeHeightField(entity);
}

test {
    _ = @import("height_terrain_ops_tests.zig");
}
