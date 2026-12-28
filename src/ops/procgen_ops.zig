//! **The procedural worlds behind `Planet` and `TerrainVolume`** (docs/PROCGEN.md): the Session's side table of chunk worlds, streamed every
//! frame around the camera and solid under whatever moves, and the three ops
//! every door shares — `planet_stats`, `regenerate_region`, `edit_planet` —
//! plus what `zigame.planet.*` reaches.
//!
//! - **Instances follow the components.** Every `update` matches the registry
//!   to the entities that carry a `Planet` or `TerrainVolume`: a new one is
//!   built from its graph file (or the default) and its edit log, one whose
//!   numbers or paths changed is rebuilt, one whose entity lost the component
//!   is dropped. The renderer and the debug draw only ever read the table.
//! - **Streaming** runs in `Session.pump` (every host, every play state)
//!   around the host's focus (the editor's fly camera) or the scene's active
//!   camera, within the world's frame budget; while playing, the tick also
//!   builds the chunks within two chunk sizes of the focus on the frame they
//!   are wanted, so nothing right before the player is still to come. That is
//!   the picture: what is solid has nothing to do with it
//!   (`voxel_ground_ops.zig`).
//! - **Edits** while stopped are project edits: the log is written to the
//!   component's `edits` file (named on the first edit) and the scene saved,
//!   so a checkpoint carries them; while playing they are the running game's,
//!   and Stop reloads the file. Positions arrive in world space and are taken
//!   into the entity's local space, so a moved planet keeps its craters.
const std = @import("std");
const zm = @import("zmath");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const cue_ops = @import("cue_ops.zig");
const planet = @import("../procgen/planet.zig");
const terrain_gen = @import("../procgen/terrain.zig");
const edits_mod = @import("../procgen/edits.zig");
const height_terrain_ops = @import("height_terrain_ops.zig");
const terrain_ground_ops = @import("terrain_ground_ops.zig");
const crowd_system = @import("../crowd/system.zig");
const wfc = @import("../procgen/wfc.zig");
const newer_file = @import("../project/newer_file.zig");
const behaviour = @import("../project/behaviour.zig");
const world_mod = @import("../ecs/world.zig");
const floating_origin = @import("../procgen/floating_origin.zig");
const weather_rules = @import("../environment/weather.zig");
const components = @import("../components/mod.zig");
const camera_component = @import("../components/camera.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const math = @import("../math/vec.zig");
const jobs = @import("../util/jobs.zig");
const ground_chunks = @import("ground_chunks.zig");
const voxel_ground_ops = @import("voxel_ground_ops.zig");
const held_ground_ops = @import("held_ground_ops.zig");
const terrain_window_ops = @import("terrain_window_ops.zig");
const model_solid_ops = @import("model_solid_ops.zig");
const solid_growth_ops = @import("solid_growth_ops.zig");
const physics = @import("../physics/physics.zig");
const ComponentMeta = @import("../ecs/component_meta.zig").ComponentMeta;
const log = @import("../util/log.zig").scoped(.procgen);

const Session = ops_mod.Session;
const Entity = api.Entity;
const Allocator = std.mem.Allocator;

/// Largest graph or edit-log file the ops read.
const max_file_bytes: usize = 4 * 1024 * 1024;

/// How far from the game's camera chunks are built on the tick that wants them, in finest
/// chunk sizes.
pub const near_chunks: f32 = 2;

/// The Session's procgen state.
pub const State = struct {
    registry: planet.Registry,
    /// Where the host streams around, in world space (the editor's fly
    /// camera); null streams around the scene's active camera.
    focus: ?[3]f32 = null,
    /// The job pool chunks are built on, made with the first world, and the
    /// threads it is made with: more or fewer build the same chunks.
    pool: ?jobs.Pool = null,
    threads: u32,
    /// The finest chunks something came near or asked for, and which of them stand.
    ground: voxel_ground_ops.State = .{},
    /// Where the scene files' numbers are counted from (`noteFilesOrigin`).
    files_origin: floating_origin.Place = .{},
    /// Static mesh bodies built for standard `Terrain` heightfield entities,
    /// keyed by entity -> parameter/transform signature hash.
    terrain_bodies: std.AutoHashMapUnmanaged(Entity, u64) = .empty,
    /// The maps and the ground of terrains with a height map.
    height_maps: height_terrain_ops.State = .{},
    /// The masks of terrains' materials and growth.
    ground_masks: terrain_ground_ops.State = .{},
    /// The volumes that are set into terrains with a height map.
    windows: terrain_window_ops.State = .{},
    /// What grows on such terrains and stops a body.
    growth: solid_growth_ops.State = .{},
    model_solids: model_solid_ops.State = .{},
    /// The physics world was reset: every body is gone, add them again.
    bodies_stale: bool = false,

    pub fn init(allocator: Allocator) State {
        return .{ .registry = planet.Registry.init(allocator), .threads = jobs.defaultThreadCount() };
    }

    pub fn deinit(self: *State) void {
        self.ground.deinit(self.registry.allocator);
        self.growth.deinit(self.registry.allocator);
        self.model_solids.deinit(self.registry.allocator);
        self.terrain_bodies.deinit(self.registry.allocator);
        self.height_maps.deinit(self.registry.allocator);
        self.ground_masks.deinit(self.registry.allocator);
        self.windows.deinit(self.registry.allocator);
        self.registry.deinit();
        if (self.pool) |*pool| pool.deinit();
    }

    /// The pool, or null on a machine with no thread to give: the caller's then.
    pub fn poolOf(self: *State, session: *const Session) ?*jobs.Pool {
        if (self.pool == null) self.pool = jobs.Pool.init(session.host_allocator, session.io, self.threads) catch return null;
        return &self.pool.?;
    }
};

// ─── Every frame ───────────────────────────────────────────────────────────

/// Owner thread, once per frame from `Session.pump`: match the instances to
/// the components, stream each within its budget, mirror the physics.
pub fn update(session: *Session) void {
    _ = model_solid_ops.prepare(session);
    height_terrain_ops.prepare(session);
    terrain_ground_ops.update(session);
    syncInstances(session);
    if (session.procgen.registry.count() == 0) return lookAround(session);
    const focus = streamingFocus(session);
    var instances = session.procgen.registry.iterator();
    while (instances.next()) |entry| {
        const instance = entry.*;
        const local = localFocus(session, instance, focus);
        instance.world.update(local) catch |err| log.warn("entity {d}: streaming failed ({s})", .{ instance.entity, @errorName(err) });
    }
    lookAround(session);
}

/// Whether the scene has any ground of its own making, which `tick` works on.
pub fn hasGround(session: *const Session) bool {
    const world = &session.world;
    return session.procgen.registry.count() != 0 or world.entitiesWith(components.ModelScatter).len != 0 or session.procgen.model_solids.active.count() != 0 or world.entitiesWith(components.Terrain).len != 0 or
        world.entitiesWith(components.Planet).len != 0 or world.entitiesWith(components.TerrainVolume).len != 0;
}

/// While stopped: the ground answers whatever asks. A game's physics world is its
/// ticks' alone.
fn lookAround(session: *Session) void {
    if (session.play_state != .stopped) return;
    takeReset(session);
    syncTerrainPhysics(session);
    const voxels = voxel_ground_ops.look(session);
    const grown = solid_growth_ops.tick(session);
    const simulation = session.physics orelse return;
    simulation.setGroundHook(if (voxels or grown) .{ .ctx = session, .ask = askHook, .beforeStep = noStep } else null);
}

/// From the tick: the chunks right before the game's camera are built now, however far the
/// frames' streaming has got; and from here on the ground is there for whatever moves or
/// asks (`voxel_ground_ops.zig`).
pub fn tick(session: *Session) void {
    voxel_ground_ops.beginTick(session);
    takeReset(session);
    // Which volumes are set into a height map is known first: it is left open
    // where they are.
    height_terrain_ops.load(session);
    terrain_ground_ops.update(session);
    syncInstances(session);
    height_terrain_ops.tick(session);
    if (session.procgen.registry.count() > 0) {
        // The game's own camera, always, never where a host happens to look.
        const focus = cameraFocus(session) orelse session.procgen.focus;
        const match = height_terrain_ops.goesBack(session);
        held_ground_ops.tell(session);
        var instances = session.procgen.registry.iterator();
        while (instances.next()) |entry| {
            const instance = entry.*;
            const local = localFocus(session, instance, focus);
            const reach = near_chunks * instance.world.chunkSize(0);
            instance.world.updateNear(local, reach) catch |err| log.warn("entity {d}: build failed ({s})", .{ instance.entity, @errorName(err) });
            // In a match each machine has a camera of its own.
            if (instance.before != null and (match or !instance.isInSight())) session.procgen.registry.leaveBehind(instance);
        }
    }
    syncTerrainPhysics(session);
    const voxels = voxel_ground_ops.tick(session);
    const grown = solid_growth_ops.tick(session);
    // Whatever asks from here on finds the ground, and what grows on it: between two ticks
    // too, for a sound or for whoever clicked.
    const simulation = session.physics orelse return;
    const solids = model_solid_ops.prepare(session);
    simulation.setGroundHook(if (voxels or grown or solids) .{ .ctx = session, .ask = askHook, .beforeStep = stepHook } else null);
}

fn askHook(ctx: *anyopaque, question: *physics.Question) void {
    const session: *Session = @ptrCast(@alignCast(ctx));
    // A save loaded by this tick's scripts emptied the world.
    if (session.procgen.bodies_stale) return;
    voxel_ground_ops.ask(session, question);
    solid_growth_ops.ask(session, question);
}

fn stepHook(ctx: *anyopaque, dt: f32) physics.Held {
    const session: *Session = @ptrCast(@alignCast(ctx));
    const held = voxel_ground_ops.beforeStep(session, dt);
    solid_growth_ops.beforeStep(session, dt);
    model_solid_ops.beforeStep(session, dt);
    return held;
}

/// Nothing moves while the game is stopped.
fn noStep(_: *anyopaque, _: f32) physics.Held {
    return .{};
}

/// From the tick, before the limbs look for their holds.
pub fn beforeLimbs(session: *Session) void {
    held_ground_ops.tellAgain(session);
}

/// From the tick while playing, after every system moved things: **keep the
/// world near zero** (docs/PROCGEN.md → "The floating origin"). When the
/// scene's `FloatingOrigin` re-centres, the physics bodies follow: a dynamic
/// body's position is the engine's own, so the physics world is made again
/// from the shifted `Transform`s and every dynamic body keeps its speed and
/// its spin (`behaviour.zig`, `spin_follows_origin`), and the chunks' static
/// bodies are added again where the planet now stands.
pub fn recentreOrigin(session: *Session) void {
    const state = floating_origin.stateOf(&session.world) orelse return;
    if (!state.enabled) return;
    // Speeds before the shift: the bodies are about to be made again.
    var speeds: std.ArrayList(Speed) = .empty;
    defer speeds.deinit(session.allocator);
    const cells = floating_origin.recentre(&session.world) orelse return;
    followOrigin(session, cells, state.cell);
    if (session.physics) |simulation| {
        const keeps_spin = behaviour.of(session.project.manifest()).spin_follows_origin;
        for (session.world.entitiesWith(components.RigidBody)) |entity| {
            const velocity = simulation.getVelocity(entity) orelse continue;
            const spin = if (keeps_spin) simulation.getAngularVelocity(entity) else null;
            speeds.append(session.allocator, .{ .entity = entity, .velocity = velocity, .spin = spin }) catch break;
        }
        // Whoever fell is found lying where it was, going as fast as it did.
        const fallen = simulation.keepFallen(session.allocator, &session.world) catch &.{};
        defer session.allocator.free(fallen);
        simulation.reset();
        simulation.useModels(&session.animation_library);
        simulation.sync(&session.world);
        for (speeds.items) |speed| {
            _ = simulation.setVelocity(speed.entity, speed.velocity);
            if (speed.spin) |spin| _ = simulation.setAngularVelocity(speed.entity, spin);
        }
        simulation.restoreFallen(fallen);
        session.procgen.bodies_stale = true;
        takeReset(session);
        height_terrain_ops.tick(session);
        syncTerrainPhysics(session);
        // They stand again before the next step, where their entities are now.
        _ = voxel_ground_ops.tick(session);
        _ = solid_growth_ops.tick(session);
    }
    const now = floating_origin.stateOf(&session.world) orelse return;
    log.info("floating origin: moved {d}, {d}, {d} cell(s) of {d} m; the origin is now ({d}, {d}, {d}) cells, shift {d}", .{
        cells[0], cells[1], cells[2], now.cell, now.origin[0], now.origin[1], now.origin[2], now.shifts,
    });
}

const Speed = struct { entity: Entity, velocity: math.Vec, spin: ?math.Vec };

/// Put the origin where a save counts its positions from, before what it saved comes back
/// (`save_ops`, which makes the physics world again itself).
pub fn moveOriginTo(session: *Session, place: floating_origin.Place) void {
    const cells = floating_origin.moveTo(&session.world, place) orelse return;
    followOrigin(session, cells, place.cell);
}

/// **A rollback took the world back**, from when its origin was at `left`: what no save has goes
/// with it, this machine's garments and sounds and the place it streams around.
pub fn originWentBack(session: *Session, left: ?floating_origin.Place) void {
    const start = left orelse return;
    const now = floating_origin.placeOf(&session.world) orelse return;
    const cells = floating_origin.between(start, now) orelse return;
    if (!std.mem.eql(i32, &cells, &.{ 0, 0, 0 })) shiftUnsaved(session, cells, now.cell);
}

/// **Where the scene files are counted from**: the `FloatingOrigin` of the scene that is open, as
/// its file has it. Called when that file has been read, and as a run begins, for what was edited.
pub fn noteFilesOrigin(session: *Session) void {
    session.procgen.files_origin = floating_origin.placeOf(&session.world) orelse .{};
}

/// Whether this project's sky keeps its height over the land when the origin moves, its feet are
/// planted on any leg, its models wear all their shapes, a script's overlap finds everybody, its
/// shadows meet what throws them, its windows let light in, and its thin boxes are solid: told to the
/// world, which is all that a renderer, a script or the physics sees. As a run begins, whenever another world takes the session's place, and
/// when the project's behaviour changes while nothing runs.
pub fn tellSky(session: *Session) void {
    const does = behaviour.of(session.project.manifest());
    session.world.sky_follows_origin = does.sky_follows_origin;
    session.world.plants_every_leg = does.plant_every_leg;
    session.world.wears_every_shape = does.wear_every_shape;
    session.world.overlaps_find_all = does.overlaps_find_all;
    session.world.shadows_meet_casters = does.shadows_meet_casters;
    session.world.glass_lets_light_in = does.glass_lets_light_in;
    session.world.thin_boxes_are_solid = does.thin_boxes_are_solid;
}

/// **A scene that has just been read, before it joins the world** (docs/PROCGEN.md → "The floating
/// origin"): once a game has moved its origin, the scene is counted from there too
/// (`scenes_follow_origin`). A stopped one keeps every file's own numbers: a save writes them back.
pub fn bringScene(session: *Session, scene: *world_mod.World) void {
    const now = floating_origin.placeOf(&session.world) orelse {
        // The first origin there is, and so what the files are counted from.
        session.procgen.files_origin = floating_origin.placeOf(scene) orelse .{};
        return;
    };
    if (session.play_state == .stopped or !behaviour.of(session.project.manifest()).scenes_follow_origin) return;
    floating_origin.bringTo(scene, session.procgen.files_origin, now);
}

/// Move what is kept in the world's numbers beside its places.
fn followOrigin(session: *Session, cells: floating_origin.Cells, cell: f32) void {
    // The gusts stay where they are over the land.
    weather_rules.shiftOrigin(&session.world, floating_origin.shifted(0, cells[0], cell), floating_origin.shifted(0, cells[2], cell));
    cue_ops.shiftOrigin(session, cells, cell);
    // A save has where they were counted from: a rollback puts them back itself.
    session.effects.shiftOrigin(offsetOf(cells, cell));
    shiftUnsaved(session, cells, cell);
}

/// How far everything moved, in metres.
fn offsetOf(cells: floating_origin.Cells, cell: f32) [3]f32 {
    var offset: [3]f32 = undefined;
    for (&offset, cells) |*moved, count| moved.* = floating_origin.shifted(0, count, cell);
    return offset;
}

/// Of that, what a rollback's save does not have (`originWentBack`).
fn shiftUnsaved(session: *Session, cells: floating_origin.Cells, cell: f32) void {
    const offset = offsetOf(cells, cell);
    if (session.cloths.instances.count() > 0) session.cloths.shiftOrigin(offset);
    if (session.audio) |sound| sound.shiftOrigin(math.vec3(offset[0], offset[1], offset[2]));
    // The host's focus (the camera it last drew from) moved with the world,
    // or the next streaming pass would look for chunks a whole shift away.
    if (session.procgen.focus) |focus| {
        var moved = focus;
        for (0..3) |axis| moved[axis] = floating_origin.shifted(focus[axis], cells[axis], cell);
        session.procgen.focus = moved;
    }
}

/// **Where the worlds stream around this frame**: while PLAYING, the scene's
/// active camera — what the game shows and what its bodies stand on — and
/// the host's focus only when there is no camera; stopped or paused, the
/// host's focus (the editor's fly camera, where the person is looking).
/// Found by the Seedworld live drive: playing on the editor's camera left
/// the explorer's ground at the coarsest level while the game looked at it.
fn streamingFocus(session: *Session) ?[3]f32 {
    if (session.play_state == .playing) return cameraFocus(session) orelse session.procgen.focus;
    return session.procgen.focus orelse cameraFocus(session);
}

/// Build everything every instance wants at `focus` (world space; null is
/// the camera) before answering: a screenshot, the CLI, a test.
pub fn flushAll(session: *Session, focus_world: ?[3]f32) void {
    sync(session);
    const focus = focus_world orelse streamingFocus(session);
    var instances = session.procgen.registry.iterator();
    while (instances.next()) |entry| {
        const instance = entry.*;
        const local = localFocus(session, instance, focus);
        instance.world.update(local) catch |err| {
            log.warn("entity {d}: streaming failed ({s})", .{ instance.entity, @errorName(err) });
            continue;
        };
        instance.world.flush() catch |err| log.warn("entity {d}: build failed ({s})", .{ instance.entity, @errorName(err) });
    }
    lookAround(session);
}

/// Stop and every scene load: the physics world is new (add the bodies
/// again), and an edit log changed while playing goes back to its file.
pub fn onReset(session: *Session) void {
    session.procgen.bodies_stale = true;
    held_ground_ops.letGo(session);
    // The save of a tick that may be taken back has its digs (`EditMarks`).
    session.procgen.registry.leaveDug();
    var instances = session.procgen.registry.iterator();
    while (instances.next()) |entry| {
        const instance = entry.*;
        if (!instance.edits_dirty) continue;
        instance.edits_dirty = false;
        loadEdits(session, instance);
    }
}

/// A file under `assets/` changed on disk: a graph is re-read on the next
/// frame, an edit log is reloaded unless it already holds what the file says.
pub fn onAssetChanged(session: *Session, path: []const u8) void {
    for (session.procgen.model_solids.work.items) |item| {
        if (std.mem.eql(u8, item.path, path) or std.mem.eql(u8, @import("../assets/asset_path.zig").parseRef(item.mesh).path, path)) item.stale = true;
    }
    height_terrain_ops.onAssetChanged(session, path);
    terrain_ground_ops.onAssetChanged(session, path);
    var instances = session.procgen.registry.iterator();
    while (instances.next()) |entry| {
        const instance = entry.*;
        if (std.mem.eql(u8, instance.graphPath(), path)) {
            // A zero signature never matches: the next update rebuilds it.
            instance.signature = 0;
            log.info("entity {d}: graph {s} changed; regenerating", .{ instance.entity, path });
            continue;
        }
        if (instance.structuresPath().len > 0 and std.mem.eql(u8, instance.structuresPath(), path)) {
            loadStructures(session, instance);
            continue;
        }
        if (std.mem.eql(u8, instance.editsPath(), path)) {
            const text = session.project.readFile(session.allocator, path, max_file_bytes) catch continue;
            defer session.allocator.free(text);
            var fresh = edits_mod.EditLog.init(session.allocator);
            defer fresh.deinit();
            fresh.loadJson(text) catch {
                var words: [newer_file.max_words]u8 = undefined;
                log.warn("entity {d}: {s}: {s}; the log in memory is kept", .{ instance.entity, path, newer_file.inText(session.allocator, .edits, text, &words) orelse "not a valid edit log" });
                continue;
            };
            if (fresh.digest() == instance.world.edits.digest()) continue;
            instance.world.resetEdits(text) catch continue;
            instance.edits_dirty = false;
            log.info("entity {d}: edit log {s} changed on disk; {d} edit(s) replayed", .{ instance.entity, path, fresh.count() });
        }
    }
}

// ─── The instances ─────────────────────────────────────────────────────────

/// Match the instances to the components now — what every door that may
/// run before the first `pump` calls first (a screenshot, `bench`, a script
/// in a one-shot `zigame lua`): the registry is filled by `update`, and a
/// fresh CLI process has not pumped yet (found by `zigame lua` answering nil
/// to `zigame.planet.density` on a planet that was plainly there).
pub fn sync(session: *Session) void {
    height_terrain_ops.load(session);
    terrain_ground_ops.update(session);
    syncInstances(session);
}

/// Every instance there is to be, for a door that is asked for one now: the
/// height map a volume is set into is waited for.
fn needInstances(session: *Session) void {
    height_terrain_ops.load(session);
    syncInstances(session);
}

fn syncInstances(session: *Session) void {
    const world = &session.world;
    for (world.entitiesWith(components.Planet)) |entity| {
        const component = world.getComponent(entity, components.Planet) orelse continue;
        ensureInstance(session, entity, .{
            .kind = .planet,
            .radius = component.radius,
            .seed = component.seed,
            .max_height = component.max_height,
            .resolution = component.resolution,
            .detail = @intCast(@min(component.detail, planet.field.max_detail)),
            .lod_distance = component.lod_distance,
            .seamless = component.seamless,
        }, .{
            .graph = component.getGraph(),
            .edits = component.getEdits(),
            .structures = component.getStructures(),
        }, component.getMaterial(), component.cast_shadows, component.receive_shadows, component.collision, null);
    }
    var set_in = false;
    for (world.entitiesWith(components.TerrainVolume)) |entity| {
        // An entity with both is a planet.
        if (world.hasComponent(entity, components.Planet)) continue;
        const component = world.getComponent(entity, components.TerrainVolume) orelse continue;
        if (component.cuts_terrain) set_in = true else ensureVolume(session, entity, component, null);
    }
    if (set_in) for (terrain_window_ops.begin(session)) |entity| {
        const component = world.getComponent(entity, components.TerrainVolume) orelse continue;
        switch (terrain_window_ops.settle(session, entity, volumeSpec(component))) {
            .waits => {},
            .alone => ensureVolume(session, entity, component, null),
            .set => |set| ensureVolume(session, entity, component, set),
        }
    };
    // Drop what no entity carries any more, a few at a time.
    while (true) {
        var doomed: [32]Entity = undefined;
        var count: usize = 0;
        var instances = session.procgen.registry.iterator();
        while (instances.next()) |entry| {
            const entity = entry.*.entity;
            const carried = world.isAlive(entity) and (world.hasComponent(entity, components.Planet) or world.hasComponent(entity, components.TerrainVolume));
            if (carried) continue;
            doomed[count] = entity;
            count += 1;
            if (count == doomed.len) break;
        }
        if (count == 0) break;
        for (doomed[0..count]) |entity| session.procgen.registry.remove(entity);
    }
}

fn volumeSpec(component: *const components.TerrainVolume) planet.Spec {
    return .{
        .kind = .volume,
        .size = .{ component.size[0], component.size[1], component.size[2] },
        .seed = component.seed,
        .max_height = component.max_height,
        .resolution = component.resolution,
        .detail = @intCast(@min(component.detail, planet.field.max_detail)),
        .lod_distance = component.lod_distance,
        .seamless = component.seamless,
    };
}

/// The instance of a volume that stands by itself or is `set` into a landscape.
fn ensureVolume(session: *Session, entity: Entity, component: *const components.TerrainVolume, set: ?terrain_window_ops.Set) void {
    var spec = volumeSpec(component);
    if (set) |found| spec.window = found.window;
    ensureInstance(session, entity, spec, .{
        .graph = component.getGraph(),
        .edits = component.getEdits(),
        .structures = component.getStructures(),
    }, component.getMaterial(), component.cast_shadows, component.receive_shadows, component.collision, set);
}

/// **A planet or a volume made new is drawn as one surface** (docs/PROCGEN.md → "Where detail
/// levels meet"): a door that adds a component for a person or an agent calls this on it before
/// the fields the request names, so what that says stands. The component's own default stays off,
/// for the scenes that were written without it. Any other component is left as it is.
pub fn startNew(meta: *const ComponentMeta, bytes: [*]u8) void {
    inline for (.{ components.Planet, components.TerrainVolume }) |Component| {
        if (meta.type_id == components.typeId(Component)) {
            const component: *Component = @ptrCast(@alignCast(bytes));
            component.seamless = true;
        }
    }
}

/// The files a world is made from, as its component names them.
const Paths = struct {
    graph: []const u8,
    edits: []const u8,
    structures: []const u8,
};

/// What a world is made from, in one number: a world whose number changed is made anew from
/// its files, and what the running game dug in it is gone.
fn signatureOf(spec: planet.Spec, paths: Paths) u64 {
    var hasher: std.hash.Wyhash = .init(spec.clamped().digest());
    hasher.update(paths.graph);
    hasher.update(&.{0});
    hasher.update(paths.edits);
    hasher.update(&.{0});
    hasher.update(paths.structures);
    // Never 0: that is the "rebuild me" mark.
    return hasher.final() | 1;
}

fn ensureInstance(session: *Session, entity: Entity, spec: planet.Spec, paths: Paths, material: []const u8, cast_shadows: bool, receive_shadows: bool, collision: bool, set: ?terrain_window_ops.Set) void {
    const graph_path = paths.graph;
    const edits_path = paths.edits;
    const signature = signatureOf(spec, paths);
    var gone_on: ?*planet.Instance = null;
    if (session.procgen.registry.get(entity)) |existing| {
        if (existing.signature == signature) {
            // An edit of a game that plays may stay when it stops.
            if (session.play_state == .stopped) session.procgen.registry.leaveBehind(existing);
            existing.world.setSeamless(spec.seamless);
            existing.setFallbackMaterial(material);
            existing.cast_shadows = cast_shadows;
            existing.receive_shadows = receive_shadows;
            existing.collision = collision;
            if (set) |found| found.adopt(existing);
            return;
        }
        if (set == null and goesOn(session, existing)) gone_on = existing;
    }
    // In a landscape the land is there already, and only what is named carves it.
    const graph = loadGraph(session, entity, graph_path, if (set == null) planet.default_graph_json else terrain_window_ops.rock_json) orelse {
        if (set) |found| found.drop();
        return;
    };
    const before: ?*planet.Instance = if (gone_on) |existing| planet.Registry.hold(existing) else null;
    // The one before may go with it.
    const window = if (set) |found| (if (found.made) found.window else found.window.hold()) else null;
    const instance = session.procgen.registry.create(entity, graph, spec, .{
        .pool = session.procgen.poolOf(session),
        // The workers' memory: the Session's own counts for one thread.
        .chunk_allocator = session.host_allocator,
        .frame_budget_ms = frame_budget_ms,
        .io = session.io,
    }, signature) catch |err| {
        log.warn("entity {d}: no world ({s})", .{ entity, @errorName(err) });
        if (window) |held| held.destroy();
        if (before) |held| session.procgen.registry.letGo(held);
        return;
    };
    if (set) |found| {
        instance.window = window;
        instance.terrain = found.terrain;
    }
    instance.setFallbackMaterial(material);
    instance.setGraphPath(graph_path);
    instance.setEditsPath(edits_path);
    instance.setStructuresPath(paths.structures);
    instance.cast_shadows = cast_shadows;
    instance.receive_shadows = receive_shadows;
    instance.collision = collision;
    loadEdits(session, instance);
    instance.came_with = instance.world.edits.count();
    loadStructures(session, instance);
    if (before) |held| {
        const camera = localFocus(session, instance, cameraFocus(session) orelse session.procgen.focus);
        session.procgen.registry.goOnFrom(instance, held, camera, near_chunks * instance.world.chunkSize(0)) catch |err| log.warn("entity {d}: nothing is left of the ground before ({s})", .{ entity, @errorName(err) });
    }
    const kind_name = if (spec.kind == .planet) "planet" else "terrain volume";
    if (set) |found| {
        const opening = found.window.opening;
        log.info("entity {d}: {s} set into terrain {d}, {d} quads a side from sample {d}, {d} ({s})", .{ entity, kind_name, found.terrain, opening.quads, opening.column, opening.row, if (graph_path.len == 0) "plain rock" else graph_path });
        return;
    }
    log.info("entity {d}: {s} from seed {d} ({s})", .{ entity, kind_name, spec.seed, if (graph_path.len == 0) "the default graph" else graph_path });
}

/// Whether what takes the place of `existing` goes on from it (`Registry.goOnFrom`): while a
/// game of 1.0.0 plays (`behaviour.zig`, `ground_made_anew`). There a chunk that was drawn
/// before and after the change stayed the picture and the body it was. A graph file that changed
/// on disk (a signature of 0) is an edit, not the game's doing, and what is set into a landscape
/// came after 1.0.0.
fn goesOn(session: *Session, existing: *const planet.Instance) bool {
    if (session.play_state == .stopped or existing.signature == 0 or existing.window != null) return false;
    return !behaviour.of(session.project.manifest()).ground_made_anew;
}

/// Milliseconds a frame may spend on building chunks, and on joining them in a
/// `seamless` world.
const frame_budget_ms: f32 = 6;

/// The parsed graph for `path` — `default` when the path is empty, and
/// `default` with a warning when the file cannot be read or parsed (the
/// planet still shows; `check` names the problem).
fn loadGraph(session: *Session, entity: Entity, path: []const u8, default: []const u8) ?planet.Graph {
    const allocator = session.allocator;
    if (path.len > 0) read: {
        const text = session.project.readFile(allocator, path, max_file_bytes) catch |err| {
            log.warn("entity {d}: graph {s} not read ({s}); the default graph is used", .{ entity, path, @errorName(err) });
            break :read;
        };
        defer allocator.free(text);
        var diag: planet.Diag = .{};
        const graph = planet.Graph.parseDiagnosed(allocator, text, &diag) catch |err| switch (err) {
            error.OutOfMemory => return null,
            error.InvalidGraph => {
                if (diag.nodeName().len > 0) {
                    log.warn("entity {d}: graph {s}: node \"{s}\": {s}; the default graph is used", .{ entity, path, diag.nodeName(), diag.text() });
                } else {
                    log.warn("entity {d}: graph {s}: {s}; the default graph is used", .{ entity, path, diag.text() });
                }
                break :read;
            },
        };
        return graph;
    }
    return planet.Graph.parse(allocator, default) catch null;
}

/// Stand the structures the instance's tile set file describes (none when it
/// names none; none and one warning when the file cannot be read or is not
/// a tile set — `check` names the problem).
fn loadStructures(session: *Session, instance: *planet.Instance) void {
    const path = instance.structuresPath();
    if (path.len == 0) {
        instance.setTileSet(null) catch {};
        return;
    }
    const text = session.project.readFile(session.allocator, path, wfc.max_json_bytes) catch |err| {
        log.warn("entity {d}: structures {s} not read ({s}); none are placed", .{ instance.entity, path, @errorName(err) });
        instance.setTileSet(null) catch {};
        return;
    };
    defer session.allocator.free(text);
    var diag: wfc.Diag = .{};
    const set = wfc.TileSet.parseDiagnosed(text, session.allocator, &diag) catch |err| {
        switch (err) {
            error.OutOfMemory => {},
            error.InvalidTileSet => log.warn("entity {d}: structures {s}: {s}{s}{s}; none are placed", .{ instance.entity, path, diag.text(), if (diag.tileName().len > 0) " (tile " else "", if (diag.tileName().len > 0) diag.tileName() else "" }),
        }
        instance.setTileSet(null) catch {};
        return;
    };
    instance.setTileSet(set) catch |err| {
        log.warn("entity {d}: structures not placed ({s})", .{ instance.entity, @errorName(err) });
        return;
    };
    if (instance.world.structures) |placed| {
        log.info("entity {d}: {d} structure(s) of {d} piece(s) from {s}{s}", .{ instance.entity, placed.sites.len, placed.pieces.len, path, if (placed.contradictions > 0) " (some contradicted and stand empty)" else "" });
    }
}

/// Put the instance's edit log where its file says (empty when it names
/// none or the file is not there yet).
fn loadEdits(session: *Session, instance: *planet.Instance) void {
    const path = instance.editsPath();
    if (path.len == 0) {
        instance.world.resetEdits(null) catch {};
        return;
    }
    const text = session.project.readFile(session.allocator, path, max_file_bytes) catch |err| {
        if (err != error.FileNotFound) log.warn("entity {d}: edit log {s} not read ({s})", .{ instance.entity, path, @errorName(err) });
        instance.world.resetEdits(null) catch {};
        return;
    };
    defer session.allocator.free(text);
    instance.world.resetEdits(text) catch {
        var words: [newer_file.max_words]u8 = undefined;
        log.warn("entity {d}: {s}: {s}; starting empty", .{ instance.entity, path, newer_file.inText(session.allocator, .edits, text, &words) orelse "not a valid edit log" });
        instance.world.resetEdits(null) catch {};
    };
}

// ─── Where the camera is ───────────────────────────────────────────────────

/// The scene's active camera's world position, or null without one.
pub fn cameraFocus(session: *Session) ?[3]f32 {
    const entity = camera_component.activeEntity(&session.world) orelse return null;
    const matrix = hierarchy.worldMatrix(&session.world, entity);
    return .{ matrix[3][0], matrix[3][1], matrix[3][2] };
}

/// A world point in the instance's local space; with no focus at all, a
/// vantage above the world so something streams.
fn localFocus(session: *Session, instance: *planet.Instance, focus: ?[3]f32) [3]f32 {
    const point = focus orelse {
        const spec = instance.world.currentSpec();
        return switch (spec.kind) {
            .planet => .{ 0, spec.radius * 1.2, 0 },
            .volume => .{ 0, spec.size[1], 0 },
        };
    };
    return toLocal(session, instance.entity, point);
}

/// A world point in `entity`'s local space (its world TRS undone).
pub fn toLocal(session: *Session, entity: Entity, point: [3]f32) [3]f32 {
    const transform = hierarchy.worldTransform(&session.world, entity);
    const offset = math.vec3(point[0] - transform.position[0], point[1] - transform.position[1], point[2] - transform.position[2]);
    const unrotated = zm.rotate(zm.conjugate(transform.rotation), offset);
    var local: [3]f32 = .{ unrotated[0], unrotated[1], unrotated[2] };
    inline for (0..3) |axis| {
        const scale = transform.scale[axis];
        if (@abs(scale) > 1e-6) local[axis] /= scale;
    }
    return local;
}

/// A local point of `entity` in world space.
pub fn toWorld(session: *Session, entity: Entity, point: [3]f32) [3]f32 {
    const transform = hierarchy.worldTransform(&session.world, entity);
    const scaled = math.vec3(point[0] * transform.scale[0], point[1] * transform.scale[1], point[2] * transform.scale[2]);
    const rotated = zm.rotate(transform.rotation, scaled);
    return .{ rotated[0] + transform.position[0], rotated[1] + transform.position[1], rotated[2] + transform.position[2] };
}

// ─── Physics ───────────────────────────────────────────────────────────────

/// The physics world was made again since the last look: nothing of ours is in
/// it.
fn takeReset(session: *Session) void {
    const state = &session.procgen;
    if (!state.bodies_stale) return;
    state.bodies_stale = false;
    state.terrain_bodies.clearRetainingCapacity();
    voxel_ground_ops.fell(session);
    solid_growth_ops.fell(session);
    state.model_solids.active.clearRetainingCapacity();
}

/// The physics world is about to go for good, and its engine with it when it
/// was the last one: the ground's shapes are that engine's, and go first.
pub fn forgetPhysics(session: *Session) void {
    voxel_ground_ops.forget(session);
    solid_growth_ops.forget(session);
    height_terrain_ops.forget(session);
    session.procgen.bodies_stale = true;
}

/// Ground was dug, filled or made again outside the streaming. While playing, the next
/// question and the next step find it so by themselves.
fn syncPhysics(session: *Session) void {
    lookAround(session);
}

fn terrainBodyKey(entity: Entity) u64 {
    return 0x7E22_A100_0000_0000 | @as(u64, entity);
}

fn terrainSignature(terrain: components.Terrain, transform: anytype) u64 {
    var hasher: std.hash.Wyhash = .init(0x7E22_0001);
    hasher.update(std.mem.asBytes(&terrain.size));
    hasher.update(std.mem.asBytes(&terrain.resolution));
    hasher.update(std.mem.asBytes(&terrain.height));
    hasher.update(std.mem.asBytes(&terrain.frequency));
    hasher.update(std.mem.asBytes(&terrain.octaves));
    hasher.update(std.mem.asBytes(&terrain.seed));
    hasher.update(std.mem.asBytes(&transform.position));
    hasher.update(std.mem.asBytes(&transform.rotation));
    hasher.update(std.mem.asBytes(&transform.scale));
    return hasher.final();
}

/// Mirror every standard `Terrain` heightfield entity into the 3D physics world
/// as a static mesh collider (rebuilt only when its noise or transform changes).
fn syncTerrainPhysics(session: *Session) void {
    const state = &session.procgen;
    const simulation = session.physics orelse return;
    if (simulation.engine() == .two_d) return;
    const allocator = session.allocator;

    const terrains = session.world.entitiesWith(components.Terrain);
    if (terrains.len == 0 and state.terrain_bodies.count() == 0) return;

    var wanted = std.AutoHashMapUnmanaged(Entity, void).empty;
    defer wanted.deinit(allocator);

    for (terrains) |entity| {
        const terrain = (session.world.getComponent(entity, components.Terrain) orelse continue).*;
        // A height map is ground of its own (`height_terrain_ops.zig`).
        if (terrain.getHeightmap().len > 0) continue;
        const transform = hierarchy.worldTransform(&session.world, entity);
        wanted.put(allocator, entity, {}) catch return;
        const sig = terrainSignature(terrain, transform);
        if (state.terrain_bodies.get(entity)) |prev| {
            if (prev == sig) continue;
        }
        const res = std.math.clamp(terrain.resolution, 2, 256);
        var mesh = terrain_gen.generateTerrain(allocator, .{
            .size = @max(terrain.size, 0.1),
            .resolution = res,
            .height_scale = terrain.height * 0.5,
            .frequency = @max(terrain.frequency, 0.0001),
            .octaves = std.math.clamp(terrain.octaves, 1, 8),
            .seed = terrain.seed,
        }) catch continue;
        defer mesh.deinit();

        const positions = allocator.alloc([3]f32, mesh.vertices.len) catch continue;
        defer allocator.free(positions);
        for (mesh.vertices, positions) |vert, *out| {
            out.* = .{
                vert.px * transform.scale[0],
                vert.py * transform.scale[1],
                vert.pz * transform.scale[2],
            };
        }
        const position = [3]f32{ transform.position[0], transform.position[1], transform.position[2] };
        const rotation = [4]f32{ transform.rotation[0], transform.rotation[1], transform.rotation[2], transform.rotation[3] };
        simulation.setStaticMesh(terrainBodyKey(entity), entity, positions, mesh.indices, position, rotation) catch |err| {
            log.warn("entity {d}: terrain collider not built ({s})", .{ entity, @errorName(err) });
            continue;
        };
        state.terrain_bodies.put(allocator, entity, sig) catch return;
    }

    var doomed: std.ArrayList(Entity) = .empty;
    defer doomed.deinit(allocator);
    var existing = state.terrain_bodies.keyIterator();
    while (existing.next()) |entity| {
        if (wanted.contains(entity.*)) continue;
        doomed.append(allocator, entity.*) catch break;
    }
    // Two that go in one tick go in the same order on every machine.
    std.mem.sort(Entity, doomed.items, {}, std.sort.asc(Entity));
    for (doomed.items) |entity| {
        simulation.removeStaticMesh(terrainBodyKey(entity));
        _ = state.terrain_bodies.remove(entity);
    }
}

// ─── The ops ───────────────────────────────────────────────────────────────

fn instanceFor(session: *Session, entity: Entity) api.Error!*planet.Instance {
    needInstances(session);
    return session.procgen.registry.get(entity) orelse {
        log.warn("entity {d} carries no Planet or TerrainVolume", .{entity});
        return error.NotFound;
    };
}

/// `planet_stats`: the numbers of every instance (or one), in entity order.
/// Free with `Session.freePlanetStats`.
pub fn stats(session: *Session, allocator: Allocator, request: api.PlanetStatsRequest) api.Error![]api.PlanetStats {
    needInstances(session);
    var entities: std.ArrayList(Entity) = .empty;
    defer entities.deinit(allocator);
    var instances = session.procgen.registry.iterator();
    while (instances.next()) |entry| {
        if (request.entity) |wanted| {
            if (entry.*.entity != wanted) continue;
        }
        try entities.append(allocator, entry.*.entity);
    }
    if (request.entity != null and entities.items.len == 0) {
        log.warn("entity {d} carries no Planet or TerrainVolume", .{request.entity.?});
        return error.NotFound;
    }
    std.mem.sort(Entity, entities.items, {}, std.sort.asc(Entity));
    const out = try allocator.alloc(api.PlanetStats, entities.items.len);
    errdefer allocator.free(out);
    for (entities.items, out) |entity, *row| {
        const instance = session.procgen.registry.get(entity) orelse unreachable;
        row.* = statsOf(session, instance);
    }
    return out;
}

fn statsOf(session: *Session, instance: *planet.Instance) api.PlanetStats {
    const numbers = instance.world.stats();
    const spec = instance.world.currentSpec();
    var row = api.PlanetStats{
        .entity = instance.entity,
        .kind = if (spec.kind == .planet) .planet else .volume,
        .seed = spec.seed,
        .radius = spec.radius,
        .size = spec.size,
        .max_height = spec.max_height,
        .wanted = numbers.wanted,
        .visible = numbers.visible,
        .cached = numbers.cached,
        .pending = numbers.pending,
        .empty = numbers.empty,
        .triangles = numbers.triangles,
        .vertices = numbers.vertices,
        .per_level = numbers.per_level,
        .chunk_builds = numbers.chunk_builds,
        .sample_ms = @as(f32, @floatFromInt(numbers.sample_ns)) / 1e6,
        .mesh_ms = @as(f32, @floatFromInt(numbers.mesh_ns)) / 1e6,
        .edits = numbers.edits,
        .last_edit_chunks = numbers.last_edit_chunks,
        .last_edit_ms = @as(f32, @floatFromInt(numbers.last_edit_ns)) / 1e6,
        .digest = instance.world.digest(),
        .collision_bodies = session.procgen.ground.bodyCount(instance.entity),
        .terrain = if (instance.window != null) instance.terrain else null,
        .scatter_instances = numbers.scatter_instances,
        .structures = numbers.structures,
        .structure_pieces = numbers.structure_pieces,
        .world_digest = instance.world.worldDigest(),
    };
    row.setName(session.world.getName(instance.entity) orelse "");
    row.setGraph(instance.graphPath());
    row.setEdits(instance.editsPath());
    return row;
}

/// `regenerate_region`: drop the built chunks in a region (or all) and,
/// with `now`, build them again before answering.
pub fn regenerate(session: *Session, request: api.RegenerateRegionRequest) api.Error!api.RegenerateResult {
    const instance = try instanceFor(session, request.entity);
    if (!(request.radius >= 0) or !std.math.isFinite(request.radius)) {
        log.warn("regenerate_region: the radius must be 0 or more metres", .{});
        return error.InvalidField;
    }
    const center: ?[3]f32 = if (request.center) |point| (if (request.space == .world) toLocal(session, request.entity, point) else point) else null;
    const started = std.Io.Timestamp.now(session.io, .awake).nanoseconds;
    const dropped = instance.world.regenerate(center, request.radius) catch return error.OutOfMemory;
    var rebuilt: u32 = 0;
    if (request.now) {
        const before = instance.world.stats().chunk_builds;
        instance.world.flush() catch return error.OutOfMemory;
        rebuilt = instance.world.stats().chunk_builds - before;
        syncPhysics(session);
    }
    const elapsed = std.Io.Timestamp.now(session.io, .awake).nanoseconds - started;
    const ms: f32 = @floatCast(@as(f64, @floatFromInt(@max(elapsed, 0))) / 1e6);
    log.info("entity {d}: {d} chunk(s) dropped, {d} rebuilt in {d:.1} ms", .{ request.entity, dropped, rebuilt, ms });
    return .{ .dropped = dropped, .rebuilt = rebuilt, .ms = ms };
}

/// `edit_planet`: one dig, fill or smooth, remeshing only what it touches;
/// while stopped, written to the edit log file and the scene saved.
pub fn edit(session: *Session, request: api.EditPlanetRequest) api.Error!api.EditPlanetResult {
    const instance = try instanceFor(session, request.entity);
    const center = if (request.space == .world) toLocal(session, request.entity, request.center) else request.center;
    const change = planet.Edit{
        .op = switch (request.op) {
            .dig => .dig,
            .fill => .fill,
            .smooth => .smooth,
        },
        .shape = switch (request.shape) {
            .sphere => .sphere,
            .box => .box,
        },
        .center = center,
        .radius = request.radius,
        .half_extents = request.half_extents orelse .{ request.radius, request.radius, request.radius },
    };
    if (change.problem()) |problem| {
        log.warn("edit_planet: {s}", .{problem});
        return error.InvalidField;
    }
    const result = instance.world.edit(change) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidEdit => return error.InvalidField,
        error.TooManyEdits => {
            log.warn("edit_planet: the edit log is full ({d} edits)", .{edits_mod.max_edits});
            return error.InvalidField;
        },
    };
    syncPhysics(session);
    var out = api.EditPlanetResult{
        .chunks = result.chunks,
        .ms = @floatCast(@as(f64, @floatFromInt(result.ns)) / 1e6),
        .edits = @intCast(instance.world.edits.count()),
        .saved = false,
    };
    out.setEditsPath(instance.editsPath());
    if (session.play_state == .stopped) {
        if (saveEdits(session, instance, &out)) {
            out.saved = true;
        } else |err| {
            instance.edits_dirty = true;
            const why: []const u8 = switch (err) {
                error.NotAnEditLog => "is no edit log, and was left as it is",
                error.SceneNotSaved => "was written, but not the scene that names it",
                else => "was not written",
            };
            var text: [api.EditPlanetResult.most_problem]u8 = undefined;
            out.setProblem(std.fmt.bufPrint(&text, "{s} {s} ({s})", .{ out.getEditsPath(), why, @errorName(err) }) catch why);
            log.warn("entity {d}: the edit was not saved: {s}; it is kept in memory", .{ instance.entity, out.getProblem() });
        }
    } else {
        instance.edits_dirty = true;
    }
    log.info("entity {d}: {s} {s} at ({d:.1}, {d:.1}, {d:.1}) r {d:.2}: {d} chunk(s) in {d:.1} ms{s}", .{
        request.entity,                   @tagName(request.op), @tagName(request.shape),
        request.center[0],                request.center[1],    request.center[2],
        request.radius,                   result.chunks,        out.ms,
        if (out.saved) ", saved" else "",
    });
    return out;
}

