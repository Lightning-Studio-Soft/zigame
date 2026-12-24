//! **The procedural worlds behind `Planet` and `TerrainVolume`** (docs/PROCGEN.md): the Session's side table of chunk worlds, streamed every
//! frame around the camera, mirrored into the physics world as static mesh
//! bodies, and the three ops every door shares — `planet_stats`,
//! `regenerate_region`, `edit_planet` — plus what `zigame.planet.*` reaches.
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
//!   are wanted, so what the player stands on is there deterministically.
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
const log = @import("../util/log.zig").scoped(.procgen);

const Session = ops_mod.Session;
const Entity = api.Entity;
const Allocator = std.mem.Allocator;

/// Largest graph or edit-log file the ops read.
const max_file_bytes: usize = 4 * 1024 * 1024;

/// How far from the focus a chunk is built on the frame it is wanted while
/// playing, in finest chunk sizes.
const collision_reach_chunks: f32 = 2;

/// The Session's procgen state.
pub const State = struct {
    registry: planet.Registry,
    /// Where the host streams around, in world space (the editor's fly
    /// camera); null streams around the scene's active camera.
    focus: ?[3]f32 = null,
    /// Where the scene files' numbers are counted from (`noteFilesOrigin`).
    files_origin: floating_origin.Place = .{},
    /// The static mesh bodies this state put in the physics world, by
    /// (entity, chunk) with what they were built from.
    bodies: std.AutoHashMapUnmanaged(BodyKey, BuiltFrom) = .empty,
    /// Static mesh bodies built for standard `Terrain` heightfield entities,
    /// keyed by entity -> parameter/transform signature hash.
    terrain_bodies: std.AutoHashMapUnmanaged(Entity, u64) = .empty,
    /// The maps and the ground of terrains with a height map.
    height_maps: height_terrain_ops.State = .{},
    /// The masks of terrains' materials and growth.
    ground_masks: terrain_ground_ops.State = .{},
    /// The physics world was reset: every body is gone, add them again.
    bodies_stale: bool = false,
    warned_2d: bool = false,
    warned_scale: bool = false,

    pub const BodyKey = struct { entity: Entity, chunk: u64 };
    /// The world (`Instance.look`) and the version of its chunk. The version alone does not
    /// say it: it counts from the start in every world, and ground that gets another seed is
    /// another world.
    pub const BuiltFrom = struct { look: u64, version: u32 };

    pub fn init(allocator: Allocator) State {
        return .{ .registry = planet.Registry.init(allocator) };
    }

    pub fn deinit(self: *State) void {
        self.bodies.deinit(self.registry.allocator);
        self.terrain_bodies.deinit(self.registry.allocator);
        self.height_maps.deinit(self.registry.allocator);
        self.ground_masks.deinit(self.registry.allocator);
        self.registry.deinit();
    }
};

// ─── Every frame ───────────────────────────────────────────────────────────

/// Owner thread, once per frame from `Session.pump`: match the instances to
/// the components, stream each within its budget, mirror the physics.
pub fn update(session: *Session) void {
    height_terrain_ops.prepare(session);
    terrain_ground_ops.update(session);
    syncInstances(session);
    if (session.procgen.registry.count() == 0) {
        // In a match that can go back the tick alone does this: what is added
        // between two ticks is there in another order than in a tick run again.
        if (!height_terrain_ops.goesBack(session)) syncPhysics(session);
        return;
    }
    const focus = streamingFocus(session);
    var instances = session.procgen.registry.iterator();
    while (instances.next()) |entry| {
        const instance = entry.*;
        const local = localFocus(session, instance, focus);
        instance.world.update(local) catch |err| log.warn("entity {d}: streaming failed ({s})", .{ instance.entity, @errorName(err) });
    }
    syncPhysics(session);
}

