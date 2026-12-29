//! **What did not change is not collected again** (docs/RENDERING.md → "Kept
//! draws"): how `WorldRenderer` keeps the table of `gpu/kept_draws.zig` in step
//! with the world, and draws a frame from it. Methods of `WorldRenderer`,
//! re-declared there:
//!
//! - `syncKept`, before anything is collected: what was written, moved or loaded
//!   since the last frame is made or moved in the table, and nothing else;
//! - `collectKept`, where every `MeshRenderer` was collected: the kept rows are
//!   looked at and picked, and the few entities that change by themselves go
//!   through `collectEntity` as they always did;
//! - `flushKept`, where `flushOpaque` was: the picks in drawing order, their
//!   instances laid out here when they are few and by the GPU when they are many
//!   or some are hidden (`gpu/world_hiding.zig`);
//! - `gatherKept`, once the frame's own instances are uploaded.
//!
//! **What a row is made from**, and what makes it again. Each has its test in
//! `kept_draws_render_tests.zig`:
//!
//! - the entity's `MeshRenderer`, `Material`, `Lod`, `Outline`, `FaceShading`,
//!   `Morph` and `BlendShapes`: the world's own record of what was written;
//! - its world matrix (its own transform, or an ancestor's, or the presented
//!   one of a live frame): `WorldMatrices.movedSince`;
//! - whether it is animated or flashing. Those components are written every
//!   tick, so only a change of the answer counts;
//! - the camera's distance, for a `Lod`; the detail levels are chosen anew
//!   every frame;
//! - what lies on it, which may be another's (`SurfaceWear` on a parent), and
//!   how far the world's origin has moved, where a surface is laid out in it;
//! - the assets: any load that landed, any file that changed, another root,
//!   levels turned on or off. All of it is another generation of the cache and
//!   makes everything again. A texture that got or gave back levels is only
//!   looked up again, by the batches that show it (`renewPictures`);
//! - whether the frame's light bounces (docs/RENDERING.md → "Bounced light"): a
//!   shader of a person's own is built for one or for the other. It is turned on
//!   or off once in a long while, and makes everything again;
//! - the reflection probe it stands in.
//!
//! The frame drawn from the table is the frame drawn without it, byte for byte;
//! `WorldRenderer.keep_draws` false draws it the old way, for the tests to
//! compare.
const std = @import("std");
const builtin = @import("builtin");
const wgpu = @import("wgpu");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const components = @import("../components/mod.zig");
const lod_mod = @import("../components/lod.zig");
const body_pose = @import("../animation/body_pose.zig");
const shown_shapes = @import("../animation/shown_shapes.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const ErasedStore = @import("../ecs/erased_store.zig").ErasedStore;
const material_file = @import("../assets/material_file.zig");
const air_moves = @import("air_moves.zig");
const caster_changes = @import("caster_changes.zig");
const culling = @import("culling.zig");
const forward = @import("forward_pipeline.zig");
const gpu_types = @import("gpu_types.zig");
const kept_draws = @import("kept_draws.zig");
const kept_gather = @import("kept_gather.zig");
const kept_hide = @import("kept_hide.zig");
const lamp_count = @import("lamp_count.zig");
const layered_pipeline = @import("layered_pipeline.zig");
const occluder_fade = @import("occluder_fade.zig");
const velocity_pass = @import("velocity_pass.zig");
const world_decals = @import("world_decals.zig");
const world_detail = @import("world_detail.zig");
const world_hiding = @import("world_hiding.zig");
const world_instances = @import("world_instances.zig");
const world_lighting = @import("world_lighting.zig");
const world_materials = @import("world_materials.zig");
const world_renderer = @import("world_renderer.zig");
const world_textures = @import("world_textures.zig");
const world_visibility = @import("world_visibility.zig");
const log = @import("../util/log.zig").scoped(.render);

const Allocator = std.mem.Allocator;
const Mat = math.Mat;
const Vec = math.Vec;
const InstanceData = gpu_types.InstanceData;
const PreviousModel = velocity_pass.PreviousModel;
const Stores = world_instances.Stores;
const WorldRenderer = world_renderer.WorldRenderer;
const none = kept_draws.none;

/// From how many instances on the GPU lays them out: below, copying them here
/// is done before a compute pass is set up.
const worth_gathering = 1024;

/// What the table was made from.
const From = struct {
    /// `World.write_revision`.
    world: u64,
    /// `WorldMatrices.revision`.
    matrices: u64,
    /// `AssetCache.generation`.
    assets: u32,
    /// `AssetCache.views_changed`: a texture has other levels since.
    views: u32,
    /// Somebody had a `SurfaceWear`.
    worn: bool,
    /// How far the world's origin had moved (`FrameSurfaces.origin`).
    origin: [3]f64,
    /// `probeDigest`.
    probes: u64,
    /// `ForwardPipeline.probes`: the surfaces read light probes.
    bounced: bool,
    /// `WorldRenderer.glass_casts`.
    glass: bool,
    /// `WorldRenderer.shades_all`.
    shades: bool,
};

/// What `WorldRenderer` keeps from frame to frame, and what this frame made of it.
pub const Keeping = struct {
    table: kept_draws.Kept = .{},
    /// What `table` was made from; null when it holds nothing.
    from: ?From = null,
    /// What a frame that kept nothing was drawn from.
    passed: ?From = null,
    /// The world as it was in the last frame drawn from a `table` that is made
    /// anew since: whoever was born later is none of those in it.
    lost: ?u64 = null,
    /// Make the table only when the frame before was of the same world and the
    /// same assets: what is drawn once (another project's screenshot), or is
    /// another every frame (a game that rolls back, a level still loading), is
    /// drawn the old way. The tests make it at once, so all of them draw from it.
    patient: bool = !builtin.is_test,
    /// Whether this frame is drawn from `table`.
    ready: bool = false,
    /// Set while an entity's rows are made: `collectEntity` writes down what it
    /// would draw.
    recorder: ?*Recorder = null,
    /// How many of `WorldRenderer.opaque_pending` are picked.
    picked: usize = 0,
    /// From how many instances on `gather` lays them out.
    gather_from: u32 = worth_gathering,
    gather: ?kept_gather.Gather = null,
    /// This frame's picks for `gather`, in the frame's arena; null when the CPU
    /// laid them out.
    gathering: ?[]const u32 = null,
    /// Which of `WorldRenderer.draws` are the picks; the opaque ones around
    /// them the frame makes itself.
    picked_draws: struct { first: usize = 0, end: usize = 0 } = .{},
    /// How many entities were made and moved, ever: what a test asserts stands
    /// still when the world does.
    made: u64 = 0,
    moved: u64 = 0,
    /// The triangles of the kept draws in this frame's picture.
    in_picture: u64 = 0,
    warned: bool = false,
    /// Whose turn it is to say which levels of its textures it needs.
    turns: world_textures.Turns = .{},
    /// What the camera's fade was on in the last frame.
    faded: std.ArrayList(Entity) = .empty,
    /// What moved in the draws the GPU lays out this frame (`noteMovers`), in the
    /// frame's arena.
    movers: []const velocity_pass.Mover = &.{},

    pub fn deinit(self: *Keeping, allocator: Allocator) void {
        self.table.deinit(allocator);
        if (self.gather) |*gather| gather.deinit(allocator);
        self.turns.touched.deinit(allocator);
        self.faded.deinit(allocator);
        self.* = undefined;
    }
};

/// What `collectEntity` writes down for one entity instead of drawing it.
pub const Recorder = struct {
    arena: Allocator,
    draws: std.ArrayList(kept_draws.Recorded) = .empty,
    /// The entity has something that poses it (`isAnimated`).
    animated: bool = false,
    /// It has to be collected every frame after all.
    loose: bool = false,
    /// What its `Lod` chose, when it has one.
    watching: ?Watching = null,
    /// Of the primitive being collected: its node's transform, its number, its
    /// detail levels, and the style its material was given.
    local: ?*const Mat = null,
    primitive: u32 = 0,
    levels: []const forward.MeshLevel = &.{},
    style: ?gpu_types.StyleParams = null,
    /// The entity takes no decal (`MeshRenderer.receive_decals`).
    refuses: bool = false,

    pub const Watching = struct { origin: Vec, steps: lod_mod.Steps, level: lod_mod.Level };

    fn begin(self: *Recorder, animated: bool) void {
        var draws = self.draws;
        draws.clearRetainingCapacity();
        self.* = .{ .arena = self.arena, .draws = draws, .animated = animated };
    }

    /// One draw of the entity (`WorldRenderer.pushDraw`).
    pub fn note(
        self: *Recorder,
        renderer: *WorldRenderer,
        mesh: *const forward.MeshBuffer,
        model: Mat,
        material: world_materials.ResolvedMaterial,
        flags: InstanceData.Flags,
        cast_shadows: bool,
        local_bounds: ?culling.Box,
    ) Allocator.Error!void {
        // Whose it is changes from frame to frame, and only a decal asks.
        var plain = flags;
        plain.receiver = world_decals.anyone;
        const made = renderer.madeDraw(mesh, model, material, plain, cast_shadows);
        try self.draws.append(self.arena, .{
            .draw = made.draw,
            .instance = made.instance,
            .model = model,
            .local = self.local,
            .bounds = local_bounds,
            .triangles = @intCast(world_instances.meshTriangles(mesh.*)),
            .wears = if (made.layers) |numbers| .{ .layers = numbers } else if (made.surface) |numbers| .{ .surface = numbers } else if (self.style) |style| .{ .style = style } else .plain,
            // A layer's thickness is measured in the mesh's own metres.
            .by_scale = made.layers != null,
            .by_place = made.surface != null and material.surface.isPlaced(),
            .receives = flags.receive_shadows,
            .refuses = self.refuses,
            .second_uv = material.params.second_uv,
            .turned_away = material.params.turned_away,
            .primitive = self.primitive,
            .levels = self.levels,
            .pictures = .{
                .maps = material.maps,
                .filter = material.filter,
                .mask = material.surface.mask,
                .box = world_textures.boxOf(mesh),
                .streamed = world_textures.isStreamed(&material.maps) or (if (material.surface.mask) |mask| mask.stream != null else false),
            },
            .need = .of(mesh, &material),
        });
        self.style = null;
    }
};

// ─── Keeping up ─────────────────────────────────────────────────────────────

/// Make what lays out so many draws on the GPU, and what leaves out those that
/// others hide where they have so many `triangles`: the first frame to need it,
/// of a scene seen from a corner till then, would wait for it. `moving` says
/// whether there are pictures that ask where everything was, and others.
pub fn warmKept(self: *WorldRenderer, draws: usize, triangles: u64, moving: [2]bool) void {
    const many = draws >= self.kept.gather_from;
    const hides = switch (self.hiding.mode) {
        .always => true,
        .never => false,
        .auto => triangles >= world_hiding.Judge.least(0),
    };
    if (!self.keep_draws or !(many or hides)) return;
    if (self.kept.gather == null) self.kept.gather = .init(self.device, self.queue);
    const gather = &self.kept.gather.?;
    for ([_]bool{ false, true }) |moves| if (moving[@intFromBool(moves)]) {
        if (many) _ = gather.gatherFor(false, moves);
        if (hides) _ = gather.gatherFor(true, moves);
    };
    if (!hides) return;
    self.hiding.pyramid.ensurePipelines();
    // With no memory for it a frame tries again.
    _ = gather.hiding(self.allocator) catch {};
}

/// Bring the table up to this frame's world, seen from `eye`; or leave this
/// frame to be collected as if there were none (`Keeping.ready` false).
pub fn syncKept(self: *WorldRenderer, arena: Allocator, world: *const World, eye: Vec) void {
    const kept = &self.kept;
    kept.ready = false;
    kept.gathering = null;
    kept.movers = &.{};
    kept.picked_draws = .{};
    if (!self.keep_draws) return self.forgetKept();
    // What a row wears is asked as it is made.
    self.surfaces.begin(world);
    const now = fromNow(self, world);
    kept.ready = bringUp(self, arena, world, eye, now) catch |err| failed: {
        // Only memory can run out here. The frame is drawn all the same.
        if (!kept.warned) log.warn("the kept draws are made again ({s})", .{@errorName(err)});
        kept.warned = true;
        self.forgetKept();
        break :failed false;
    };
    kept.passed = if (kept.ready) null else now;
}

/// Forget every kept row: the next frame makes them again.
pub fn forgetKept(self: *WorldRenderer) void {
    self.kept.ready = false;
    self.kept.passed = null;
    if (self.kept.from == null and self.kept.table.states.items.len == 0) return;
    clearTable(self);
    self.kept.from = null;
}

/// The levels the rows show go back to where a frame without them looks for them.
fn clearTable(self: *WorldRenderer) void {
    if (self.kept.from) |from| self.kept.lost = from.world;
    self.kept.table.clear(self.allocator, &self.detail.choices);
    self.forgetTurns();
}

fn fromNow(self: *const WorldRenderer, world: *const World) From {
    return .{
        .world = world.write_revision,
        .matrices = self.world_matrices.revision,
        .assets = self.assets.generation,
        .views = self.assets.views_changed,
        .worn = world.entitiesWith(components.SurfaceWear).len > 0,
        .origin = self.surfaces.origin,
        .probes = probeDigest(self),
        .bounced = self.pipeline.probes,
        .glass = self.glass_casts,
        .shades = self.shades_all,
    };
}

/// More lamps with shadows than eight of each are drawn from the table alone,
/// and a picture taken once has to show them.
fn asksForAtlas(self: *const WorldRenderer, world: *const World) bool {
    return lamp_count.Asked.of(world, self.effect_draw.casting).lamps > 0;
}

/// Whether the table is this frame's now.
fn bringUp(self: *WorldRenderer, arena: Allocator, world: *const World, eye: Vec, now: From) Allocator.Error!bool {
    const kept = &self.kept;
    const table = &kept.table;
    const allocator = self.allocator;
    const stores = Stores.of(world);
    var next = now;
    const known = if (kept.from) |from| try hearSince(self, arena, world, &stores, from, now) else false;
    if (known) {
        // A probe's own capture draws every mesh without one: whose box is
        // around what is settled by the frame it is taken for.
        const before = kept.from.?.probes;
        if (self.capturing) next.probes = before else if (before != now.probes) try placeInProbes(self, world);
        if (kept.from.?.views != now.views) try table.renewPictures(allocator, arena, &self.assets);
    } else {
        if (kept.patient and !asksForAtlas(self, world) and !(if (kept.passed) |passed| tellsApart(self, world, passed, now) else false)) {
            // Another world in between: the rows wait for theirs to come back.
            if (kept.from) |from| if (isSameWorld(from, now)) {
                clearTable(self);
                kept.from = null;
            };
            return false;
        }
        clearTable(self);
        try table.reach(allocator, world.idLimit());
        inline for (.{ components.MeshRenderer, components.MaterialComponent, components.FaceShading }) |T| {
            for (world.entitiesWith(T)) |entity| try table.touchMade(allocator, entity);
        }
        if (self.capturing) next.probes = 0;
    }
    const since = if (known) kept.from.?.world else null;
    kept.from = null;
    try table.lookAtDistances(allocator, eye);
    var recorder = Recorder{ .arena = arena };
    for (table.touched.items) |entity| {
        const state = &table.states.items[entity];
        const touch = state.touched;
        state.touched = .no;
        // The number of one that went goes straight to the next that comes, and its rows with it.
        if (since) |revision| if (world.bornAfter(entity, revision)) table.handOver(allocator, entity);
        if (touch == .move and try moveRows(self, entity, eye)) continue;
        try makeRows(self, &recorder, world, &stores, entity, eye);
    }
    if (kept.turns.begun) try kept.turns.touched.appendSlice(allocator, table.touched.items);
    table.touched.clearRetainingCapacity();
    if (kept.lost) |revision| {
        kept.lost = null;
        const moves = &table.throwers.moves;
        if (revision >> 40 == now.world >> 40) moves.goOn(allocator, Before{ .table = table, .world = world, .revision = revision }) else moves.forget();
    }
    kept.from = next;
    return true;
}

/// The rows of those that were in `table` before it was made anew.
const Before = struct {
    table: *const kept_draws.Kept,
    world: *const World,
    revision: u64,

    pub fn rowOf(self: Before, owner: air_moves.Owner) ?u32 {
        if (!self.world.isAlive(owner.entity) or self.world.bornAfter(owner.entity, self.revision)) return null;
        return self.table.rowOf(owner);
    }
};

fn isSameWorld(left: From, right: From) bool {
    return left.world >> 40 == right.world >> 40;
}

/// Whether what changed between two frames can be told apart entity by entity.
fn tellsApart(self: *const WorldRenderer, world: *const World, before: From, now: From) bool {
    if (before.assets != now.assets or before.bounced != now.bounced or before.glass != now.glass or before.shades != now.shades) return false;
    if (world.changesSince(components.MeshRenderer, before.world) == .all) return false;
    return self.world_matrices.movedSince(before.matrices) != .all;
}

/// Touch every entity something of which changed since `from`. False when
/// there is no telling whose: everything is made again.
fn hearSince(self: *WorldRenderer, arena: Allocator, world: *const World, stores: *const Stores, from: From, now: From) Allocator.Error!bool {
    if (from.assets != now.assets or from.bounced != now.bounced or from.glass != now.glass or from.shades != now.shades) return false;
    const table = &self.kept.table;
    if (table.surfaces.places.count() > 0 and !std.meta.eql(from.origin, now.origin)) return false;
    if (from.world != now.world) {
        inline for (.{ components.MeshRenderer, components.MaterialComponent, components.Lod, components.Outline, components.Fur, components.FaceShading, components.Morph, components.BlendShapes, shown_shapes.ShownShapes, components.NightLight }) |T| {
            var changes = world.changesSince(T, from.world);
            switch (changes) {
                .none => {},
                .all => return false,
                .some => |*written| while (written.next()) |entity| try table.touchMade(self.allocator, entity),
            }
        }
        // Written every tick: what counts is whether they are there.
        inline for (.{ components.Animator, components.AnimationLayers, components.PosedBones, limb_ik.Solve, body_pose.BodyPose }) |T| {
            var changes = world.changesSince(T, from.world);
            switch (changes) {
                .none => {},
                .all => return false,
                .some => |*written| while (written.next()) |entity| {
                    if (isAnimated(world, stores, entity) != table.stateOf(entity).animated) try table.touchMade(self.allocator, entity);
                },
            }
        }
        var flashes = world.changesSince(components.HitFlash, from.world);
        switch (flashes) {
            .none => {},
            .all => return false,
            .some => |*written| while (written.next()) |entity| {
                if (isFlashing(stores, entity) != table.stateOf(entity).flashing) try table.touchMade(self.allocator, entity);
            },
        }
        if ((from.worn or now.worn) and !try hearWear(self, arena, world, from.world)) return false;
    }
    // The sun moves, and nothing of a lamp was written.
    for (world.entitiesWith(components.NightLight)) |entity| {
        if (world_lighting.nightLevel(self, world, entity) != table.stateOf(entity).glow) try table.touchMade(self.allocator, entity);
    }
    if (from.matrices != now.matrices) {
        var moves = self.world_matrices.movedSince(from.matrices);
        switch (moves) {
            .none => {},
            .all => return false,
            .some => |*moved| while (moved.next()) |entity| try table.touchMoved(self.allocator, entity),
        }
    }
    return true;
}

/// Touch every entity that may wear something else since `revision`: a
/// `SurfaceWear` is on everything under it, unless it has a mesh itself, and who
/// is under whom changes too. False when there is no telling.
fn hearWear(self: *WorldRenderer, arena: Allocator, world: *const World, revision: u64) Allocator.Error!bool {
    const table = &self.kept.table;
    var over: std.ArrayList(Entity) = .empty;
    var wears = world.changesSince(components.SurfaceWear, revision);
    var places = world.entityChangesSince(revision);
    for ([_]*@TypeOf(wears){ &wears, &places }) |changes| switch (changes.*) {
        .none => {},
        .all => return false,
        .some => |*changed| while (changed.next()) |entity| try over.append(arena, entity),
    };
    var meshes = world.changesSince(components.MeshRenderer, revision);
    switch (meshes) {
        .none => {},
        .all => return false,
        .some => |*written| while (written.next()) |entity| {
            if (!world.hasComponent(entity, components.SurfaceWear)) continue;
            const had = table.stateOf(entity).kind != .absent;
            if (had != world.hasComponent(entity, components.MeshRenderer)) try over.append(arena, entity);
        },
    }
    while (over.pop()) |entity| {
        if (world.hasComponent(entity, components.MeshRenderer)) try table.touchMade(self.allocator, entity);
        try over.appendSlice(arena, world.getChildren(entity) orelse &.{});
    }
    return true;
}

fn isAnimated(world: *const World, stores: *const Stores, entity: Entity) bool {
    if (world.getComponent(entity, components.Animator) != null) return true;
    for ([_]?*ErasedStore{ stores.layers, stores.bones, stores.limbs, stores.bodies }) |kept| {
        if (kept) |store| if (store.getPtr(entity) != null) return true;
    }
    return false;
}

fn isFlashing(stores: *const Stores, entity: Entity) bool {
    const flash = Stores.get(components.HitFlash, stores.flash, entity) orelse return false;
    const radiance = flash.radiance();
    return radiance[0] != 0 or radiance[1] != 0 or radiance[2] != 0;
}

/// How many styles `entity` could need this frame (`world_camera.styleBound`
/// for one).
fn stylesOf(world: *const World, stores: *const Stores, entity: Entity) u8 {
    var count: u8 = 0;
    if (world.getComponent(entity, components.MaterialComponent)) |material| count += @intFromBool(material.isToon());
    count += @intFromBool(Stores.get(components.FaceShading, stores.face, entity) != null);
    if (world.getComponent(entity, components.MeshRenderer)) |renderer| count += @intFromBool(material_file.isMaterialFile(renderer.getMaterial()));
    return count;
}

/// Everything about `entity` that the table holds, from what it is now.
fn makeRows(self: *WorldRenderer, recorder: *Recorder, world: *const World, stores: *const Stores, entity: Entity, eye: Vec) Allocator.Error!void {
    const table = &self.kept.table;
    self.kept.made +%= 1;
    table.setStyles(entity, stylesOf(world, stores, entity));
    table.setCustom(entity, world_visibility.wearsCustom(self, world, entity));
    const state = &table.states.items[entity];
    state.animated = isAnimated(world, stores, entity);
    state.flashing = isFlashing(stores, entity);
    state.glow = world_lighting.nightLevel(self, world, entity);
    recorder.begin(state.animated);
    const renderer = world.getComponent(entity, components.MeshRenderer) orelse {
        table.unwatch(entity);
        return table.release(self.allocator, &self.detail.choices, entity, .absent);
    };
    recorder.refuses = !renderer.receive_decals;
    state.visible = renderer.visible;
    recorder.loose = state.flashing or changesByItself(stores, entity);
    if (!recorder.loose) {
        self.kept.recorder = recorder;
        defer self.kept.recorder = null;
        try self.collectEntity(recorder.arena, world, stores, entity, eye);
    }
    if (recorder.loose) {
        table.unwatch(entity);
        return table.release(self.allocator, &self.detail.choices, entity, .loose);
    }
    if (recorder.watching) |watching| {
        try table.watch(self.allocator, entity, watching.origin, watching.steps, watching.level);
    } else table.unwatch(entity);
    try table.put(self.allocator, &self.detail.choices, entity, recorder.draws.items, self.probeFor(self.world_matrices.worldOf(entity)));
}

/// An outline is a second draw of a pass of its own, and a face is shaded by
/// where its head looks: collected every frame.
fn changesByItself(stores: *const Stores, entity: Entity) bool {
    if (Stores.get(components.Fur, stores.fur, entity)) |coat| if (coat.active()) return true;
    if (Stores.get(components.Outline, stores.outline, entity)) |outline| if (outline.effectiveWidth() > 0) return true;
    if (Stores.get(components.FaceShading, stores.face, entity)) |face| if (face.active()) return true;
    return false;
}

/// Put `entity`'s rows where it stands now. False when they have to be made
/// again: its `Lod` chooses another mesh from there, or its size counts.
fn moveRows(self: *WorldRenderer, entity: Entity, eye: Vec) Allocator.Error!bool {
    const table = &self.kept.table;
    const model = self.world_matrices.worldOf(entity);
    self.kept.moved +%= 1;
    if (!table.moveWatch(entity, math.vec3(model[3][0], model[3][1], model[3][2]), eye)) return false;
    return table.move(self.allocator, entity, model, self.probeFor(model));
}

/// A number for which captured probes there are, where, and in which order they
/// are asked (`probeFor`).
fn probeDigest(self: *const WorldRenderer) u64 {
    var hasher = std.hash.Wyhash.init(0);
    var any = false;
    var iterator = self.shownCaptures().iterator();
    while (iterator.next()) |entry| {
        if (entry.value_ptr.captured_key == null) continue;
        any = true;
        hasher.update(std.mem.asBytes(entry.key_ptr));
        hasher.update(std.mem.asBytes(&entry.value_ptr.inverse_box));
        hasher.update(std.mem.asBytes(&entry.value_ptr.volume));
    }
    return if (any) hasher.final() | 1 else 0;
}

fn placeInProbes(self: *WorldRenderer, world: *const World) Allocator.Error!void {
    for (world.entitiesWith(components.MeshRenderer)) |entity| {
        try self.kept.table.setProbe(self.allocator, entity, self.probeFor(self.world_matrices.worldOf(entity)));
    }
}

// ─── Drawing ────────────────────────────────────────────────────────────────

/// Write down for whom the camera's fade began or ended: the frame draws such a
/// mesh and its shadow itself meanwhile.
fn noteFades(self: *WorldRenderer) Allocator.Error!void {
    const faded = &self.kept.faded;
    if (faded.items.len == 0 and self.faded_count == 0) return;
    for (faded.items) |entity| if (self.fadeShareOf(entity) == 0) self.kept.table.noteFade(self.allocator, entity, false);
    faded.clearRetainingCapacity();
    for (self.fade_shares.items, 0..) |share, entity| {
        if (share == 0) continue;
        try faded.append(self.allocator, @intCast(entity));
        self.kept.table.noteFade(self.allocator, @intCast(entity), true);
    }
}

/// `collectInstances`'s walk over every `MeshRenderer`, from the table: the
/// same draws in the same order.
pub fn collectKept(self: *WorldRenderer, arena: Allocator, world: *const World, stores: *const Stores, camera_pos: Vec) !void {
    const table = &self.kept.table;
    const near = self.beginTurn();
    table.look(self.allocator, &.{
        .near = near,
        .frustum = self.cull_view,
        .reach = self.cull_reach,
        .depth = self.view_depth,
        .occluders = if (self.occlusion_active) self.occlusion else null,
        .large = self.hiding.large(),
        .cover = self.decal_plan.coverOf(table.choosy > 0),
        .to_clip = self.decal_plan.view_proj,
    });
    if (near != null) self.askInTurn();
    const by_turns = near != null and !self.kept.turns.all;
    table.chooseLevels(self.allocator, self.detail.view, self.detail.choices.frame, world_detail.pixels);
    table.beginFrame(self.capturing);
    try noteFades(self);
    self.kept.picked = 0;
    self.cull_stats.distance +|= table.out_of_range;
    // What the rows name by number, before the frame's own.
    try self.styles.appendSlice(self.allocator, table.styles.items.items);
    if (table.layers.items.items.len > 0) {
        try self.layer_params.append(self.allocator, std.mem.zeroes(layered_pipeline.LayerParams));
        try self.layer_params.appendSlice(self.allocator, table.layers.items.items);
    }
    try self.surfaces.keep(self.allocator, table.surfaces.items.items, table.wears.items.items);
    const entities = world.entitiesWith(components.MeshRenderer);
    try table.picks.ensureTotalCapacity(self.allocator, entities.len);
    const fading = self.faded_count > 0;
    // The kept shadow maps find their casters in the table themselves.
    const maps_find_theirs = self.shadow_maps.choosing;
    const states = table.states.items;
    const rows = table.rows.slice();
    const flags = rows.items(.flags);
    const seen = rows.items(.seen);
    const nexts = rows.items(.next);
    var stats = culling.Stats{};
    var in_picture: u64 = 0;
    var floor = self.receiver_floor;
    for (entities) |entity| {
        const state = states[entity];
        if (state.kind != .kept or (fading and self.fadeShareOf(entity) > 0)) {
            self.receiver_floor = floor;
            try self.collectEntity(arena, world, stores, entity, camera_pos);
            floor = self.receiver_floor;
            try pickPending(self);
            continue;
        }
        // As `collectEntity` does: it may move in the next frame.
        if (state.visible) self.noteShown(entity);
        var triangles: u64 = 0;
        var row = state.first;
        while (row != none) : (row = nexts[row]) {
            const here = seen[row];
            const what = flags[row];
            // It comes into the picture, or the eye past it: what it shows is
            // wanted now. What it said before the eye came this near without
            // seeing it is asked anew once it is seen.
            if (by_turns) {
                if (!here.drawn) {
                    if (here.near) flags[row].sighted = false;
                } else if (!what.sighted) self.askUnsaid(row) else if (here.near) self.askAgain(row);
            }
            if (what.fading) {
                try pushFading(self, row, &stats, &triangles);
                if (here.drawn) floor = @min(floor, rows.items(.lowest)[row]);
                continue;
            }
            if (!here.drawn) {
                stats.meshes += 1;
                stats.occluded += @intFromBool(here.hidden);
                if (here.hidden) self.views.noteHidden(self.allocator, table.standsIn(row));
                if (!here.shadow) continue;
                stats.shadow_only += 1;
                if (maps_find_theirs) continue;
            } else {
                triangles += rows.items(.triangles)[row];
                floor = @min(floor, rows.items(.lowest)[row]);
                if (what.glass) self.sees_through = true;
                if (what.blended) {
                    try pushBlended(self, row, camera_pos);
                    continue;
                }
                if (here.under) try self.markRow(row);
            }
            const batch = rows.items(.batch)[row];
            const slot = table.batch_shown.items[batch * 2 + @intFromBool(!here.drawn)];
            const shown = if (slot != none) slot else try table.showBatch(self.allocator, batch, !here.drawn, groupOf(self, batch));
            try table.pick(self.allocator, if (here.large) row | kept_draws.large_bit else row, shown, rows.items(.step)[row], what.toon, what.holes, rows.items(.smooth)[row]);
        }
        in_picture += triangles;
        self.noteHeaviest(entity, triangles);
    }
    self.kept.in_picture = in_picture;
    self.receiver_floor = floor;
    self.cull_stats.meshes +|= stats.meshes;
    self.cull_stats.shadow_only +|= stats.shadow_only;
    self.cull_stats.occluded +|= stats.occluded;
}

/// The group 0 `batch`'s rows are drawn with: their probe's.
fn groupOf(self: *const WorldRenderer, batch: u32) ?wgpu.WGPUBindGroup {
    if (self.capturing) return null;
    const probe = self.kept.table.batches.items[batch].probe orelse return null;
    const capture = self.shownCaptures().getPtr(probe) orelse return null;
    return capture.scene_group;
}

/// Pick the opaque draws the frame made itself since the last call.
fn pickPending(self: *WorldRenderer) !void {
    for (self.opaque_pending.items[self.kept.picked..], self.kept.picked..) |*item, index| {
        try self.kept.table.pickFresh(self.allocator, @intCast(index), item.draw, item.depth, kept_draws.smoothOf(&item.instance), item.bounds);
    }
    self.kept.picked = self.opaque_pending.items.len;
}

/// A row that is blended waits for the sort of its like, as in `pushDraw`.
fn pushBlended(self: *WorldRenderer, row: u32, camera_pos: Vec) !void {
    const rows = self.kept.table.rows.slice();
    const batch = rows.items(.batch)[row];
    const instance = rows.items(.instance)[row];
    var draw = self.kept.table.batches.items[batch].draw;
    draw.instance_buffer = self.instance_buffer;
    draw.scene_bind_group = groupOf(self, batch);
    draw.toon = rows.items(.flags)[row].toon;
    draw.holes = rows.items(.flags)[row].holes;
    // As in `pushDrawWithin`.
    if (self.velocity_frame and self.follows_all and rows.items(.flags)[row].moved) if (rows.items(.making)[row].bounds) |box| {
        const now, const before = placesOf(self, row);
        if (!std.mem.eql(u8, std.mem.asBytes(&now), std.mem.asBytes(&before))) {
            try self.moved_panes.append(self.allocator, .{ .box = box, .now = now, .before = before });
        }
    };
    const origin = math.vec3(instance.model_c3[0], instance.model_c3[1], instance.model_c3[2]);
    try self.translucent.append(self.allocator, .{ .draw = draw, .instance = instance, .depth = math.length3(origin - camera_pos)[0], .bounds = rows.items(.making)[row].bounds });
}

/// A row between two of its detail levels: two draws of the frame's own, each
/// leaving out the pixels of the other (`world_detail.partsOf`).
fn pushFading(self: *WorldRenderer, row: u32, stats: *culling.Stats, triangles: *u64) !void {
    const table = &self.kept.table;
    const rows = table.rows.slice();
    const flags = rows.items(.flags)[row];
    const here = rows.items(.seen)[row];
    const making = &rows.items(.making)[row];
    const entry = table.levelsOf(row);
    const Part = struct { level: u8, fade: f32, casts: bool };
    const parts = [_]Part{
        .{ .level = entry.shown.level, .fade = -(1 - entry.shown.gone), .casts = flags.casts },
        .{ .level = entry.shown.leaving.?, .fade = entry.shown.gone, .casts = false },
    };
    for (parts) |part| {
        if (!here.drawn) {
            stats.meshes += 1;
            stats.occluded += @intFromBool(here.hidden);
            if (here.hidden and part.casts == flags.casts) self.views.noteHidden(self.allocator, table.standsIn(row));
            if (!here.shadow or !part.casts) continue;
            stats.shadow_only += 1;
        } else triangles.* += entry.triangles[part.level];
        const batch = entry.batches[part.level];
        var draw = table.batches.items[batch].draw;
        draw.scene_bind_group = groupOf(self, batch);
        draw.shadow_only = !here.drawn;
        draw.cast_shadows = part.casts;
        draw.shadow_box = table.whereRowIs(row);
        draw.toon = flags.toon;
        draw.holes = true;
        var instance = rows.items(.instance)[row];
        instance.flags[0] = occluder_fade.packFlag(making.receives, part.fade) + gpu_types.InstanceData.packRest(making.second_uv, making.turned_away);
        if (here.under) try self.markDraw(&draw, &instance, self.receiverOf(rows.items(.entity)[row], !making.refuses), making.bounds, instance.modelMatrix());
        try self.opaque_pending.append(self.allocator, .{
            .draw = draw,
            .instance = instance,
            .order = @intCast(self.opaque_pending.items.len),
            .depth = rows.items(.step)[row],
            .bounds = making.bounds,
        });
        if (self.velocity_frame) try self.pending_previous.append(self.allocator, previousOf(self, row));
    }
    try pickPending(self);
}

/// Where a row was drawn on the last frame with motion vectors.
fn previousOf(self: *const WorldRenderer, row: u32) PreviousModel {
    const rows = self.kept.table.rows.slice();
    if (!rows.items(.flags)[row].moved) return ownModel(&rows.items(.instance)[row]);
    return .of(placesOf(self, row)[1]);
}

/// A row's model on this frame, and on the last with motion vectors.
fn placesOf(self: *const WorldRenderer, row: u32) [2]Mat {
    const rows = self.kept.table.rows.slice();
    const entity = rows.items(.entity)[row];
    const now = self.world_matrices.worldOf(entity);
    const before = self.lastWorld(entity, now);
    const local = rows.items(.making)[row].local orelse return .{ now, before };
    return .{ math.mul(local.*, now), math.mul(local.*, before) };
}

fn ownModel(instance: *const InstanceData) PreviousModel {
    return .{ .columns = instance.model_c0 ++ instance.model_c1 ++ instance.model_c2 ++ instance.model_c3 };
}

/// **What moved by itself in the draws the GPU is to lay out**, each with where it
/// was, for the motion vectors (`velocity_pass.Frame.movers`): no list on the CPU
/// has their instances. One that stood still is not among them, whatever else
/// about it changed, unless its shape did. The picture's draws are the renderer's
/// from `first` on; `picked.ids` are not the gather's yet (`leaveToGather`).
fn noteMovers(self: *WorldRenderer, arena: Allocator, picked: kept_draws.Arranged, first: usize) Allocator.Error!void {
    const table = &self.kept.table;
    if (table.moved.items.len == 0 and self.opaque_pending.items.len == 0) return;
    const flags = table.rows.items(.flags);
    const instances = table.rows.items(.instance);
    var movers: std.ArrayList(velocity_pass.Mover) = .empty;
    var at: usize = 0;
    for (picked.runs, first..) |run, draw| {
        const ids = picked.ids[at..][0..run.count];
        at += run.count;
        const shown = &table.shown.items[run.shown].draw;
        if (shown.shadow_only) continue;
        const reshaped = shown.previous_vertex_buffer != null;
        for (ids) |id| {
            const own = id & ~kept_draws.fresh_bit;
            const fresh = own != id;
            if (!fresh and !flags[id].moved) continue;
            const now = ownModel(if (fresh) &self.opaque_pending.items[own].instance else &instances[id]);
            const before = if (fresh) self.pending_previous.items[own] else previousOf(self, id);
            if (!reshaped and std.mem.eql(u8, std.mem.asBytes(&now), std.mem.asBytes(&before))) continue;
            try movers.append(arena, .{ .draw = @intCast(draw), .now = now, .before = before });
        }
    }
    self.kept.movers = movers.items;
}

// ─── Shadows ────────────────────────────────────────────────────────────────

/// What to keep with a shadow map this frame drew: `castersChangedSince` it
/// says what became of the casters after.
pub fn casterMark(self: *const WorldRenderer) u64 {
    return self.kept.table.casters.count;
}

/// **Which shadow casters changed since `mark`, and where**: the world boxes in
/// which a kept draw that throws a shadow was or is since it came, went, moved,
/// changed its mesh, or began or ended to fade. Asked once a frame's draws are
/// collected.
///
/// Of the kept draws alone. What the frame collects anew (a skinned or morphed
/// body, cloth, terrain, a crowd) changes every frame as far as anyone knows: it
/// is in `opaque_pending` and among `draws`. So is a mesh while it fades, for the
/// camera or from one detail level to the next, and its shadow with it.
pub fn castersChangedSince(self: *const WorldRenderer, mark: u64) caster_changes.Changes {
    if (!self.kept.ready) return .{ .all = true };
    return self.kept.table.casters.since(mark);
}

/// `flushOpaque`, over the picks: every batch one instanced draw, its instances
/// side by side in drawing order.
pub fn flushKept(self: *WorldRenderer, arena: Allocator) !void {
    const table = &self.kept.table;
    try pickPending(self);
    const picked = try table.arrange(arena);
    try self.chooseAmongPicks(arena, picked.ids, self.kept.in_picture);
    const hiding = &self.hiding;
    const count: u32 = @intCast(picked.ids.len);
    const fits = table.rows.len <= kept_gather.max_instances and self.instances.items.len + count <= kept_gather.max_instances;
    hiding.testing = hiding.testing and fits and count > 0;
    const by_gpu = fits and (hiding.testing or count >= self.kept.gather_from);
    if (by_gpu and self.kept.gather == null) self.kept.gather = .init(self.device, self.queue);
    var draw_from: struct { buffer: wgpu.WGPUBuffer, before: ?wgpu.WGPUBuffer = null, at: u32 } = undefined;
    if (by_gpu) {
        const target = self.kept.gather.?.target(count, self.drawsAllMotion());
        draw_from = .{ .buffer = target.instances, .before = target.before, .at = 0 };
        if (self.velocity_frame and self.follows_all) try noteMovers(self, arena, picked, self.draws.items.len);
        try leaveToGather(self, picked.ids);
    } else {
        draw_from = .{ .buffer = self.instance_buffer, .at = @intCast(self.instances.items.len) };
        try layOut(self, picked.ids);
    }
    try self.draws.ensureUnusedCapacity(self.allocator, picked.runs.len);
    self.kept.picked_draws = .{ .first = self.draws.items.len, .end = self.draws.items.len + picked.runs.len };
    const runs = try arena.alloc(kept_hide.Run, if (hiding.testing) picked.runs.len else 0);
    const arguments = if (hiding.testing) (try self.kept.gather.?.hiding(self.allocator)).target(runs.len) else null;
    hiding.runs = runs;
    for (picked.runs, 0..) |run, index| {
        const shown = &table.shown.items[run.shown];
        var draw = shown.draw;
        draw.instance_buffer = draw_from.buffer;
        draw.previous_buffer = draw_from.before;
        draw.instance_offset = draw_from.at;
        draw.instance_count = run.count;
        if (by_gpu) draw.smoothest = shown.smoothest;
        if (hiding.testing) {
            runs[index] = .of(&shown.draw, shown.bounds, draw_from.at, run.count);
            if (runs[index].flags.tested) {
                draw.seen_args = arguments;
                draw.seen_at = kept_hide.Hider.argumentsAt(index);
            }
        }
        draw_from.at += run.count;
        self.draws.appendAssumeCapacity(draw);
    }
}

/// The picked instances into `instances`, one by one.
fn layOut(self: *WorldRenderer, ids: []const u32) !void {
    const instances = self.kept.table.rows.items(.instance);
    try self.instances.ensureUnusedCapacity(self.allocator, ids.len);
    for (ids) |id| {
        self.instances.appendAssumeCapacity(if (id & kept_draws.fresh_bit != 0) self.opaque_pending.items[id & ~kept_draws.fresh_bit].instance else instances[id]);
    }
    if (!self.velocity_frame) return;
    try self.instance_previous.ensureUnusedCapacity(self.allocator, ids.len);
    for (ids) |id| {
        self.instance_previous.appendAssumeCapacity(if (id & kept_draws.fresh_bit != 0) self.pending_previous.items[id & ~kept_draws.fresh_bit] else previousOf(self, id));
    }
}

/// Only what the GPU does not have into `instances`: the frame's own, and where
/// every instance takes its last place along (`drawsAllMotion`) each row that
/// moved, with where it was. `ids` name them there from now on.
fn leaveToGather(self: *WorldRenderer, ids: []u32) !void {
    const pending = self.opaque_pending.items;
    const first: u32 = @intCast(self.instances.items.len);
    try self.instances.ensureUnusedCapacity(self.allocator, pending.len);
    for (pending) |*item| self.instances.appendAssumeCapacity(item.instance);
    if (self.velocity_frame) try self.instance_previous.appendSlice(self.allocator, self.pending_previous.items);
    const rows = self.kept.table.rows.slice();
    const watched = self.drawsAllMotion() and self.kept.table.moved.items.len > 0;
    if (watched or pending.len > 0) for (ids) |*id| {
        if (id.* & kept_draws.fresh_bit != 0) {
            id.* += first;
        } else if (watched and rows.items(.flags)[id.*].moved) {
            try self.instances.append(self.allocator, rows.items(.instance)[id.*]);
            try self.instance_previous.append(self.allocator, previousOf(self, id.*));
            id.* = kept_draws.fresh_bit | @as(u32, @intCast(self.instances.items.len - 1));
        }
    };
    self.kept.gathering = ids;
}

/// Have the GPU lay this frame's picks out, now that the frame's own instances
/// are in `instance_buffer`; nothing when the CPU did. With `hide`, the seen of
/// each draw first.
pub fn gatherKept(self: *WorldRenderer, encoder: wgpu.WGPUCommandEncoder, hide: ?kept_hide.Input) !void {
    const picks = self.kept.gathering orelse return;
    self.kept.gathering = null;
    const table = &self.kept.table;
    try self.kept.gather.?.encode(self.allocator, encoder, .{
        .hide = hide,
        .rows = table.rows.items(.instance),
        .stale = table.stale.items,
        .picks = picks,
        .fresh = self.instance_buffer,
        .fresh_capacity = self.instance_capacity,
        .fresh_before = if (self.drawsAllMotion()) self.mesh_velocity.?.previous else null,
    });
    table.forgetStale();
}