/// Write the instance's log to its file and save the scene. It is given a file of its
/// own first when its component names none, or one that is another world's too (a copy
/// of it, another instance of its prefab): a dig in one leaves the other alone.
/// `out` hears which file that is before anything is written.
fn saveEdits(session: *Session, instance: *planet.Instance, out: *api.EditPlanetResult) !void {
    const named = instance.editsPath();
    if (named.len > 0) try expectEditLog(session, named);
    const own = named.len > 0 and !editsTaken(session, instance.entity, named);
    var buffer: [components.planet_mod.max_path_len]u8 = undefined;
    const path = if (own) named else try freeEditsPath(session, &buffer, instance.entity);
    out.setEditsPath(path);
    const json = try instance.world.edits.toJson(session.allocator);
    defer session.allocator.free(json);
    if (session.watcher) |watcher| watcher.expectWrite(path) catch {};
    try session.project.writeFile(path, json);
    if (session.watcher) |watcher| watcher.confirmWrite(path) catch {};
    // Named once it is there: a component never names a file that was not written.
    if (!own) {
        if (named.len > 0) log.info("entity {d}: {s} is another world's too; from here on its own edits are in {s}", .{ instance.entity, named, path });
        nameEdits(session, instance, path);
    }
    instance.edits_dirty = false;
    if (session.scene_path) |scene| {
        const copy = try session.allocator.dupe(u8, scene);
        defer session.allocator.free(copy);
        session.ops().saveScene(copy) catch return error.SceneNotSaved;
    }
}