/// Whether the scene has any ground of its own making, which `tick` works on.
pub fn hasGround(session: *const Session) bool {
    const world = &session.world;
    return session.procgen.registry.count() != 0 or world.entitiesWith(components.Terrain).len != 0 or
        world.entitiesWith(components.Planet).len != 0 or world.entitiesWith(components.TerrainVolume).len != 0;
}

/// From the tick while playing: the chunks within reach of the focus are
/// built now, before the step — a body must never fall through ground that
/// was still pending. The rest streams within the budget in `pump`.
pub fn tick(session: *Session) void {
    height_terrain_ops.tick(session);
    terrain_ground_ops.update(session);
    syncInstances(session);
    if (session.procgen.registry.count() > 0) {
        // The game's own camera, always: what a frame builds is simulation
        // (a body stands on it), never where a host happens to look.
        const focus = cameraFocus(session) orelse session.procgen.focus;
        var instances = session.procgen.registry.iterator();
        while (instances.next()) |entry| {
            const instance = entry.*;
            const local = localFocus(session, instance, focus);
            const reach = collision_reach_chunks * instance.world.chunkSize(0);
            instance.world.updateNear(local, reach) catch |err| log.warn("entity {d}: build failed ({s})", .{ instance.entity, @errorName(err) });
        }
    }
    syncPhysics(session);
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
        simulation.reset();
        simulation.sync(&session.world);
        for (speeds.items) |speed| {
            _ = simulation.setVelocity(speed.entity, speed.velocity);
            if (speed.spin) |spin| _ = simulation.setAngularVelocity(speed.entity, spin);
        }
        session.procgen.bodies_stale = true;
        height_terrain_ops.tick(session);
        syncPhysics(session);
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

/// Whether this project's sky keeps its height over the land when the origin moves: told to the
/// world, which is all that a renderer sees. As a run begins, and whenever another world takes the
/// session's place.
pub fn tellSky(session: *Session) void {
    session.world.sky_follows_origin = behaviour.of(session.project.manifest()).sky_follows_origin;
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
    shiftUnsaved(session, cells, cell);
}

/// Of that, what a rollback's save does not have (`originWentBack`).
fn shiftUnsaved(session: *Session, cells: floating_origin.Cells, cell: f32) void {
    var offset: [3]f32 = undefined;
    for (&offset, cells) |*moved, count| moved.* = floating_origin.shifted(0, count, cell);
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
    syncPhysics(session);
}

/// Stop and every scene load: the physics world is new (add the bodies
/// again), and an edit log changed while playing goes back to its file.
pub fn onReset(session: *Session) void {
    session.procgen.bodies_stale = true;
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
        }, .{
            .graph = component.getGraph(),
            .edits = component.getEdits(),
            .structures = component.getStructures(),
        }, component.getMaterial(), component.cast_shadows, component.receive_shadows, component.collision);
    }
    for (world.entitiesWith(components.TerrainVolume)) |entity| {
        // An entity with both is a planet.
        if (world.hasComponent(entity, components.Planet)) continue;
        const component = world.getComponent(entity, components.TerrainVolume) orelse continue;
        ensureInstance(session, entity, .{
            .kind = .volume,
            .size = .{ component.size[0], component.size[1], component.size[2] },
            .seed = component.seed,
            .max_height = component.max_height,
            .resolution = component.resolution,
            .detail = @intCast(@min(component.detail, planet.field.max_detail)),
            .lod_distance = component.lod_distance,
        }, .{
            .graph = component.getGraph(),
            .edits = component.getEdits(),
            .structures = component.getStructures(),
        }, component.getMaterial(), component.cast_shadows, component.receive_shadows, component.collision);
    }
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

/// The files a world is made from, as its component names them.
const Paths = struct {
    graph: []const u8,
    edits: []const u8,
    structures: []const u8,
};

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

