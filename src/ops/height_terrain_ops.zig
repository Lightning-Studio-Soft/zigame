//! **The height maps behind `Terrain.heightmap`** (docs/RENDERING.md → "Height
//! maps"): the Session's side table of loaded maps, one however many terrains
//! name the file.
//!
//! - **Read off the frame.** `prepare`, once a frame, asks a worker for a map
//!   that is not here yet; the ground is drawn when it comes. A file that
//!   changed is read the same way while the old one is still drawn.
//! - **Waited for where it counts.** A tick, a picture and a script's question
//!   claim the map they need, so what a frame simulates never depends on how
//!   fast a disk was.
//!
//! The renderer finds a map by the hidden `height_map.Handle` on the entity.
const std = @import("std");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");

const height_files = @import("../terrain/height_files.zig");
const height_map = @import("../terrain/height_map.zig");
const loader_mod = @import("../assets/loader.zig");
const blocking_io = @import("../util/blocking_io.zig");
const log = @import("../util/log.zig").scoped(.terrain);

const Session = ops_mod.Session;
const Entity = @import("api.zig").Entity;
const Allocator = std.mem.Allocator;
const HeightMap = height_map.HeightMap;
const Handle = height_map.Handle;
const Terrain = components.Terrain;

/// The Session's height maps.
pub const State = struct {
    /// Null until the first map is asked for, and always in a build without
    /// threads.
    loader: ?*loader_mod.Loader = null,
    loader_failed: bool = !loader_mod.available,
    maps: std.ArrayList(*Map) = .empty,
    last_id: u64 = 0,

    pub fn deinit(self: *State, allocator: Allocator) void {
        if (self.loader) |loader| {
            loader.stop();
            while (loader.takeQueued()) |_| {}
            while (loader.takeDone()) |job| Work.of(job).done = true;
            loader.destroy();
        }
        for (self.maps.items) |map| map.destroy();
        self.maps.deinit(allocator);
        self.* = undefined;
    }

    /// The map `spec` names, newest first: ready, or whatever there is.
    fn find(self: *State, spec: []const u8) ?*Map {
        var newest: ?*Map = null;
        for (self.maps.items) |map| {
            if (!std.mem.eql(u8, map.spec, spec)) continue;
            if (newest == null or map.id > newest.?.id) newest = map;
        }
        return newest;
    }

    /// The newest one that can be drawn.
    fn findReady(self: *State, spec: []const u8) ?*Map {
        var newest: ?*Map = null;
        for (self.maps.items) |map| {
            if (!map.work.done or map.value == null or !std.mem.eql(u8, map.spec, spec)) continue;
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

/// One file (or tiled set), read once.
const Map = struct {
    allocator: Allocator,
    /// Never the same twice in a Session: a file read again is another map.
    id: u64,
    /// What the component says, as it says it.
    spec: []u8,
    root: []const u8,
    work: Work = .{ .node = .{ .run = read } },
    /// Null when it would not load (`report` says why).
    value: ?HeightMap = null,
    plan: ?height_files.Plan = null,
    report: height_files.Report = .{},
    reported: bool = false,
    /// One of its files changed since it was asked for.
    dirty: bool = false,
    wanted: bool = true,

    fn read(job: *loader_mod.Job, io: std.Io) void {
        const self: *Map = @alignCast(@fieldParentPtr("work", Work.of(job)));
        const files = height_files.Files{ .io = io, .root = self.root };
        const plan = height_files.inspect(self.allocator, files, self.spec, &self.report) catch return;
        self.plan = plan;
        self.value = height_files.loadPlan(self.allocator, files, &plan, &self.report) catch return;
    }

    fn destroy(self: *Map) void {
        const allocator = self.allocator;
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

// ─── The doors ─────────────────────────────────────────────────────────────

/// Once a frame, every play state: ask for what the terrains name, take what
/// has come, drop what nothing names any more.
pub fn prepare(session: *Session) void {
    match(session, false);
}

/// Every map a terrain names is loaded (or refused) when this answers: before
/// a picture, a script's question, a test.
pub fn load(session: *Session) void {
    match(session, true);
}

/// A file under `assets/` changed: a map it is part of is read again, once the
/// reading of it under way is over (a tool writing a tiled set changes many).
pub fn onAssetChanged(session: *Session, path: []const u8) void {
    for (stateOf(session).maps.items) |map| {
        if (height_files.couldName(map.spec, path)) map.dirty = true;
    }
}

/// The map a terrain stands on, loaded, or null: for a script.
pub fn mapOf(session: *Session, entity: Entity) ?*const HeightMap {
    const terrain = session.world.getComponent(entity, Terrain) orelse return null;
    if (terrain.getHeightmap().len == 0) return null;
    load(session);
    const map = stateOf(session).findReady(terrain.getHeightmap()) orelse return null;
    return &map.value.?;
}

/// `ScriptRuntime.height_map_hook`.
pub fn scriptMap(ctx: *anyopaque, entity: Entity) ?*const HeightMap {
    return mapOf(@ptrCast(@alignCast(ctx)), entity);
}

/// Whether any terrain stands on a map.
fn any(session: *Session) bool {
    for (session.world.entitiesWith(Terrain)) |entity| {
        const terrain = session.world.getComponent(entity, Terrain) orelse continue;
        if (terrain.getHeightmap().len > 0) return true;
    }
    return false;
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

/// A map for `spec`, asked for now whatever is there already.
fn ask(session: *Session, spec: []const u8) error{OutOfMemory}!*Map {
    const state = stateOf(session);
    const allocator = workAllocator(session);
    try state.maps.ensureUnusedCapacity(allocator, 1);
    const map = try allocator.create(Map);
    errdefer allocator.destroy(map);
    state.last_id += 1;
    map.* = .{ .allocator = allocator, .id = state.last_id, .spec = try allocator.dupe(u8, spec), .root = session.project.root };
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
        const spec = terrain.getHeightmap();
        if (spec.len == 0) continue;
        var newest = state.find(spec) orelse ask(session, spec) catch return;
        if (wait) state.finish(&newest.work);
        if (newest.dirty and newest.work.done) {
            newest.wanted = true;
            newest = ask(session, spec) catch return;
            if (wait) state.finish(&newest.work);
        }
        newest.wanted = true;
        newest.tell();
        // The one before it is drawn until it comes.
        if (state.findReady(spec)) |ready| ready.wanted = true;
    }
    // The handles first: nothing keeps a pointer to a map about to go.
    for (terrains) |entity| {
        const terrain = world.getComponent(entity, Terrain) orelse continue;
        const ready = state.findReady(terrain.getHeightmap()) orelse continue;
        const wanted = Handle{ .map = &ready.value.?, .id = ready.id };
        if (world.getComponent(entity, Handle)) |held| if (std.meta.eql(held.*, wanted)) continue;
        world.setComponent(entity, Handle, wanted) catch return;
    }
    while (strayHandle(session, state)) |entity| world.removeComponent(entity, Handle);
    sweepMaps(state);
}

/// Free the maps no terrain names any more.
fn sweepMaps(state: *State) void {
    var index: usize = 0;
    while (index < state.maps.items.len) {
        const map = state.maps.items[index];
        if (map.wanted or !map.work.done) {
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
        const ready = state.findReady(terrain.getHeightmap()) orelse return entity;
        if (held.id != ready.id) return entity;
    }
    return null;
}

test {
    _ = @import("height_terrain_ops_tests.zig");
}