/// An error when what is at `path` does not load: this session started with an empty log
/// for it (`loadEdits`), and writing over it would lose every edit it holds.
fn expectEditLog(session: *Session, path: []const u8) !void {
    const held = session.project.readFile(session.allocator, path, max_file_bytes) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer session.allocator.free(held);
    var on_disk = edits_mod.EditLog.init(session.allocator);
    defer on_disk.deinit();
    on_disk.loadJson(held) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotAnEditLog,
    };
}

/// `path` on the component and on the instance, which stays as it is built.
fn nameEdits(session: *Session, instance: *planet.Instance, path: []const u8) void {
    instance.setEditsPath(path);
    if (session.world.getComponentMut(instance.entity, components.Planet)) |component| {
        component.setEdits(path);
    } else if (session.world.getComponentMut(instance.entity, components.TerrainVolume)) |component| {
        component.setEdits(path);
    }
    instance.signature = signatureOf(instance.world.currentSpec(), .{ .graph = instance.graphPath(), .edits = path, .structures = instance.structuresPath() });
}

/// Whether a world other than `entity`'s keeps its edits in `path`.
fn editsTaken(session: *Session, entity: Entity, path: []const u8) bool {
    const world = &session.world;
    inline for (.{ components.Planet, components.TerrainVolume }) |Component| {
        for (world.entitiesWith(Component)) |other| {
            const component = world.getComponent(other, Component) orelse continue;
            if (other != entity and std.mem.eql(u8, component.getEdits(), path)) return true;
        }
    }
    return false;
}