fn ensureInstance(session: *Session, entity: Entity, spec: planet.Spec, paths: Paths, material: []const u8, cast_shadows: bool, receive_shadows: bool, collision: bool) void {
    const graph_path = paths.graph;
    const edits_path = paths.edits;
    const signature = signatureOf(spec, paths);
    var look_before: ?u64 = null;
    if (session.procgen.registry.get(entity)) |existing| {
        if (existing.signature == signature) {
            existing.setFallbackMaterial(material);
            existing.cast_shadows = cast_shadows;
            existing.receive_shadows = receive_shadows;
            existing.collision = collision;
            return;
        }
        look_before = lookOfBefore(session, existing);
    }
    const graph = loadGraph(session, entity, graph_path) orelse return;
    const instance = session.procgen.registry.create(entity, graph, spec, .{
        .threads = 1,
        .frame_budget_ms = frame_budget_ms,
        .io = session.io,
    }, signature) catch |err| {
        log.warn("entity {d}: no world ({s})", .{ entity, @errorName(err) });
        return;
    };
    if (look_before) |look| instance.look = look;
    instance.setFallbackMaterial(material);
    instance.setGraphPath(graph_path);
    instance.setEditsPath(edits_path);
    instance.setStructuresPath(paths.structures);
    instance.cast_shadows = cast_shadows;
    instance.receive_shadows = receive_shadows;
    instance.collision = collision;
    loadEdits(session, instance);
    loadStructures(session, instance);
    const kind_name = if (spec.kind == .planet) "planet" else "terrain volume";
    log.info("entity {d}: {s} from seed {d} ({s})", .{ entity, kind_name, spec.seed, if (graph_path.len == 0) "the default graph" else graph_path });
}

/// What the ground that takes the place of `existing` is known by in the picture and in the
/// physics world: null is by itself. While a game of 1.0.0 plays (`behaviour.zig`,
/// `ground_made_anew`) it is what `existing` was known by, so a chunk that has been built as
/// often as the one before it goes on looking and holding things up as that one did. A graph
/// file that changed on disk (a signature of 0) is an edit, not the game's doing.
fn lookOfBefore(session: *Session, existing: *const planet.Instance) ?u64 {
    if (session.play_state == .stopped or existing.signature == 0) return null;
    if (behaviour.of(session.project.manifest()).ground_made_anew) return null;
    return existing.look;
}

/// Milliseconds of chunk building one frame may spend.
const frame_budget_ms: f32 = 6;

