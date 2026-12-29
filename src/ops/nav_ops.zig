//! **Navigation's place in the frame** (docs/NAVIGATION.md): what `Session.nav`
//! is handed each tick, and what it forgets with the level.
//!
//! It runs before physics, after the movers and the voxel worlds: the ground is
//! this tick's, and the step an agent chooses is the one physics takes.
const std = @import("std");
const ops_mod = @import("ops.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const components = @import("../components/mod.zig");
const reactions = @import("../components/reactions.zig");
const height_map = @import("../terrain/height_map.zig");
const height_terrain_ops = @import("height_terrain_ops.zig");
const solid_growth_ops = @import("solid_growth_ops.zig");
const solid_models = @import("solid_models.zig");
const floating_origin = @import("../procgen/floating_origin.zig");
const layers = @import("../physics/layers.zig");
const tile_colliders = @import("../physics/tile_colliders.zig");
const tilemap_asset = @import("../assets/tilemap.zig");
const navmesh = @import("../nav/navmesh.zig");
const RestoredExtras = @import("../save/save.zig").RestoredExtras;
const height_ground = navmesh.height_ground;
const world_mod = @import("../ecs/world.zig");
const bench_mod = @import("../harness/bench.zig");
const log = @import("../util/log.zig").scoped(.nav);

const ragdoll_mod = components.ragdoll_mod;
const Session = ops_mod.Session;
const Entity = world_mod.Entity;
const Shown = navmesh.shown.Shown;
const Reader = navmesh.sources.Reader;
const Navigation = navmesh.system.Navigation;
const Questions = navmesh.questions.Questions;
const Told = navmesh.told.Told;
const Stood = navmesh.told.Stood;

/// One tick of the level's ground and everybody who walks on it. A level
/// nobody walks in costs a look at one list.
pub fn tick(session: *Session, ctx: *reactions.Context, dt: f32) void {
    if (!session.nav.isNeeded(&session.world)) return;
    const by_films = session.stories.moved.items.len;
    layDown(session);
    const all = session.stories.moved.items;
    var reader = readerOf(session);
    reader.engaged = .{ .moved = all[0..by_films], .fallen = all[by_films..], .speaking = session.stories.speaking.items };
    const pool = session.crowds.ensurePool() catch |err| return log.warn("navigation skipped ({s})", .{@errorName(err)});
    var clock = bench_mod.Stopwatch.startOn(session.perfClock());
    session.nav.tick(ctx, &reader, pool, dt) catch |err| log.warn("navigation cut short ({s})", .{@errorName(err)});
    session.nav.time.add(clock.lap());
}

/// Whoever fell goes nowhere until they stand (`components.Ragdoll`): the body
/// says where they are. They come after those a film moves, in the same list.
fn layDown(session: *Session) void {
    const world = &session.world;
    for (world.entitiesWith(components.Ragdoll)) |owner| {
        if (world.getComponent(owner, components.Ragdoll).?.state == .animated) continue;
        for (ragdoll_mod.moversOf(world, owner)) |mover| {
            if (!world.hasComponent(mover, components.NavAgent)) continue;
            session.stories.moved.append(session.stories.allocator, mover) catch {};
        }
    }
}

/// The agents and the ground they walk on as they were at `moment`
/// (`nav/rewind.zig`). The world and what was dug have gone back already.
pub fn goBack(session: *Session, moment: ?*const navmesh.rewind.Moment) void {
    const reader = readerOf(session);
    navmesh.rewind.goBack(&session.nav, moment, &session.world, &reader);
}

/// What the agents have told, for a save: by entity id, so that the same game writes
/// the same one. Of whom it does not hold itself it says where they stood.
pub fn tell(session: *const Session, out: *std.ArrayList(Told)) error{OutOfMemory}!void {
    for (session.nav.agents.walkers.items) |*walker| {
        var told = Told.of(walker) orelse continue;
        if (!isSaved(session, walker.entity)) told.stood = Stood.of(&session.world, walker.entity) orelse continue;
        try out.append(session.allocator, told);
    }
    std.mem.sort(Told, out.items, {}, struct {
        fn before(_: void, one: Told, other: Told) bool {
            return one.entity < other.entity;
        }
    }.before);
}

fn isSaved(session: *const Session, entity: Entity) bool {
    const mark = session.world.getComponent(entity, components.Persist) orelse return false;
    return mark.active;
}

/// Before a load: how far those are with their round whom no save holds. They stay
/// where they are, and go on with it.
pub fn roundsOfOthers(session: *const Session, out: *std.ArrayList(Told)) error{OutOfMemory}!void {
    for (session.nav.agents.walkers.items) |*walker| {
        const stop = walker.trip.stop;
        if (isSaved(session, walker.entity) or !(stop.reverse or stop.finished)) continue;
        try out.append(session.allocator, .{ .entity = walker.entity, .reverse = stop.reverse, .finished = stop.finished });
    }
}

/// After a load: all set out again from where they stand now, and what they had told
/// when the game was saved they do not tell twice. What they told since is not told
/// yet, as the quests and the variables have it. The world was at `before` until then.
pub fn wasLoaded(session: *Session, rounds: []Told, restored: *RestoredExtras, before: u64) error{OutOfMemory}!void {
    const world = &session.world;
    session.nav.reset();
    if (session.play_state == .stopped) return;
    // An id that the load gave to somebody new is theirs.
    for (rounds) |*told| if (world.bornAfter(told.entity, before)) {
        told.entity = world_mod.null_entity;
    };
    for (restored.agents) |*told| {
        told.entity = restored.by_saved.get(told.entity) orelse if (world.bornAfter(told.entity, before)) world_mod.null_entity else told.entity;
    }
    try session.nav.recall(world, rounds);
    try session.nav.recall(world, restored.agents);
}

/// What `Session` keeps for those who ask about the ground.
pub const Asking = struct {
    /// The level's ground for those who look on: nobody walks there. Made at
    /// the first such question.
    viewer: ?*Navigation = null,
    /// What the last question reads the level with.
    reader: Reader = .{},

    /// Forget the level.
    pub fn reset(self: *Asking) void {
        if (self.viewer) |viewer| viewer.reset();
    }

    pub fn deinit(self: *Asking, allocator: std.mem.Allocator) void {
        const viewer = self.viewer orelse return;
        viewer.deinit();
        allocator.destroy(viewer);
        self.viewer = null;
    }
};

/// The level's ground, ready to be asked about (docs/NAVIGATION.md → "Asking").
/// The game's own questions are part of the game, and build what they need in
/// its mesh. With `looks_on` the game goes on as if nobody had asked; a level
/// that does not play is only ever looked at. Good until the level changes.
pub fn ask(session: *Session, looks_on: bool) !Questions {
    session.nav_asking.reader = readerOf(session);
    const reader = &session.nav_asking.reader;
    const pool = try session.crowds.ensurePool();
    if (!looks_on and session.play_state != .stopped) return .ofGame(&session.nav, &session.world, reader, pool);
    const viewer = session.nav_asking.viewer orelse viewer: {
        const made = try session.allocator.create(Navigation);
        // The pool's threads make tiles in memory of their own.
        made.* = .init(session.allocator, session.host_allocator);
        session.nav_asking.viewer = made;
        break :viewer made;
    };
    return .ofOnlooker(viewer, &session.world, reader, pool);
}

/// Who sees whom, by what physics holds solid; null without physics, and in a
/// level that does not play: its bodies are made when it does.
pub fn eyesOf(session: *Session) ?navmesh.questions.Eyes {
    if (session.physics == null or session.play_state == .stopped) return null;
    return .{ .context = session, .clear = isClear };
}

fn isClear(context: *anyopaque, from: [3]f32, to: [3]f32, ignore: []const Entity) bool {
    const session: *Session = @ptrCast(@alignCast(context));
    const simulation = session.physics orelse return true;
    const start = math.vec3(from[0], from[1], from[2]);
    const along = math.vec3(to[0], to[1], to[2]) - start;
    const length = @sqrt(along[0] * along[0] + along[1] * along[1] + along[2] * along[2]);
    if (!(length > 1e-4)) return true;
    const direction = along / @as(math.Vec, @splat(length));
    return simulation.raycastFiltered(start, direction, length, .{ .ignore = ignore, .include_characters = false }) == null;
}

// ─── The debug picture ─────────────────────────────────────────────────────

/// Tiles one frame of an editor has built for it.
const tiles_a_frame = 6;

/// Once a frame, for a host that draws the level while it goes on: with the
/// `nav_mesh` layer on there is a little more ground to draw, and with it off
/// there is none.
pub fn keepShown(session: *Session) void {
    if (session.debug_draw.nav_mesh) show(session, session.procgen.focus, tiles_a_frame) else hide(session);
}

/// Say what the `nav_mesh` debug layer draws: the ground agents walk on as it
/// is, or in a level nobody walks in the ground of those who look on, of which
/// `most` tiles more are built, the nearest to `eye` first.
pub fn show(session: *Session, eye: ?[3]f32, most: usize) void {
    const wanted = shownOf(session, eye, most) catch |err| {
        log.warn("the walkable ground is not drawn ({s})", .{@errorName(err)});
        return hide(session);
    } orelse return hide(session);
    const world = &session.world;
    const carriers = world.entitiesWith(Shown);
    if (carriers.len == 1) {
        world.getComponentMut(carriers[0], Shown).?.* = wanted;
        return;
    }
    hide(session);
    const carrier = carrierOf(session) orelse return;
    world.setComponent(carrier, Shown, wanted) catch |err| log.warn("the walkable ground is not drawn ({s})", .{@errorName(err)});
}

pub fn hide(session: *Session) void {
    const world = &session.world;
    while (world.entitiesWith(Shown).len > 0) world.removeComponent(world.entitiesWith(Shown)[0], Shown);
}

fn shownOf(session: *Session, eye: ?[3]f32, most: usize) !?Shown {
    const walkers = session.nav.agents.walkers.items;
    if (session.play_state != .stopped and walkers.len > 0) {
        // The mesh most of them walk on.
        var counts: [navmesh.grounds.max_grounds]u32 = @splat(0);
        for (walkers) |*walker| counts[walker.ground] += 1;
        return .{
            .navigation = &session.nav,
            .ground = @intCast(std.mem.indexOfMax(u32, &counts)),
            .lay = layOf(session),
            .plays = true,
        };
    }
    var asking = try ask(session, true);
    asking.left = most;
    const agents = session.world.entitiesWith(components.NavAgent);
    const view = try asking.viewFor(&.{ .entity = if (agents.len > 0) agents[0] else null });
    try asking.coverRound(&view, eye orelse .{ 0, 0, 0 });
    return .{ .navigation = asking.navigation, .ground = view.ground, .lay = asking.reader.lay };
}

/// An entity to hang the hidden component on.
fn carrierOf(session: *const Session) ?Entity {
    const world = &session.world;
    inline for (.{ components.NavMesh, components.NavAgent, Transform }) |Component| {
        const entities = world.entitiesWith(Component);
        if (entities.len > 0) return entities[0];
    }
    return null;
}

// ─── From a script: `zigame.nav.*` ─────────────────────────────────────────

/// `ScriptRuntime.nav_hook`.
pub fn scriptAsk(ctx: *anyopaque, looks_on: bool) ?Questions {
    const session: *Session = @ptrCast(@alignCast(ctx));
    return ask(session, looks_on) catch |err| {
        log.warn("a question about the ground was not answered ({s})", .{@errorName(err)});
        return null;
    };
}

pub fn scriptEyes(ctx: *anyopaque) ?navmesh.questions.Eyes {
    return eyesOf(@ptrCast(@alignCast(ctx)));
}

pub fn scriptWalker(ctx: *anyopaque, entity: Entity) ?*const navmesh.walker.Walker {
    const session: *Session = @ptrCast(@alignCast(ctx));
    return session.nav.agents.walkerOf(entity);
}

pub fn scriptSent(ctx: *anyopaque, entity: Entity, target: Entity) void {
    const session: *Session = @ptrCast(@alignCast(ctx));
    session.nav.agents.sendAfter(&session.world, entity, target);
}

pub fn scriptLay(ctx: *anyopaque) navmesh.lay.Lay {
    return layOf(@ptrCast(@alignCast(ctx)));
}

/// Where the parts of the level come from that are in no component.
pub fn readerOf(session: *Session) Reader {
    var reader: Reader = .{
        .context = session,
        .geometry = geometry,
        .height_map = heightMap,
        .openings = openings,
        .growth = growth,
        .copies = copies,
        .voxels = voxels,
        .tiles = tiles,
        .lay = layOf(session),
    };
    if (session.physics) |simulation| reader.layers = simulation.layerMatrix();
    return reader;
}

/// How the places of the level lie on the ground's mesh: a 2D project is a
/// side view, and a floating origin has moved the level.
pub fn layOf(session: *const Session) navmesh.lay.Lay {
    return .{
        .origin = originOf(session),
        .flat = if (session.physics) |simulation| simulation.engine() == .two_d else false,
    };
}

/// Metres the floating origin has moved the level by.
fn originOf(session: *const Session) [3]f32 {
    const state = floating_origin.stateOf(&session.world) orelse return .{ 0, 0, 0 };
    var moved: [3]f32 = undefined;
    for (&moved, state.origin) |*lane, cells| lane.* = @floatCast(@as(f64, @floatFromInt(cells)) * @as(f64, state.cell));
    return moved;
}

fn tiles(context: *anyopaque, entity: Entity, out: []navmesh.sources.Block) usize {
    const session: *Session = @ptrCast(@alignCast(context));
    const simulation = session.physics orelse return 0;
    const map = session.world.getComponent(entity, components.Tilemap) orelse return 0;
    var boxes: [navmesh.sources.most_blocks]tile_colliders.Box = undefined;
    const most = @min(out.len, boxes.len);
    const count = simulation.tileBoxes(map.*, session.world.getComponent(entity, tilemap_asset.TilePatch), boxes[0..most]);
    for (out[0..count], boxes[0..count]) |*block, *box| block.* = .{ .centre = box.centre, .half = box.half };
    return count;
}

fn geometry(context: *anyopaque, spec: []const u8) ?navmesh.sources.Geometry {
    const session: *Session = @ptrCast(@alignCast(context));
    const simulation = session.physics orelse return null;
    const found = simulation.meshGeometry(spec) orelse return null;
    return .{ .positions = found.positions, .indices = found.indices };
}

fn heightMap(context: *anyopaque, entity: Entity) ?height_map.Handle {
    const session: *Session = @ptrCast(@alignCast(context));
    // Asking reads the file, whether or not anybody draws it.
    _ = height_terrain_ops.mapOf(session, entity) orelse return null;
    const handle = session.world.getComponent(entity, height_map.Handle) orelse return null;
    return handle.*;
}

/// Where a volume set into the height map is the ground, as for physics.
fn openings(context: *anyopaque, entity: Entity, out: *[height_ground.most_openings]height_ground.Opening) []const height_ground.Opening {
    const session: *Session = @ptrCast(@alignCast(context));
    return session.procgen.registry.openingsOf(entity, .solid, out);
}

/// What grows solid on the height map: every trunk and rock there is, whether
/// physics has a body stand there at the moment or not.
fn growth(context: *anyopaque, entity: Entity) ?height_ground.Growth {
    const session: *Session = @ptrCast(@alignCast(context));
    const soil = solid_growth_ops.Soil.of(session, entity) orelse return null;
    var models: @FieldType(height_ground.Growth, "models") = @splat(null);
    for (soil.rules, soil.kinds[0..soil.rules.len], models[0..soil.rules.len]) |*rule, given, *index| {
        const kind = given orelse continue;
        if (kind.model != null) if (solid_models.modelOf(session, rule.getMesh())) |model| {
            index.* = &model.index;
        };
    }
    return .{
        .entity = entity,
        .ground = soil.ground,
        .rules = soil.rules,
        .kinds = soil.kinds,
        .models = models,
        .masks = soil.masks,
        .stretch = soil.stretch,
        .signature = soil.signature,
        .volumes = &session.procgen.registry,
    };
}

/// The copies of a solid `ModelScatter`, whether physics has a body stand there at the moment or not.
fn copies(context: *anyopaque, entity: Entity) ?navmesh.copies_ground.Copies {
    const session: *Session = @ptrCast(@alignCast(context));
    const all = solid_growth_ops.Copies.of(session, entity) orelse return null;
    return .{
        .grid = &all.file.grid,
        .model = &all.model.shape,
        .index = &all.model.index,
        .stretch = all.stretch,
        .overhang = all.overhang(),
        .signature = all.signature,
    };
}

/// The voxels of a `Planet` or a `TerrainVolume` with collision. They have none
/// in a flat project, for physics or for this.
fn voxels(context: *anyopaque, entity: Entity) ?*const navmesh.voxel_ground.ChunkWorld {
    const session: *Session = @ptrCast(@alignCast(context));
    if (session.physics) |simulation| if (simulation.engine() == .two_d) return null;
    const instance = session.procgen.registry.get(entity) orelse return null;
    return if (instance.collision) &instance.world else null;
}

/// A file under `assets/` changed: what stands on its triangles is made again.
pub fn onAssetChanged(session: *Session, path: []const u8) void {
    session.nav.sources.invalidateFile(path) catch |err| log.warn("navigation keeps the old {s} ({s})", .{ path, @errorName(err) });
}