/// A file for edits that nothing is in yet: `defaultEditsPath`, or that with a number.
/// Another scene's volume may have the same name, and its file is no one's here.
fn freeEditsPath(session: *Session, buffer: *[components.planet_mod.max_path_len]u8, entity: Entity) ![]const u8 {
    const first = defaultEditsPath(buffer, session.world.getName(entity) orelse "", entity);
    if (!editsTaken(session, entity, first) and !session.project.exists(first)) return first;
    var stem_buffer: [components.planet_mod.max_path_len]u8 = undefined;
    const stem = stem_buffer[0 .. first.len - edits_suffix.len];
    @memcpy(stem, first[0..stem.len]);
    var number: u32 = 2;
    while (true) : (number += 1) {
        const path = try std.fmt.bufPrint(buffer, "{s}-{d}" ++ edits_suffix, .{ stem, number });
        if (!editsTaken(session, entity, path) and !session.project.exists(path)) return path;
    }
}

const edits_suffix = ".edits.json";

/// `assets/<name>.edits.json` from the entity's name (lower-case letters,
/// digits and dashes), or `assets/world-<id>.edits.json`.
pub fn defaultEditsPath(buffer: []u8, name: []const u8, entity: Entity) []const u8 {
    var slug: [48]u8 = undefined;
    var len: usize = 0;
    var last_dash = true;
    for (name) |byte| {
        if (len == slug.len) break;
        const lower = std.ascii.toLower(byte);
        if (std.ascii.isAlphanumeric(lower)) {
            slug[len] = lower;
            len += 1;
            last_dash = false;
        } else if (!last_dash) {
            slug[len] = '-';
            len += 1;
            last_dash = true;
        }
    }
    while (len > 0 and slug[len - 1] == '-') len -= 1;
    if (len == 0) {
        return std.fmt.bufPrint(buffer, "assets/world-{d}" ++ edits_suffix, .{entity}) catch buffer[0..0];
    }
    return std.fmt.bufPrint(buffer, "assets/{s}" ++ edits_suffix, .{slug[0..len]}) catch buffer[0..0];
}