/// The parsed graph for `path` — the default when the path is empty, and
/// the default with a warning when the file cannot be read or parsed (the
/// planet still shows; `check` names the problem).
fn loadGraph(session: *Session, entity: Entity, path: []const u8) ?planet.Graph {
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
    return planet.Graph.parse(allocator, planet.default_graph_json) catch null;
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
fn cameraFocus(session: *Session) ?[3]f32 {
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

/// Every visible chunk with collision is one static mesh body; a chunk
/// that went away takes its body with it.
fn syncPhysics(session: *Session) void {
    const state = &session.procgen;
    const simulation = session.physics orelse return;
    const allocator = session.allocator;
    if (state.bodies_stale) {
        state.bodies.clearRetainingCapacity();
        state.terrain_bodies.clearRetainingCapacity();
        state.bodies_stale = false;
    }
    syncTerrainPhysics(session);
    var wanted = std.AutoHashMapUnmanaged(State.BodyKey, void).empty;
    defer wanted.deinit(allocator);
    var instances = state.registry.iterator();
    while (instances.next()) |entry| {
        const instance = entry.*;
        if (!instance.collision) continue;
        if (simulation.engine() == .two_d) {
            if (!state.warned_2d) {
                state.warned_2d = true;
                log.warn("entity {d}: a Planet or TerrainVolume has no collision in a 2D project (Box2D has no mesh bodies)", .{instance.entity});
            }
            continue;
        }
        const transform = hierarchy.worldTransform(&session.world, instance.entity);
        if (!state.warned_scale and (@abs(transform.scale[0] - 1) > 1e-4 or @abs(transform.scale[1] - 1) > 1e-4 or @abs(transform.scale[2] - 1) > 1e-4)) {
            state.warned_scale = true;
            log.warn("entity {d}: a scaled Planet or TerrainVolume collides at scale 1; use radius or size instead", .{instance.entity});
        }
        const position = [3]f32{ transform.position[0], transform.position[1], transform.position[2] };
        const rotation = [4]f32{ transform.rotation[0], transform.rotation[1], transform.rotation[2], transform.rotation[3] };
        for (instance.world.visibleChunks()) |key| {
            const chunk = instance.world.chunkAt(key) orelse continue;
            const mesh = if (chunk.mesh) |*live| live else continue;
            const body_key = State.BodyKey{ .entity = instance.entity, .chunk = key.pack() };
            wanted.put(allocator, body_key, {}) catch return;
            const built_from = State.BuiltFrom{ .look = instance.look, .version = chunk.version };
            if (state.bodies.get(body_key)) |built| {
                if (std.meta.eql(built, built_from)) continue;
            }
            const positions = allocator.alloc([3]f32, mesh.vertices.len) catch return;
            defer allocator.free(positions);
            for (mesh.vertices, positions) |vertex, *out| out.* = .{ vertex.px, vertex.py, vertex.pz };
            simulation.setStaticMesh(bodyId(body_key), instance.entity, positions, mesh.indices, position, rotation) catch |err| {
                log.warn("entity {d}: chunk collision not built ({s})", .{ instance.entity, @errorName(err) });
                continue;
            };
            state.bodies.put(allocator, body_key, built_from) catch return;
        }
    }
    var doomed: std.ArrayList(State.BodyKey) = .empty;
    defer doomed.deinit(allocator);
    var bodies = state.bodies.keyIterator();
    while (bodies.next()) |key| {
        if (wanted.contains(key.*)) continue;
        doomed.append(allocator, key.*) catch break;
    }
    for (doomed.items) |key| {
        simulation.removeStaticMesh(bodyId(key));
        _ = state.bodies.remove(key);
    }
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

fn bodyId(key: State.BodyKey) u64 {
    var hasher: std.hash.Wyhash = .init(0xB0D1_0000_0000_0027);
    hasher.update(std.mem.asBytes(&key.entity));
    hasher.update(std.mem.asBytes(&key.chunk));
    return hasher.final();
}

/// How many static bodies `entity`'s chunks stand as.
fn bodyCount(session: *Session, entity: Entity) u32 {
    var count: u32 = 0;
    var bodies = session.procgen.bodies.keyIterator();
    while (bodies.next()) |key| {
        if (key.entity == entity) count += 1;
    }
    return count;
}

// ─── The ops ───────────────────────────────────────────────────────────────

fn instanceFor(session: *Session, entity: Entity) api.Error!*planet.Instance {
    syncInstances(session);
    return session.procgen.registry.get(entity) orelse {
        log.warn("entity {d} carries no Planet or TerrainVolume", .{entity});
        return error.NotFound;
    };
}

/// `planet_stats`: the numbers of every instance (or one), in entity order.
/// Free with `Session.freePlanetStats`.
pub fn stats(session: *Session, allocator: Allocator, request: api.PlanetStatsRequest) api.Error![]api.PlanetStats {
    syncInstances(session);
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
        .collision_bodies = bodyCount(session, instance.entity),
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
    if (session.play_state == .stopped) {
        saveEdits(session, instance) catch |err| {
            log.warn("entity {d}: the edit log was not saved ({s}); it is kept in memory", .{ instance.entity, @errorName(err) });
            instance.edits_dirty = true;
        };
        out.saved = !instance.edits_dirty;
    } else {
        instance.edits_dirty = true;
    }
    out.setEditsPath(instance.editsPath());
    log.info("entity {d}: {s} {s} at ({d:.1}, {d:.1}, {d:.1}) r {d:.2}: {d} chunk(s) in {d:.1} ms{s}", .{
        request.entity,                   @tagName(request.op), @tagName(request.shape),
        request.center[0],                request.center[1],    request.center[2],
        request.radius,                   result.chunks,        out.ms,
        if (out.saved) ", saved" else "",
    });
    return out;
}

/// Write the instance's log to its file, naming one on the component when
/// it has none, and save the scene so the name is kept.
fn saveEdits(session: *Session, instance: *planet.Instance) !void {
    if (instance.editsPath().len == 0) {
        var buffer: [components.planet_mod.max_path_len]u8 = undefined;
        const path = defaultEditsPath(&buffer, session.world.getName(instance.entity) orelse "", instance.entity);
        instance.setEditsPath(path);
        if (session.world.getComponentMut(instance.entity, components.Planet)) |component| {
            component.setEdits(path);
        } else if (session.world.getComponentMut(instance.entity, components.TerrainVolume)) |component| {
            component.setEdits(path);
        }
        // The instance was built for an empty path; keep it, with the new one.
        instance.signature = signatureOf(instance.world.currentSpec(), .{ .graph = instance.graphPath(), .edits = path, .structures = instance.structuresPath() });
    }
    // A log that does not load started this session empty (`loadEdits`):
    // writing over it would lose every edit it holds.
    if (session.project.readFile(session.allocator, instance.editsPath(), max_file_bytes)) |held| {
        defer session.allocator.free(held);
        var on_disk = @import("../procgen/edits.zig").EditLog.init(session.allocator);
        defer on_disk.deinit();
        on_disk.loadJson(held) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.EditLogOnDiskDoesNotLoad,
        };
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    const json = try instance.world.edits.toJson(session.allocator);
    defer session.allocator.free(json);
    if (session.watcher) |watcher| watcher.expectWrite(instance.editsPath()) catch {};
    try session.project.writeFile(instance.editsPath(), json);
    instance.edits_dirty = false;
    if (session.scene_path) |scene| {
        const copy = try session.allocator.dupe(u8, scene);
        defer session.allocator.free(copy);
        try session.ops().saveScene(copy);
    }
}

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
        return std.fmt.bufPrint(buffer, "assets/world-{d}.edits.json", .{entity}) catch buffer[0..0];
    }
    return std.fmt.bufPrint(buffer, "assets/{s}.edits.json", .{slug[0..len]}) catch buffer[0..0];
}

// ─── Scripts ───────────────────────────────────────────────────────────────

/// The instance whose root cube holds the world point, or null.
fn instanceAt(session: *Session, point: [3]f32) ?*planet.Instance {
    var instances = session.procgen.registry.iterator();
    while (instances.next()) |entry| {
        const instance = entry.*;
        const local = toLocal(session, instance.entity, point);
        const half = instance.world.root_half;
        if (@abs(local[0]) <= half and @abs(local[1]) <= half and @abs(local[2]) <= half) return instance;
    }
    return null;
}

/// The instance whose root cube holds the world point, else the one whose
/// centre is nearest it — so a ship in orbit, outside every octree, still
/// knows which planet is below it. Null only when there is no world at all.
fn instanceNear(session: *Session, point: [3]f32) ?*planet.Instance {
    if (instanceAt(session, point)) |inside| return inside;
    var best: ?*planet.Instance = null;
    var best_distance: f32 = std.math.inf(f32);
    var best_entity: Entity = std.math.maxInt(Entity);
    var instances = session.procgen.registry.iterator();
    while (instances.next()) |entry| {
        const instance = entry.*;
        const local = toLocal(session, instance.entity, point);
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
    syncInstances(session);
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
/// the host: what replaces it is seen as `lookOfBefore` says, and has the host's holes.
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
    syncInstances(session);
    const instance = instanceAt(session, center) orelse return null;
    const change = planet.Edit{ .op = op, .shape = .sphere, .center = toLocal(session, instance.entity, center), .radius = radius };
    return applyScriptChange(session, instance, change);
}

/// `zigame.planet.dig_box/fill_box`: an axis-aligned box edit at a world point.
pub fn scriptEditBox(ctx: *anyopaque, op: edits_mod.Op, center: [3]f32, half_extents: [3]f32) ?u32 {
    const session: *Session = @ptrCast(@alignCast(ctx));
    syncInstances(session);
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
    const result = instance.world.edit(change) catch return null;
    instance.edits_dirty = true;
    syncPhysics(session);
    return result.chunks;
}

/// `zigame.planet.biome`: biome index (0..7) at a world point, or null.
pub fn scriptBiome(ctx: *anyopaque, point: [3]f32) ?u8 {
    const session: *Session = @ptrCast(@alignCast(ctx));
    syncInstances(session);
    const instance = instanceNear(session, point) orelse return null;
    return instance.world.field.biomeAt(toLocal(session, instance.entity, point));
}

/// `zigame.planet.normal`: surface normal from the density gradient at a world point, or null.
pub fn scriptNormal(ctx: *anyopaque, point: [3]f32) ?[3]f32 {
    const session: *Session = @ptrCast(@alignCast(ctx));
    syncInstances(session);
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
    syncInstances(session);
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

fn crowdProcgenHeightAt(ctx: *anyopaque, x: f32, z: f32, ref_y: f32) ?f32 {
    const session: *Session = @ptrCast(@alignCast(ctx));
    if (height_terrain_ops.crowdHeightAt(session, x, z)) |height| return height;
    syncInstances(session);
    const instance = instanceNear(session, .{ x, ref_y, z }) orelse return null;
    var local = toLocal(session, instance.entity, .{ x, ref_y, z });
    const spec = instance.world.currentSpec();
    const shell = instance.world.field.shell();
    const step = instance.world.cellSize(0);
    switch (spec.kind) {
        .volume => {
            if (@abs(local[0]) > spec.size[0] * 0.5 or @abs(local[2]) > spec.size[2] * 0.5) return null;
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

/// `zigame.planet.density`: the density at a world point (negative inside
/// rock), or null when no world holds it.
pub fn scriptDensity(ctx: *anyopaque, point: [3]f32) ?f32 {
    const session: *Session = @ptrCast(@alignCast(ctx));
    syncInstances(session);
    const instance = instanceAt(session, point) orelse return null;
    return instance.world.density(toLocal(session, instance.entity, point));
}

// ─── Rollback ──────────────────────────────────────────────────────────────

/// Worlds a rollback save remembers the edit logs of.
pub const max_marked_worlds: usize = 16;

/// **How long every world's edit log is**, for a rollback save
/// (`net/state_snapshot.zig`): a script's dig on a predicted frame must go
/// when that frame is taken back, or the chunk worlds drift from the ECS
/// world the save restores.
pub const EditMarks = struct {
    entities: [max_marked_worlds]Entity = undefined,
    counts: [max_marked_worlds]u32 = undefined,
    len: u8 = 0,
};

/// Every world's edit-log length now.
pub fn editMarks(session: *Session) EditMarks {
    var marks: EditMarks = .{};
    var instances = session.procgen.registry.iterator();
    while (instances.next()) |entry| {
        if (marks.len == max_marked_worlds) break;
        marks.entities[marks.len] = entry.*.entity;
        marks.counts[marks.len] = @intCast(entry.*.world.edits.count());
        marks.len += 1;
    }
    return marks;
}

/// Put every world's edit log back to its mark: the edits made since are
/// forgotten and the chunks they reached rebuilt.
pub fn rewindEdits(session: *Session, marks: *const EditMarks) void {
    for (marks.entities[0..marks.len], marks.counts[0..marks.len]) |entity, count| {
        const instance = session.procgen.registry.get(entity) orelse continue;
        _ = instance.world.truncateEdits(count) catch |err| log.warn("entity {d}: rewinding the edit log failed ({s})", .{ entity, @errorName(err) });
    }
}

/// **Which ground stands in the physics world**, for a rollback save: the
/// bodies go back with the engine, and this is how the session knows them.
pub const GroundMarks = struct {
    noise: std.AutoHashMapUnmanaged(Entity, u64) = .empty,
    mapped: height_terrain_ops.State.Grounds = .empty,
    stale: bool = false,

    pub fn deinit(self: *GroundMarks, allocator: Allocator) void {
        self.noise.deinit(allocator);
        self.mapped.deinit(allocator);
    }
};

/// The ground that stands now.
pub fn groundMarks(session: *Session, allocator: Allocator) error{OutOfMemory}!GroundMarks {
    const state = &session.procgen;
    var marks = GroundMarks{ .stale = state.bodies_stale };
    errdefer marks.deinit(allocator);
    marks.noise = try state.terrain_bodies.clone(allocator);
    marks.mapped = try state.height_maps.grounds.clone(allocator);
    return marks;
}

/// The ground as it stood; the physics world has gone back already.
pub fn rewindGround(session: *Session, marks: *const GroundMarks) error{OutOfMemory}!void {
    const state = &session.procgen;
    const allocator = session.allocator;
    state.bodies_stale = marks.stale;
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
    /// What `State` says of the bodies in the physics world, which a dig
    /// brings in step at once.
    bodies: std.AutoHashMapUnmanaged(State.BodyKey, State.BuiltFrom) = .empty,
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
        self.bodies = try state.bodies.clone(allocator);
        self.terrain_bodies = try state.terrain_bodies.clone(allocator);
        try state.registry.beginTrial();
        return self;
    }

    /// Free what was remembered.
    pub fn deinit(self: *WorldsBefore) void {
        self.registry.keepTrial();
        for (self.worlds.items) |*world| world.mark.deinit(self.allocator);
        self.worlds.deinit(self.allocator);
        self.bodies.deinit(self.allocator);
        self.terrain_bodies.deinit(self.allocator);
    }

    /// Put every world back, after the components and after the bodies. Where
    /// those are not the ones that were there (`PhysicsWorld.undoTrial`), the
    /// next step gives all the ground its bodies anew. A dig that the host of a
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
            putMapBack(&state.bodies, &self.bodies);
            putMapBack(&state.terrain_bodies, &self.terrain_bodies);
        } else {
            // No world has this number, and no chunk this version.
            var built = state.bodies.valueIterator();
            while (built.next()) |one| one.* = .{ .look = 0, .version = 0 };
            var signatures = state.terrain_bodies.valueIterator();
            while (signatures.next()) |signature| signature.* = 0;
        }
        state.bodies_stale = self.bodies_stale;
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

fn isShared(session: *const Session, entity: Entity) bool {
    const live = session.net_live orelse return false;
    return live.editsOf(entity) != null;
}

/// `zigame.planet.ground`: the (edited) ground under or over a world point,
/// along the world's up there (a planet's radius, a volume's +Y), in world
/// space; null when no world holds the point.
pub fn scriptGround(ctx: *anyopaque, point: [3]f32) ?[3]f32 {
    const session: *Session = @ptrCast(@alignCast(ctx));
    syncInstances(session);
    const instance = instanceNear(session, point) orelse return null;
    const local = toLocal(session, instance.entity, point);
    const found = groundAlong(&instance.world, local) orelse return null;
    return toWorld(session, instance.entity, found);
}

/// `zigame.planet.up`: the world's up at a world point, or null.
pub fn scriptUp(ctx: *anyopaque, point: [3]f32) ?[3]f32 {
    const session: *Session = @ptrCast(@alignCast(ctx));
    syncInstances(session);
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
    syncInstances(session);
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
}