// ─── Scripts ───────────────────────────────────────────────────────────────

/// The instance whose root cube holds the world point, or null.
fn instanceAt(session: *Session, point: [3]f32) ?*planet.Instance {
    // The first in the table, but in a match that goes back: there a guess may have changed
    // the table's order, on one machine.
    const lowest = height_terrain_ops.goesBack(session);
    var found: ?*planet.Instance = null;
    var instances = session.procgen.registry.iterator();
    while (instances.next()) |entry| {
        const instance = entry.*;
        if (found) |known| if (known.entity < instance.entity) continue;
        if (!instance.world.holds(toLocal(session, instance.entity, point))) continue;
        found = instance;
        if (!lowest) break;
    }
    return found;
}

/// The instance whose root cube holds the world point, else the one whose
/// centre is nearest it — so a ship in orbit, outside every octree, still
/// knows which planet is below it. One set into a landscape is ground over its
/// own square and nowhere else: around it the landscape is. Null when no other
/// is there.
fn instanceNear(session: *Session, point: [3]f32) ?*planet.Instance {
    if (instanceAt(session, point)) |inside| return inside;
    var best: ?*planet.Instance = null;
    var best_distance: f32 = std.math.inf(f32);
    var best_entity: Entity = std.math.maxInt(Entity);
    var instances = session.procgen.registry.iterator();
    while (instances.next()) |entry| {
        const instance = entry.*;
        const local = toLocal(session, instance.entity, point);
        if (instance.window != null and !instance.world.field.covers(local)) continue;
        const distance = @sqrt(local[0] * local[0] + local[1] * local[1] + local[2] * local[2]);
        // Ties go to the lowest entity, so the answer never depends on the
        // table's order.
        if (distance < best_distance or (distance == best_distance and instance.entity < best_entity)) {
            best = instance;
            best_distance = distance;
            best_entity = instance.entity;
        }
    }
    return best;
}

/// Exposed for `net/live.zig` so `EditSync` attaches as soon as a world exists.
pub fn syncInstancesForNet(session: *Session) void {
    needInstances(session);
}

/// Exposed for `net/live.zig` so remote ordered edits refresh chunk colliders immediately.
pub fn syncPhysicsForNet(session: *Session) void {
    syncPhysics(session);
}

/// How a client of a match destroys `entity` (`net/client_roster.zig`, `net/client_actions.zig`):
/// its ground goes with it, and the bodies of its chunks, not at the next look at the
/// components. Another thing may come with its number within this frame: like ground would
/// have the old one's holes, and any other be solid where that was, for a chunk's version
/// counts from the start in every world. In a game of 1.0.0 it stays until that look, as at
/// the host: what replaces it goes on from it (`goesOn`), and has the host's holes.
pub fn destroyWithGround(session: *Session, entity: Entity) void {
    session.world.destroyEntity(entity);
    if (session.procgen.registry.get(entity) == null) return;
    if (!behaviour.of(session.project.manifest()).ground_made_anew) return;
    session.procgen.registry.remove(entity);
    syncPhysics(session);
}

/// `zigame.planet.dig/fill/smooth`: a sphere at a world point, in whichever
/// world holds it. Live only: the game's, never a file. When networked with
/// `EditSync`, routes the edit through the host's ordered edit log.
pub fn scriptEdit(ctx: *anyopaque, op: edits_mod.Op, center: [3]f32, radius: f32) ?u32 {
    const session: *Session = @ptrCast(@alignCast(ctx));
    needInstances(session);
    const instance = instanceAt(session, center) orelse return null;
    const change = planet.Edit{ .op = op, .shape = .sphere, .center = toLocal(session, instance.entity, center), .radius = radius };
    return applyScriptChange(session, instance, change);
}

/// `zigame.planet.dig_box/fill_box`: an axis-aligned box edit at a world point.
pub fn scriptEditBox(ctx: *anyopaque, op: edits_mod.Op, center: [3]f32, half_extents: [3]f32) ?u32 {
    const session: *Session = @ptrCast(@alignCast(ctx));
    needInstances(session);
    const instance = instanceAt(session, center) orelse return null;
    const change = planet.Edit{ .op = op, .shape = .box, .center = toLocal(session, instance.entity, center), .half_extents = half_extents };
    return applyScriptChange(session, instance, change);
}

fn applyScriptChange(session: *Session, instance: *planet.Instance, change: planet.Edit) ?u32 {
    if (change.problem() != null) return null;
    if (session.net_live) |live| {
        live.ensureEditSync(session);
        if (live.editsOf(instance.entity)) |edits| {
            const before = instance.world.edits.count();
            edits.request(change, live.netNow()) catch return null;
            if (instance.world.edits.count() != before) {
                instance.edits_dirty = true;
                syncPhysics(session);
                return 1;
            }
            return 0;
        }
    }
    _ = instance.world.edit(change) catch return null;
    instance.edits_dirty = true;
    syncPhysics(session);
    return finestReached(&instance.world, change);
}

/// How many of the finest chunks `change` can alter: from the world and the edit alone, since
/// a script must read the same number on every machine, whatever a camera there wants, what
/// is built by now and how it is drawn.
fn finestReached(world: *const planet.ChunkWorld, change: planet.Edit) u32 {
    const box = change.bounds(world.editReach(0));
    const reached = ground_chunks.Span.about(world, box.min, box.max, @splat(world.cellSize(0)));
    return @intCast(@min(reached.count(), std.math.maxInt(u32)));
}

/// `zigame.planet.biome`: biome index (0..7) at a world point, or null.
pub fn scriptBiome(ctx: *anyopaque, point: [3]f32) ?u8 {
    const session: *Session = @ptrCast(@alignCast(ctx));
    needInstances(session);
    const instance = instanceNear(session, point) orelse return null;
    return instance.world.field.biomeAt(toLocal(session, instance.entity, point));
}

/// `zigame.planet.normal`: surface normal from the density gradient at a world point, or null.
pub fn scriptNormal(ctx: *anyopaque, point: [3]f32) ?[3]f32 {
    const session: *Session = @ptrCast(@alignCast(ctx));
    needInstances(session);
    const instance = instanceNear(session, point) orelse return null;
    const local = toLocal(session, instance.entity, point);
    const h = @max(instance.world.cellSize(0) * 0.5, 0.05);
    const gx = instance.world.density(.{ local[0] + h, local[1], local[2] }) - instance.world.density(.{ local[0] - h, local[1], local[2] });
    const gy = instance.world.density(.{ local[0], local[1] + h, local[2] }) - instance.world.density(.{ local[0], local[1] - h, local[2] });
    const gz = instance.world.density(.{ local[0], local[1], local[2] + h }) - instance.world.density(.{ local[0], local[1], local[2] - h });
    const g_len = @sqrt(gx * gx + gy * gy + gz * gz);
    if (!(g_len > 1e-6)) return scriptUp(ctx, point);
    const local_n = [3]f32{ gx / g_len, gy / g_len, gz / g_len };
    const origin = toWorld(session, instance.entity, .{ 0, 0, 0 });
    const tip = toWorld(session, instance.entity, local_n);
    const wn = [3]f32{ tip[0] - origin[0], tip[1] - origin[1], tip[2] - origin[2] };
    const len = @sqrt(wn[0] * wn[0] + wn[1] * wn[1] + wn[2] * wn[2]);
    if (!(len > 1e-6)) return null;
    return .{ wn[0] / len, wn[1] / len, wn[2] / len };
}

/// Ground height hook handed to `Crowds` so units walk on `Planet` / `TerrainVolume` surfaces.
pub fn crowdGroundHook(session: *Session) ?crowd_system.GroundHook {
    if (session.procgen.registry.count() == 0 and !height_terrain_ops.any(session)) {
        if (session.world.entitiesWith(components.Planet).len == 0 and session.world.entitiesWith(components.TerrainVolume).len == 0) {
            return null;
        }
    }
    return .{
        .ctx = session,
        .signature = crowdProcgenSignature,
        .heightAt = crowdProcgenHeightAt,
    };
}

fn crowdProcgenSignature(ctx: *anyopaque) u64 {
    const session: *Session = @ptrCast(@alignCast(ctx));
    needInstances(session);
    var hasher: std.hash.Wyhash = .init(0xC20D_920C);
    var iter = session.procgen.registry.iterator();
    var count: u64 = 0;
    while (iter.next()) |entry| {
        const inst = entry.*;
        const d = inst.world.edits.digest();
        hasher.update(std.mem.asBytes(&inst.entity));
        hasher.update(std.mem.asBytes(&inst.signature));
        hasher.update(std.mem.asBytes(&d));
        count += 1;
    }
    hasher.update(std.mem.asBytes(&count));
    height_terrain_ops.crowdSignature(session, &hasher);
    return hasher.final();
}

/// Asked for every cell of a crowd's field right after the signature, which saw to
/// the instances.
fn crowdProcgenHeightAt(ctx: *anyopaque, x: f32, z: f32, ref_y: f32) ?f32 {
    const session: *Session = @ptrCast(@alignCast(ctx));
    if (height_terrain_ops.crowdHeightAt(session, x, z)) |height| return height;
    const instance = instanceNear(session, .{ x, ref_y, z }) orelse return null;
    var local = toLocal(session, instance.entity, .{ x, ref_y, z });
    const spec = instance.world.currentSpec();
    const shell = instance.world.field.shell();
    const step = instance.world.cellSize(0);
    switch (spec.kind) {
        .volume => {
            if (!instance.world.field.covers(local)) return null;
            local[1] = shell.outer + step;
        },
        .planet => {
            const len = @sqrt(local[0] * local[0] + local[1] * local[1] + local[2] * local[2]);
            if (len > 1e-4) {
                const factor = (shell.outer + step) / len;
                local = .{ local[0] * factor, local[1] * factor, local[2] * factor };
            } else {
                local = .{ 0, shell.outer + step, 0 };
            }
        },
    }
    const found = groundAlong(&instance.world, local) orelse return null;
    return toWorld(session, instance.entity, found)[1];
}

/// `ScriptRuntime.height_map_hook`: the ground of a terrain where a volume is set
/// into it.
pub fn scriptWindowGround(ctx: *anyopaque, terrain: Entity, x: f32, z: f32) ?terrain_window_ops.Ground {
    const session: *Session = @ptrCast(@alignCast(ctx));
    if (session.world.entitiesWith(components.TerrainVolume).len == 0) return null;
    needInstances(session);
    return terrain_window_ops.groundAt(session, terrain, x, z);
}

/// `zigame.planet.density`: the density at a world point (negative inside
/// rock), or null when no world holds it.
pub fn scriptDensity(ctx: *anyopaque, point: [3]f32) ?f32 {
    const session: *Session = @ptrCast(@alignCast(ctx));
    needInstances(session);
    const instance = instanceAt(session, point) orelse return null;
    return instance.world.density(toLocal(session, instance.entity, point));
}

// ─── Rollback ──────────────────────────────────────────────────────────────

/// **Every world there is, and how long its edit log is**, for a rollback save
/// (`net/state_snapshot.zig`): a script's dig on a predicted frame must go
/// when that frame is taken back, or the chunk worlds drift from the ECS
/// world the save restores. The save holds the worlds: one that a predicted frame drops or
/// makes anew from its files has nowhere else what the game had dug in it.
pub const EditMarks = struct {
    worlds: std.ArrayList(Marked) = .empty,

    const Marked = struct { instance: *planet.Instance, edits: usize };

    pub fn deinit(self: *EditMarks, session: *Session, allocator: Allocator) void {
        for (self.worlds.items) |marked| session.procgen.registry.letGo(marked.instance);
        self.worlds.deinit(allocator);
    }

    fn has(self: *const EditMarks, instance: *const planet.Instance) bool {
        return for (self.worlds.items) |marked| {
            if (marked.instance == instance) break true;
        } else false;
    }
};

/// Every world, and its edit-log length now.
pub fn editMarks(session: *Session, allocator: Allocator) error{OutOfMemory}!EditMarks {
    var marks: EditMarks = .{};
    try marks.worlds.ensureTotalCapacity(allocator, session.procgen.registry.count());
    var instances = session.procgen.registry.iterator();
    while (instances.next()) |entry| marks.worlds.appendAssumeCapacity(.{ .instance = planet.Registry.hold(entry.*), .edits = entry.*.world.edits.count() });
    return marks;
}

/// Put every world back, and its edit log to its mark: the edits made since are
/// forgotten and the chunks they reached rebuilt.
pub fn rewindEdits(session: *Session, marks: *const EditMarks) void {
    const registry = &session.procgen.registry;
    for (marks.worlds.items) |marked| {
        registry.putBack(marked.instance) catch |err| {
            log.warn("entity {d}: its ground did not come back ({s})", .{ marked.instance.entity, @errorName(err) });
            continue;
        };
        forgetEdits(marked.instance, marked.edits);
    }
    if (registry.count() == marks.worlds.items.len) return;
    // One that nobody had looked for yet is as its files make it.
    var instances = registry.iterator();
    while (instances.next()) |entry| if (!marks.has(entry.*)) forgetEdits(entry.*, entry.*.came_with);
}

fn forgetEdits(instance: *planet.Instance, count: usize) void {
    _ = instance.world.truncateEdits(count) catch |err| log.warn("entity {d}: rewinding the edit log failed ({s})", .{ instance.entity, @errorName(err) });
}

/// **Which ground stands in the physics world**, for a rollback save: the
/// bodies go back with the engine, and this is how the session knows them.
pub const GroundMarks = struct {
    noise: std.AutoHashMapUnmanaged(Entity, u64) = .empty,
    mapped: height_terrain_ops.State.Grounds = .empty,
    voxels: voxel_ground_ops.Marks = .{},
    grown: solid_growth_ops.Marks = .{},
    stale: bool = false,

    pub fn deinit(self: *GroundMarks, allocator: Allocator) void {
        self.noise.deinit(allocator);
        self.mapped.deinit(allocator);
        self.voxels.deinit(allocator);
        self.grown.deinit(allocator);
    }

    fn anyStood(self: *const GroundMarks) bool {
        return self.noise.count() + self.mapped.count() + self.voxels.standing.items.len + self.grown.standing.items.len > 0;
    }
};

/// The ground that stands now.
pub fn groundMarks(session: *Session, allocator: Allocator) error{OutOfMemory}!GroundMarks {
    const state = &session.procgen;
    var marks = GroundMarks{ .stale = state.bodies_stale };
    errdefer marks.deinit(allocator);
    marks.noise = try state.terrain_bodies.clone(allocator);
    marks.mapped = try state.height_maps.grounds.clone(allocator);
    marks.voxels = try .of(session);
    marks.grown = try .of(session);
    return marks;
}

/// The ground as it stood; the edits have gone back already, and so has the physics world.
/// `whole` is what that answered (`PhysicsWorld.goBack`): false, and nothing is in it.
pub fn rewindGround(session: *Session, marks: *const GroundMarks, whole: bool) error{OutOfMemory}!void {
    const state = &session.procgen;
    const allocator = session.allocator;
    // Nothing of ours is in a new one: the next tick takes note of that (`takeReset`).
    state.bodies_stale = marks.stale or (!whole and marks.anyStood());
    if (!state.bodies_stale) {
        try marks.voxels.putBack(session);
        try marks.grown.putBack(session);
    }
    state.terrain_bodies.clearRetainingCapacity();
    try state.terrain_bodies.ensureUnusedCapacity(allocator, marks.noise.count());
    var noise = marks.noise.iterator();
    while (noise.next()) |entry| state.terrain_bodies.putAssumeCapacity(entry.key_ptr.*, entry.value_ptr.*);
    try state.height_maps.rewind(session, &marks.mapped);
}

/// **Every world as it was before a chunk of the agent's Lua**
/// (`lua_take_back.zig`). More than a rollback's marks: a chunk may also drop
/// a world or have it made anew (it gave the `Planet` another radius, then
/// asked for its density). Until `deinit` such a one is only set aside
/// (`Registry.beginTrial`), with its edits and the chunks it had built.
pub const WorldsBefore = struct {
    allocator: Allocator,
    registry: *planet.Registry,
    worlds: std.ArrayList(Marked) = .empty,
    /// What `State` says of the bodies in the physics world, which a dig in a
    /// stopped game brings in step at once.
    voxels: voxel_ground_ops.Marks = .{},
    grown: solid_growth_ops.Marks = .{},
    terrain_bodies: std.AutoHashMapUnmanaged(Entity, u64) = .empty,
    bodies_stale: bool,

    const Marked = struct { entity: Entity, mark: planet.ChunkWorld.Mark, edits_dirty: bool };

    /// Remember every world. The components are matched first: a world that
    /// only the chunk's own first dig would have made is there to be marked.
    pub fn take(session: *Session) error{OutOfMemory}!WorldsBefore {
        syncInstances(session);
        const allocator = session.allocator;
        const state = &session.procgen;
        var self: WorldsBefore = .{ .allocator = allocator, .registry = &state.registry, .bodies_stale = state.bodies_stale };
        errdefer self.deinit();
        try self.worlds.ensureTotalCapacity(allocator, state.registry.count());
        var instances = state.registry.iterator();
        while (instances.next()) |entry| {
            const instance = entry.*;
            self.worlds.appendAssumeCapacity(.{
                .entity = instance.entity,
                .mark = try instance.world.mark(allocator),
                .edits_dirty = instance.edits_dirty,
            });
        }
        self.voxels = try .of(session);
        self.grown = try .of(session);
        self.terrain_bodies = try state.terrain_bodies.clone(allocator);
        try state.registry.beginTrial();
        return self;
    }

    /// Free what was remembered.
    pub fn deinit(self: *WorldsBefore) void {
        self.registry.keepTrial();
        for (self.worlds.items) |*world| world.mark.deinit(self.allocator);
        self.worlds.deinit(self.allocator);
        self.voxels.deinit(self.allocator);
        self.grown.deinit(self.allocator);
        self.terrain_bodies.deinit(self.allocator);
    }

    /// Put every world back, after the components and after the bodies. Where
    /// those are not the ones that were there (`PhysicsWorld.undoTrial`), the
    /// next step puts right what of the ground is another. A dig that the host of a
    /// networked game orders is not this session's to take back
    /// (`digsAreShared`).
    pub fn putBack(self: *const WorldsBefore, session: *Session, bodies_are_back: bool) void {
        const state = &session.procgen;
        state.registry.undoTrial();
        // Their material, their shadows and whether they are solid.
        syncInstances(session);
        for (self.worlds.items) |*was| {
            if (isShared(session, was.entity)) continue;
            const instance = state.registry.get(was.entity) orelse continue;
            instance.world.putBack(&was.mark);
            instance.edits_dirty = was.edits_dirty;
        }
        if (bodies_are_back) {
            self.standAgain(session) catch {
                // The next tick has all of it stand anew.
                log.warn("run_lua: no memory to put the ground's bodies back; they are made again", .{});
                if (session.physics) |simulation| simulation.reset();
                state.bodies_stale = true;
                return;
            };
            putMapBack(&state.terrain_bodies, &self.terrain_bodies);
        } else {
            var signatures = state.terrain_bodies.valueIterator();
            while (signatures.next()) |signature| signature.* = 0;
        }
        state.bodies_stale = self.bodies_stale;
    }

    fn standAgain(self: *const WorldsBefore, session: *Session) error{OutOfMemory}!void {
        // Nothing of ours has stood in this world yet (`takeReset`).
        if (self.bodies_stale) return;
        try self.voxels.putBack(session);
        try self.grown.putBack(session);
    }

    /// `map` says what `saved` says. In place, so that it is walked in the
    /// order it would have been: that order is the order bodies go in.
    fn putMapBack(map: anytype, saved: anytype) void {
        while (addedKey(map, saved)) |key| _ = map.remove(key);
        // What went makes room for itself: a table never gets smaller.
        var entries = saved.iterator();
        while (entries.next()) |entry| map.putAssumeCapacity(entry.key_ptr.*, entry.value_ptr.*);
    }

    fn addedKey(map: anytype, saved: anytype) ?@FieldType(@TypeOf(saved.*).KV, "key") {
        var keys = map.keyIterator();
        while (keys.next()) |key| {
            if (!saved.contains(key.*)) return key.*;
        }
        return null;
    }
};

/// Whether the host of a networked game orders the edits of the worlds here:
/// a script's dig is then sent, and stays whatever becomes of the script.
pub fn digsAreShared(session: *const Session) bool {
    const live = session.net_live orelse return false;
    return live.edits.items.len != 0;
}

/// Whether those of `entity`'s world are.
pub fn isShared(session: *const Session, entity: Entity) bool {
    const live = session.net_live orelse return false;
    return live.editsOf(entity) != null;
}

/// `zigame.planet.ground`: the (edited) ground under or over a world point,
/// along the world's up there (a planet's radius, a volume's +Y), in world
/// space; null when there is no world, or only one set into a landscape and the
/// point is beside its square.
pub fn scriptGround(ctx: *anyopaque, point: [3]f32) ?[3]f32 {
    const session: *Session = @ptrCast(@alignCast(ctx));
    needInstances(session);
    const instance = instanceNear(session, point) orelse return null;
    const local = toLocal(session, instance.entity, point);
    const found = groundAlong(&instance.world, local) orelse return null;
    return toWorld(session, instance.entity, found);
}

/// `zigame.planet.up`: the world's up at a world point, or null.
pub fn scriptUp(ctx: *anyopaque, point: [3]f32) ?[3]f32 {
    const session: *Session = @ptrCast(@alignCast(ctx));
    needInstances(session);
    const instance = instanceNear(session, point) orelse return null;
    const local = toLocal(session, instance.entity, point);
    const up_local = upOf(&instance.world, local) orelse return null;
    // Directions turn with the entity but do not move with it.
    const origin = toWorld(session, instance.entity, .{ 0, 0, 0 });
    const tip = toWorld(session, instance.entity, up_local);
    const up = [3]f32{ tip[0] - origin[0], tip[1] - origin[1], tip[2] - origin[2] };
    const len = @sqrt(up[0] * up[0] + up[1] * up[1] + up[2] * up[2]);
    if (!(len > 1e-6)) return null;
    return .{ up[0] / len, up[1] / len, up[2] / len };
}

/// `zigame.planet.structures`: every structure of every world (in entity
/// order, then placement order) as world positions and piece counts.
pub fn scriptStructures(ctx: *anyopaque, out: []@import("../scripting/runtime.zig").ScriptRuntime.StructureSite) usize {
    const session: *Session = @ptrCast(@alignCast(ctx));
    needInstances(session);
    var entities: [64]Entity = undefined;
    var entity_count: usize = 0;
    var instances = session.procgen.registry.iterator();
    while (instances.next()) |entry| {
        if (entity_count == entities.len) break;
        entities[entity_count] = entry.*.entity;
        entity_count += 1;
    }
    std.mem.sort(Entity, entities[0..entity_count], {}, std.sort.asc(Entity));
    var total: usize = 0;
    for (entities[0..entity_count]) |entity| {
        const instance = session.procgen.registry.get(entity) orelse continue;
        const placed = instance.world.structures orelse continue;
        for (placed.sites) |site| {
            if (total < out.len) out[total] = .{ .position = toWorld(session, entity, site.center), .pieces = site.piece_count };
            total += 1;
        }
    }
    return total;
}

/// The world's up at a local point: away from a planet's centre, a volume's +Y.
fn upOf(world: *const planet.ChunkWorld, local: [3]f32) ?[3]f32 {
    return switch (world.currentSpec().kind) {
        .planet => blk: {
            const len = @sqrt(local[0] * local[0] + local[1] * local[1] + local[2] * local[2]);
            if (!(len > 1e-6)) break :blk null;
            break :blk .{ local[0] / len, local[1] / len, local[2] / len };
        },
        .volume => .{ 0, 1, 0 },
    };
}

/// Samples a ground search may take before it gives up (a column of air
/// or rock the whole height of the world).
const max_ground_steps: usize = 1024;

/// **The ground along the world's up through `local`**: stepping down
/// through air (or up through rock) a finest cell at a time until the
/// density changes sign, then halving the step eight times. Pure over the
/// world's density, so the same edits give the same ground everywhere.
pub fn groundAlong(world: *const planet.ChunkWorld, local: [3]f32) ?[3]f32 {
    const up = upOf(world, local) orelse return null;
    const step = world.cellSize(0);
    const shell = world.field.shell();
    var here = local;
    // From above the highest peak (a ship in orbit), start just over it.
    switch (world.currentSpec().kind) {
        .planet => {
            const radial = @sqrt(local[0] * local[0] + local[1] * local[1] + local[2] * local[2]);
            if (radial > shell.outer + step) here = .{ up[0] * (shell.outer + step), up[1] * (shell.outer + step), up[2] * (shell.outer + step) };
        },
        .volume => if (local[1] > shell.outer + step) {
            here[1] = shell.outer + step;
        },
    }
    var density = world.density(here);
    const downward = density > 0;
    const direction: f32 = if (downward) -1 else 1;
    var steps: usize = 0;
    while (steps < max_ground_steps) : (steps += 1) {
        const next = [3]f32{ here[0] + up[0] * step * direction, here[1] + up[1] * step * direction, here[2] + up[2] * step * direction };
        // Past the world's shell there is nothing more to find.
        const height = switch (world.currentSpec().kind) {
            .planet => @sqrt(next[0] * next[0] + next[1] * next[1] + next[2] * next[2]),
            .volume => next[1],
        };
        if (height < shell.inner - step or height > shell.outer + step) return null;
        const next_density = world.density(next);
        if ((next_density > 0) != downward) {
            // The sign changed between `here` and `next`: halve the gap.
            var air = if (downward) here else next;
            var rock = if (downward) next else here;
            for (0..8) |_| {
                const middle = [3]f32{ (air[0] + rock[0]) * 0.5, (air[1] + rock[1]) * 0.5, (air[2] + rock[2]) * 0.5 };
                if (world.density(middle) > 0) air = middle else rock = middle;
            }
            return air;
        }
        here = next;
        density = next_density;
    }
    return null;
}

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

// ─── Procedural worlds (docs/PROCGEN.md) ────────────────────────────

/// The `planetStats` op: `Session.ops()` calls it through the vtable.
pub fn opPlanetStats(ctx: *anyopaque, allocator: Allocator, request: api.PlanetStatsRequest) api.Error![]api.PlanetStats {
    return stats(from(ctx), allocator, request);
}

/// The `regenerateRegion` op: `Session.ops()` calls it through the vtable.
pub fn opRegenerateRegion(ctx: *anyopaque, request: api.RegenerateRegionRequest) api.Error!api.RegenerateResult {
    return regenerate(from(ctx), request);
}

/// The `editPlanet` op: `Session.ops()` calls it through the vtable.
pub fn opEditPlanet(ctx: *anyopaque, request: api.EditPlanetRequest) api.Error!api.EditPlanetResult {
    return edit(from(ctx), request);
}

/// Free what `planet_stats` answered.
pub fn freePlanetStats(allocator: Allocator, rows: []const api.PlanetStats) void {
    allocator.free(rows);
}

/// **Where the host streams the procedural worlds around**, in world
/// space: the editor's fly camera each frame. Null streams around the
/// scene's active camera (what every other host has).
pub fn setProcgenFocus(self: *Session, focus: ?[3]f32) void {
    self.procgen.focus = focus;
}

/// Build every chunk the procedural worlds want at `focus` (null: the
/// camera) before answering — what a screenshot or a test needs.
pub fn flushProcgen(self: *Session, focus: ?[3]f32) void {
    flushAll(self, focus);
}

test {
    _ = @import("procgen_ops_tests.zig");
    _ = voxel_ground_ops;
    _ = terrain_window_ops;
}
