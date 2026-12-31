//! **What a world has for rays to meet** (docs/RENDERING.md → "The scene rays are
//! traced through"): reads a `World` as the renderer does and tells a
//! `gpu/trace_scene.zig` which meshes stand where and what they look like.
//!
//! In it: the built-in shapes, glTF models, `Terrain` from noise and from height
//! maps, planets and voxel ground with what stands on them, water nobody sees through, skinned
//! characters, and cloth for a picture. Out of it: see-through surfaces, sprites,
//! particles, decals and crowds.
//!
//! Two uses, two amounts of detail (`Options.exact`). A picture traced ray by ray
//! asks for every triangle, and a character's skin where its pose puts it. Light
//! bouncing around asks for less: a model's coarser detail levels, ground in
//! wider steps farther off, a character as a rounded box around each joint,
//! which moves without a mesh being built, and no cloth, which is another mesh at
//! every step.
//!
//! What it told is kept by entity (`Group`), and what became of it since comes from
//! the world's own books: which entities were written (`World.changesSince`) and
//! which moved (`WorldMatrices.movedSince`). A frame looks at those and at nothing
//! else, however much stands still. **`listen` is the one place that decides
//! whether anything has to be looked at again.**
const std = @import("std");
const wgpu = @import("wgpu");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const animation = @import("../animation/animation.zig");
const asset_cache = @import("../assets/cache.zig");
const asset_path = @import("../assets/asset_path.zig");
const cloth_mod = @import("../cloth/cloth.zig");
const components = @import("../components/mod.zig");
const gltf = @import("../assets/gltf.zig");
const ground_rules = @import("../terrain/ground_rules.zig");
const height_map = @import("../terrain/height_map.zig");
const opening_mod = @import("../terrain/opening.zig");
const mesh_mod = @import("../scene/mesh/mesh.zig");
const cube_mesh = @import("../scene/mesh/cube.zig");
const sphere_mesh = @import("../scene/mesh/sphere.zig");
const plane_mesh = @import("../scene/mesh/plane.zig");
const cylinder_mesh = @import("../scene/mesh/cylinder.zig");
const cone_mesh = @import("../scene/mesh/cone.zig");
const torus_mesh = @import("../scene/mesh/torus.zig");
const chunk_mesher = @import("../procgen/chunk_mesher.zig");
const procgen_terrain = @import("../procgen/terrain.zig");
const terrain_window = @import("../procgen/terrain_window.zig");
const texture_mod = @import("../assets/texture.zig");
const trace_scene = @import("trace_scene.zig");
const trace_tiles = @import("trace_tiles.zig");
const world_instances = @import("world_instances.zig");
const world_lighting = @import("world_lighting.zig");
const world_materials = @import("world_materials.zig");
const world_renderer = @import("world_renderer.zig");
const world_shapes = @import("world_shapes.zig");
const Entity = @import("../ecs/sparse_set.zig").Entity;
const world_mod = @import("../ecs/world.zig");
const World = world_mod.World;

const Allocator = std.mem.Allocator;
const Mat = math.Mat;
const Primitive = world_renderer.Primitive;
const Surface = trace_scene.Surface;
const TraceScene = trace_scene.TraceScene;
const Vertex = mesh_mod.Vertex;
const WorldRenderer = world_renderer.WorldRenderer;

pub const Options = struct {
    /// Every triangle, and characters in their skin: a traced picture's.
    exact: bool = false,
    /// Texels along the copy of each material picture.
    tile: u32 = 64,
    /// Build meshes off the frame.
    background: bool = true,
    /// Each look is for a picture that knows of none before it (`trace_scene.Options.alone`).
    alone: bool = false,
    /// The most things the scene has room for (`trace_scene.Options.most`).
    most: u32 = trace_scene.most_instances,
};

/// Entities whose components are compared a frame, when many have to be.
const looks_a_frame = 1024;
/// Entities with a `Lod` asked a frame which level they show from here.
const steps_a_frame = 64;
/// In how many steps light sees a lamp come up at dusk.
const lamp_steps: f32 = 16;
/// Skinned characters moved into their pose a frame.
const poses_a_frame = 16;
/// Pieces of ground (a tile, a chunk) whose triangles are copied a frame.
const pieces_a_frame = 6;
/// Metres around the eye in which voxel ground is there for light, and what
/// stands on it.
const chunk_reach: f32 = 260;
const scatter_reach: f32 = 60;
/// Quads along a tile of a height map.
const ground_quads: u32 = 32;
/// What light needs of a height map up close: no finer than this, in metres.
const ground_step: f32 = 1.5;
/// Meshes with fewer triangles are traced as they are.
const plain_triangles = 2048;
/// A detail level stands in for a mesh when it strays less than this share of
/// its size.
const level_error: f32 = 0.01;

const GroupKind = enum(u8) { terrain, ground, chunk, scatter, water, cloth };
const GroupKey = struct { kind: GroupKind, entity: Entity, part: u64 = 0 };

const Part = struct {
    id: trace_scene.InstanceId,
    mesh: *trace_scene.Mesh,
    /// From the mesh to the group's own space.
    local: Mat,
    /// Which limb of which model it is; 0 for all that is no limb.
    limb: u64 = 0,
};

/// What one entity, or one piece of ground, put in the scene.
const Group = struct {
    parts: std.ArrayList(Part) = .empty,
    matrix: Mat = math.identity(),
    /// Everything its parts were made from; 0 when they have to be looked at again.
    digest: u64 = 0,
    /// When it was last there. Not kept for a `MeshRenderer`: the world tells.
    seen: u64 = 0,
    /// Some of its limbs were only put there, and lie at rest instead of in its pose.
    rests: bool = false,
};

/// What is known of a `MeshRenderer` beside its group.
const Look = struct {
    /// A few bytes of the component (`glanceAt`); 0 while it isn't in the scene.
    glance: u64 = 0,
    /// A character whose parts follow its pose.
    posed: bool = false,
    /// It is in `Collector.waiting`.
    waits: bool = false,
    /// How far up its lamp was (`Collector.lampOf`).
    lamp: f32 = 1,
};

/// How far the world and what is drawn of it had come at a look.
const Seen = struct {
    /// `World.write_revision`.
    world: u64,
    /// `WorldMatrices.revision`.
    matrices: u64,
    /// `AssetCache.generation`.
    assets: u64,
};

/// What may be another since the last look.
const Heard = struct {
    /// How far that look was; null when nothing is known of this world.
    since: ?Seen,
    /// Something was written, loaded or moved.
    any: bool,
};

/// What a frame is collected from.
const View = struct {
    renderer: *WorldRenderer,
    arena: Allocator,
    world: *const World,
    eye: [3]f32,
};

const Wanted = struct { mesh: *trace_scene.Mesh, local: Mat, surface: Surface, limb: u64 = 0 };

/// A rounded box around what one joint moves, in the space the skin rests in.
const Limb = struct { joint: u32, centre: [3]f32, half: [3]f32 };
const BodyKey = struct { model: u64, primitive: u32 };
/// The limbs of a skin, as of one `MeshAsset.load` of its file.
const Body = struct { load: u32, limbs: []Limb };

pub const Collector = struct {
    allocator: Allocator,
    options: Options,
    scene: TraceScene,
    /// The group of each `MeshRenderer`, by entity, and what else is known of it.
    renderers: std.ArrayList(Group) = .empty,
    looks: std.ArrayList(Look) = .empty,
    /// `MeshRenderer`s that are to be compared in full, the next one at `reached`:
    /// what was written, and everything when nobody can say what was.
    waiting: std.ArrayList(Entity) = .empty,
    reached: usize = 0,
    /// The `Lod` that is asked next.
    stepping: usize = 0,
    /// How many looks at an entity there have been: what a test asserts stands
    /// still when the world does.
    looked: u64 = 0,
    others: std.AutoHashMapUnmanaged(GroupKey, Group) = .empty,
    bodies: std.AutoHashMapUnmanaged(BodyKey, Body) = .empty,
    wanted: std.ArrayList(Wanted) = .empty,
    posed: std.ArrayList(Entity) = .empty,
    stamp: u64 = 0,
    /// The last look, null before the first and after one that was cut short.
    seen: ?Seen = null,
    /// `AssetCache.generation` as of this look.
    generation: u64 = 0,
    pose_cursor: usize = 0,
    /// Something wanted isn't built yet, so what it replaces stays.
    unfinished: bool = false,
    /// Pieces of ground copied this frame.
    pieces: usize = 0,
    /// Something was left for the next frame.
    behind: bool = false,

    pub fn init(allocator: Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, options: Options) Collector {
        return .{
            .allocator = allocator,
            .options = options,
            .scene = .init(allocator, device, queue, .{ .tile = options.tile, .background = options.background, .alone = options.alone, .large_glow_only = !options.exact, .most = options.most }),
        };
    }

    pub fn deinit(self: *Collector) void {
        for (self.renderers.items) |*group| group.parts.deinit(self.allocator);
        self.renderers.deinit(self.allocator);
        self.looks.deinit(self.allocator);
        self.waiting.deinit(self.allocator);
        var others = self.others.valueIterator();
        while (others.next()) |group| group.parts.deinit(self.allocator);
        self.others.deinit(self.allocator);
        var bodies = self.bodies.valueIterator();
        while (bodies.next()) |body| self.allocator.free(body.limbs);
        self.bodies.deinit(self.allocator);
        self.wanted.deinit(self.allocator);
        self.posed.deinit(self.allocator);
        self.scene.deinit();
        self.* = undefined;
    }

    /// Tell the scene what `world` has in it now, seen from `eye`. The world's
    /// matrices are this frame's already. With `whole`, everything is looked
    /// at and built before this answers: a still picture's.
    pub fn collect(self: *Collector, renderer: *WorldRenderer, arena: Allocator, world: *const World, eye: [3]f32, whole: bool) !void {
        self.stamp += 1;
        const every = whole or self.options.exact;
        const heard = self.listen(renderer, world);
        // What was heard is heard once: after a look cut short all is compared.
        errdefer self.seen = null;
        const view: View = .{ .renderer = renderer, .arena = arena, .world = world, .eye = eye };
        try self.lookAround(view, every, heard);
        if (!every) return;
        self.scene.finishBuilding(null);
        // Where something else stood in for what is there now.
        if (self.unfinished) try self.lookAround(view, every, heard);
    }

    fn lookAround(self: *Collector, view: View, every: bool, heard: Heard) !void {
        const renderer = view.renderer;
        const world = view.world;
        self.unfinished = false;
        self.pieces = 0;
        const was_behind = self.behind;
        self.behind = false;
        try self.collectRenderers(view, every, heard);
        if (heard.any or was_behind or every or world.entitiesWith(components.Terrain).len > 0 or renderer.chunk_source != null or world.entitiesWith(cloth_mod.Handle).len > 0) {
            try self.collectTerrains(renderer, world, view.eye, every);
            try self.collectChunks(renderer, world, view.eye, every);
            try self.collectWaters(renderer, world);
            if (self.options.exact) try self.collectCloths(renderer, world);
            // Nobody looks before all is built, or it is another world's.
            self.sweepOthers(every or heard.since == null);
        }
        self.behind = self.behind or self.unfinished;
        try self.takeIn(every or heard.since == null);
    }

    /// Have what the scene had no room for take the room of what went since. Looking for it takes a while where there
    /// is so much, so one frame in sixteen does, or this one when it has to be `now`: the first of another world, and
    /// a still.
    fn takeIn(self: *Collector, now: bool) !void {
        if (!self.scene.makesRoom() or !(now or self.stamp % 16 == 0)) return;
        for (self.renderers.items) |*group| if (!try self.takeInOf(group)) return;
        var others = self.others.valueIterator();
        while (others.next()) |group| if (!try self.takeInOf(group)) return;
    }

    /// Those of one group. Whether there is room for more.
    fn takeInOf(self: *Collector, group: *Group) !bool {
        for (group.parts.items) |*part| {
            if (self.scene.hasRoom(part.id)) continue;
            if (!self.scene.makesRoom()) return false;
            part.id = try self.scene.takeIn(part.id);
        }
        return true;
    }

    /// What may be another since the last look at `world`: a component written, an
    /// asset landed, something moved.
    fn listen(self: *Collector, renderer: *const WorldRenderer, world: *const World) Heard {
        const now: Seen = .{ .world = world.write_revision, .matrices = renderer.world_matrices.revision, .assets = renderer.assets.generation };
        const before = self.seen;
        self.seen = now;
        self.generation = now.assets;
        const known = before orelse return .{ .since = null, .any = true };
        if (known.world >> world_mod.world_epoch_shift != now.world >> world_mod.world_epoch_shift) return .{ .since = null, .any = true };
        return .{ .since = known, .any = !std.meta.eql(known, now) };
    }

    // ─── Groups ───────────────────────────────────────────────────────────────

    /// Make `self.wanted` the parts of `group`, standing at `matrix`. A mesh
    /// that isn't built yet leaves what it replaces where it is.
    fn settle(self: *Collector, group: *Group, matrix: Mat, digest: u64) !void {
        group.digest = digest;
        errdefer group.digest = 0;
        group.matrix = matrix;
        for (self.wanted.items, 0..) |wanted, index| {
            const at = math.mul(wanted.local, matrix);
            if (index >= group.parts.items.len) {
                try group.parts.ensureUnusedCapacity(self.allocator, 1);
                const id = try self.scene.place(wanted.mesh, at, wanted.surface);
                group.parts.appendAssumeCapacity(.{ .id = id, .mesh = wanted.mesh, .local = wanted.local, .limb = wanted.limb });
                group.rests = group.rests or wanted.limb != 0;
                continue;
            }
            const part = &group.parts.items[index];
            if (part.mesh != wanted.mesh) {
                if (!wanted.mesh.ready() and !wanted.mesh.empty and part.mesh.ready()) {
                    // Looked at again next frame, when it may be there.
                    group.digest = 0;
                    self.unfinished = true;
                    continue;
                }
                const id = try self.scene.place(wanted.mesh, at, wanted.surface);
                self.scene.remove(part.id);
                part.* = .{ .id = id, .mesh = wanted.mesh, .local = wanted.local, .limb = wanted.limb };
                group.rests = group.rests or wanted.limb != 0;
                continue;
            }
            // The same limb painted anew stays in its pose.
            if (wanted.limb == 0 or part.limb != wanted.limb) {
                part.local = wanted.local;
                part.limb = wanted.limb;
                group.rests = group.rests or wanted.limb != 0;
            }
            self.scene.move(part.id, math.mul(part.local, matrix));
            self.scene.repaint(part.id, wanted.surface);
        }
        self.trim(group, self.wanted.items.len);
    }

    fn trim(self: *Collector, group: *Group, keep: usize) void {
        while (group.parts.items.len > keep) self.scene.remove(group.parts.pop().?.id);
    }

    /// The same parts, wherever `matrix` puts them now.
    fn carry(self: *Collector, group: *Group, matrix: Mat) !void {
        if (sameBits(&group.matrix, &matrix)) return;
        group.matrix = matrix;
        for (group.parts.items) |*part| self.scene.move(part.id, math.mul(part.local, matrix));
    }

    fn want(self: *Collector, mesh: *trace_scene.Mesh, local: Mat, surface: Surface) !void {
        try self.wanted.append(self.allocator, .{ .mesh = mesh, .local = local, .surface = surface });
    }

    /// The group of a piece of the world that is no `MeshRenderer`, seen now.
    fn other(self: *Collector, key: GroupKey) !*Group {
        const slot = try self.others.getOrPut(self.allocator, key);
        if (!slot.found_existing) slot.value_ptr.* = .{};
        slot.value_ptr.seen = self.stamp;
        return slot.value_ptr;
    }

    /// Take out what wasn't seen. Ground whose finer or coarser pieces aren't there
    /// for rays yet stays until they are, unless it is to go `at_once`.
    fn sweepOthers(self: *Collector, at_once: bool) void {
        var sure = at_once;
        while (true) {
            var stale: [32]GroupKey = undefined;
            var count: usize = 0;
            var entries = self.others.iterator();
            while (entries.next()) |entry| {
                if (entry.value_ptr.seen == self.stamp) continue;
                stale[count] = entry.key_ptr.*;
                count += 1;
                if (count == stale.len) break;
            }
            if (count == 0) return;
            if (!sure and (self.behind or self.unfinished or self.awaitsOthers())) {
                self.behind = true;
                return;
            }
            sure = true;
            for (stale[0..count]) |key| {
                var removed = self.others.fetchRemove(key).?;
                self.trim(&removed.value, 0);
                removed.value.parts.deinit(self.allocator);
            }
        }
    }

    /// Whether rays can't meet something yet that was seen.
    fn awaitsOthers(self: *const Collector) bool {
        var groups = self.others.valueIterator();
        while (groups.next()) |group| {
            if (group.seen != self.stamp) continue;
            for (group.parts.items) |*part| if (self.scene.isComing(part.id)) return true;
        }
        return false;
    }

    // ─── MeshRenderer ─────────────────────────────────────────────────────────

    fn collectRenderers(self: *Collector, view: View, every: bool, heard: Heard) !void {
        const world = view.world;
        const covered = view.renderer.world_matrices.matrices.items.len;
        if (self.renderers.items.len < covered) {
            const more = covered - self.renderers.items.len;
            try self.looks.ensureUnusedCapacity(self.allocator, more);
            try self.renderers.appendNTimes(self.allocator, .{}, more);
            self.looks.appendNTimesAssumeCapacity(.{}, more);
        }
        if (heard.since == null or every) {
            self.dropGone(world);
            for (world.entitiesWith(components.MeshRenderer)) |entity| try self.check(view, entity, true);
        } else {
            try self.hearWritten(view, heard.since.?);
            try self.hearMoved(view, heard.since.?);
            // The sun moves, and nothing of a lamp was written.
            for (world.entitiesWith(components.NightLight)) |entity| {
                if (self.isIn(entity) and self.lampOf(view, entity) != self.looks.items[entity].lamp) try self.wait(entity);
            }
            const lods = world.entitiesWith(components.Lod);
            for (0..@min(lods.len, steps_a_frame)) |_| {
                self.stepping = (self.stepping + 1) % lods.len;
                try self.check(view, lods[self.stepping], true);
            }
        }
        try self.compareWaiting(view, every);
        if (!self.options.exact) try self.followPoses(view.renderer, view.arena, world, every);
    }

    /// Whose mesh or material was written since: another mesh is there at once,
    /// and the rest is compared as `compareWaiting` comes to it.
    fn hearWritten(self: *Collector, view: View, since: Seen) !void {
        const world = view.world;
        const entities = world.entitiesWith(components.MeshRenderer);
        if (since.assets != self.generation) for (entities) |entity| try self.wait(entity);
        inline for (.{ components.MeshRenderer, components.MaterialComponent, components.Lod, components.NightLight }) |T| {
            var changes = world.changesSince(T, since.world);
            switch (changes) {
                .none => {},
                .all => {
                    self.dropGone(world);
                    for (entities) |entity| try self.hear(view, entity);
                },
                .some => |*written| while (written.next()) |entity| try self.hear(view, entity),
            }
        }
    }

    fn hear(self: *Collector, view: View, entity: Entity) !void {
        try self.check(view, entity, false);
        if (self.isIn(entity)) try self.wait(entity);
    }

    fn hearMoved(self: *Collector, view: View, since: Seen) !void {
        var moves = view.renderer.world_matrices.movedSince(since.matrices);
        switch (moves) {
            .none => {},
            .all => for (view.world.entitiesWith(components.MeshRenderer)) |entity| try self.check(view, entity, false),
            .some => |*moved| while (moved.next()) |entity| if (self.isIn(entity)) try self.check(view, entity, false),
        }
    }

    /// Compare the next of those that wait: all of them with `every`.
    fn compareWaiting(self: *Collector, view: View, every: bool) !void {
        const waiting = self.waiting.items.len - self.reached;
        const due = if (every) waiting else @min(waiting, @max(looks_a_frame, view.world.entitiesWith(components.MeshRenderer).len / 32));
        for (0..due) |_| {
            const entity = self.waiting.items[self.reached];
            self.reached += 1;
            self.looks.items[entity].waits = false;
            try self.check(view, entity, true);
        }
        // Those that are left move up once they are fewer than those that are done.
        const left = self.waiting.items[self.reached..];
        if (left.len > self.reached) return;
        std.mem.copyForwards(Entity, self.waiting.items[0..left.len], left);
        self.waiting.shrinkRetainingCapacity(left.len);
        self.reached = 0;
    }

    fn wait(self: *Collector, entity: Entity) !void {
        const known = &self.looks.items[entity];
        if (known.waits) return;
        try self.waiting.append(self.allocator, entity);
        known.waits = true;
    }

    /// Whether there is something of `entity` in the scene.
    fn isIn(self: *const Collector, entity: Entity) bool {
        return entity < self.looks.items.len and self.looks.items[entity].glance != 0;
    }

    /// Take out what `world` has no `MeshRenderer` for any more.
    fn dropGone(self: *Collector, world: *const World) void {
        for (self.looks.items, 0..) |*known, entity| {
            if (known.glance != 0 and world.getComponent(@intCast(entity), components.MeshRenderer) == null) self.drop(@intCast(entity));
        }
    }

    /// Look at one entity that has or had a `MeshRenderer`. Unless it is asked for
    /// everything about it (`whole`), one with the same mesh and material as before
    /// has only moved.
    fn check(self: *Collector, view: View, entity: Entity, whole: bool) !void {
        self.looked += 1;
        if (entity >= view.renderer.world_matrices.matrices.items.len) return self.drop(entity);
        const component = view.world.getComponent(entity, components.MeshRenderer) orelse return self.drop(entity);
        if (!component.visible) return self.drop(entity);
        const group = &self.renderers.items[entity];
        const known = &self.looks.items[entity];
        const matrix = view.renderer.world_matrices.worldOf(entity);
        const glance = glanceAt(component);
        if (known.glance == glance and !whole) return self.carry(group, matrix);
        known.glance = glance;
        const overrides = view.world.getComponent(entity, components.MaterialComponent) orelse view.renderer.materialFileFor(component.getMaterial());
        const mesh_name = if (view.world.getComponent(entity, components.Lod)) |lod| lod.choose(component.getMesh(), distanceTo(matrix, view.eye)) orelse "" else component.getMesh();
        known.lamp = self.lampOf(view, entity);
        const digest = digestOf(component, overrides, mesh_name, known.lamp, self.generation);
        if (group.digest == digest) return self.carry(group, matrix);
        self.wanted.clearRetainingCapacity();
        const was_posed = known.posed;
        known.posed = false;
        {
            // As it was: `posed` has it still, or not yet.
            errdefer known.posed = was_posed;
            try self.rendererParts(view, entity, component, overrides, mesh_name, known);
            if (known.posed and !was_posed) try self.posed.append(self.allocator, entity);
        }
        if (was_posed and !known.posed) self.stopPosing(entity);
        try self.settle(group, matrix, digest);
        // What it wants isn't built yet: it is asked again.
        if (group.digest == 0) try self.wait(entity);
    }

    /// How far up the lamp on `entity` is, 0 to 1, for the glow of its mesh; 1 when it
    /// is no `NightLight`. For light in steps, so that a slow dusk isn't news in every
    /// frame.
    fn lampOf(self: *const Collector, view: View, entity: Entity) f32 {
        const level = world_lighting.nightLevel(view.renderer, view.world, entity);
        return if (self.options.exact) level else @round(level * lamp_steps) / lamp_steps;
    }

    /// An entity's `MeshRenderer` is gone, or doesn't show.
    fn drop(self: *Collector, entity: Entity) void {
        if (entity >= self.renderers.items.len) return;
        const known = &self.looks.items[entity];
        if (known.posed) self.stopPosing(entity);
        known.* = .{ .waits = known.waits };
        self.trim(&self.renderers.items[entity], 0);
        self.renderers.items[entity].digest = 0;
    }

    fn stopPosing(self: *Collector, entity: Entity) void {
        const index = std.mem.indexOfScalar(Entity, self.posed.items, entity) orelse return;
        _ = self.posed.swapRemove(index);
    }

    /// The parts of one `MeshRenderer`, into `self.wanted`.
    fn rendererParts(
        self: *Collector,
        view: View,
        entity: Entity,
        component: *const components.MeshRenderer,
        overrides: ?*const components.MaterialComponent,
        mesh_name: []const u8,
        known: *Look,
    ) !void {
        const renderer = view.renderer;
        const choice = renderer.materialChoice(component.getMaterial());
        if (Primitive.fromName(mesh_name)) |primitive| {
            const material = renderer.resolveMaterial(choice.material, choice.texture, overrides, choice.filter);
            if (letsLightBy(&material)) return;
            try self.want(try self.primitiveMesh(primitive), math.identity(), dimmed(try self.surfaceOf(&material, component.cast_shadows), known.lamp));
            return;
        }
        if (!asset_path.isAssetRef(mesh_name)) return;
        const ref = asset_path.parseRef(mesh_name);
        const asset = renderer.assets.mesh(ref.path) orelse return;
        const variant: ?u32 = if (component.variant_len > 0) asset.model.findVariant(component.getVariant()) else null;
        const source = std.hash.Wyhash.hash(0x6d6f64656c, ref.path);
        for (asset.model.primitives, 0..) |*primitive, number| {
            if (ref.fragment) |fragment| if (!std.mem.eql(u8, primitive.name, fragment)) continue;
            const wear = primitive.wear(variant);
            const file = asset.materialOf(wear);
            var maps = asset.mapsOf(wear);
            if (choice.texture) |texture| maps.base_color = texture;
            if (choice.material != null) {
                maps.metallic_roughness = null;
                maps.emissive = null;
            }
            const base = if (choice.material) |chosen| world_materials.bakedInto(chosen, file) else if (file) |own| world_materials.materialFromGltf(own) else null;
            const layers: world_materials.SurfaceLayers = if (choice.material == null and file != null) .{ .numbers = file.?.layers, .textures = asset.layerTexturesOf(wear) } else .{};
            var material = renderer.resolveMaterialMaps(base, maps, overrides, .linear, layers);
            if (choice.material == null) if (file) |own| {
                material.double_sided = material.double_sided or own.double_sided;
            };
            if (letsLightBy(&material)) continue;
            const surface = dimmed(try self.surfaceOf(&material, component.cast_shadows), known.lamp);
            if (primitive.skin != null and primitive.skin_vertices != null) {
                if (self.options.exact) {
                    const mesh = try self.skinnedMesh(renderer, view.arena, view.world, entity, asset, primitive, @intCast(number)) orelse continue;
                    try self.want(mesh, math.identity(), surface);
                    continue;
                }
                known.posed = true;
                const limbs = try self.bodyOf(source, @intCast(number), asset, primitive);
                const ball = try self.primitiveMesh(.sphere);
                var all: f32 = 0;
                for (limbs) |limb| all += roundness(limb);
                for (limbs, 0..) |limb, index| {
                    var part = surface;
                    part.whole = all / roundness(limb);
                    part.ball = true;
                    try self.wanted.append(self.allocator, .{ .mesh = ball, .local = limbAtRest(limb), .surface = part, .limb = limbKey(source, asset.load, number, index) });
                }
                continue;
            }
            // The probes meet it at rest: a mouth that opens throws no light of its own.
            if (self.options.exact and primitive.morph != null) if (try self.shapedMesh(renderer, view.arena, view.world, entity, asset, primitive, @intCast(number))) |mesh| {
                try self.want(mesh, primitive.transform, surface);
                continue;
            };
            try self.want(try self.modelMesh(source, asset, primitive, @intCast(number)), primitive.transform, surface);
        }
    }

    /// A material as a ray sees it.
    fn surfaceOf(self: *Collector, material: *const world_materials.ResolvedMaterial, casts: bool) !Surface {
        const params = &material.params;
        const maps = &material.maps;
        var surface: Surface = .{
            // Less than none would take the light out of everything around it, and what the probes keep of that stays.
            .base = .{ @max(finite(params.albedo[0], 0.8), 0), @max(finite(params.albedo[1], 0.8), 0), @max(finite(params.albedo[2], 0.8), 0) },
            .metallic = finite(params.metallic, 0),
            .roughness = finite(params.roughness, 0.5),
            .glow = .{ @max(finite(params.emissive[0], 0), 0), @max(finite(params.emissive[1], 0), 0), @max(finite(params.emissive[2], 0), 0) },
            .uv_scale = params.uv_scale,
            .uv_offset = params.uv_offset,
            .alpha = finite(params.alpha, 1),
            .cutoff = finite(params.alpha_cutoff, 0),
            .two_sided = material.double_sided,
            // A drawing without light throws no shadow either.
            .casts = casts and !params.unlit,
            .unlit = params.unlit,
        };
        const tiles = &self.scene.tiles;
        surface.base_tile = try tiles.tileOf(maps.base_color);
        // A map laid out by the second set of UVs isn't kept: its factor stands alone.
        if (!maps.second_uv.contains(.metallic_roughness)) surface.numbers_tile = try tiles.tileOf(maps.metallic_roughness);
        const glows = surface.glow[0] + surface.glow[1] + surface.glow[2] > 0;
        if (glows and !maps.second_uv.contains(.emissive)) surface.glow_tile = try tiles.tileOf(maps.emissive);
        if (self.options.exact and maps.normal != null and params.normal_scale != 0 and !maps.second_uv.contains(.normal)) {
            surface.normal_tile = try tiles.tileOf(maps.normal);
            surface.normal_scale = finite(params.normal_scale, 1);
        }
        return surface;
    }

    // ─── Meshes ───────────────────────────────────────────────────────────────

    fn primitiveMesh(self: *Collector, primitive: Primitive) !*trace_scene.Mesh {
        const key: trace_scene.MeshKey = .{ .source = 0x7072696d, .part = @backingInt(primitive), .version = @intFromBool(self.options.exact) };
        if (self.scene.findMesh(key)) |mesh| return mesh;
        const allocator = self.allocator;
        const fine = self.options.exact;
        var mesh = try switch (primitive) {
            .cube => cube_mesh.cube(allocator),
            .sphere => if (fine) sphere_mesh.sphere(allocator, 0.5, 32, 20) else sphere_mesh.sphere(allocator, 0.5, 14, 9),
            .plane => plane_mesh.plane(allocator, world_renderer.plane_size),
            .cylinder => cylinder_mesh.cylinder(allocator, 0.5, 1.0, if (fine) 32 else 14),
            .cone => cone_mesh.cone(allocator, 0.5, 1.0, if (fine) 32 else 14),
            .torus => if (fine) torus_mesh.torus(allocator, 0.5, 0.15, 32, 16) else torus_mesh.torus(allocator, 0.5, 0.15, 16, 8),
        };
        const triangles = made: {
            errdefer mesh.deinit();
            break :made try taken(allocator, &mesh);
        };
        return self.scene.addMesh(key, triangles);
    }

    /// A mesh of the scene from a copy of these triangles, which is the scene's from
    /// `addMesh` on, even when that has no memory for the mesh.
    fn copied(self: *Collector, key: trace_scene.MeshKey, vertices: []const Vertex, indices: []const u32) !*trace_scene.Mesh {
        const triangles: trace_scene.Triangles = copy: {
            const own = try self.allocator.dupe(Vertex, vertices);
            errdefer self.allocator.free(own);
            break :copy .{ .vertices = own, .indices = try self.allocator.dupe(u32, indices) };
        };
        return self.scene.addMesh(key, triangles);
    }

    /// One primitive of a model, or the coarsest of its detail levels that
    /// still has its shape.
    fn modelMesh(self: *Collector, source: u64, asset: *const asset_cache.MeshAsset, primitive: *const gltf.Primitive, number: u32) !*trace_scene.Mesh {
        const key: trace_scene.MeshKey = .{ .source = source, .part = number, .version = asset.load };
        if (self.scene.findMesh(key)) |mesh| return mesh;
        var indices = primitive.mesh.indices;
        if (!self.options.exact and indices.len / 3 > plain_triangles) {
            const size = reachOf(primitive.mesh.vertices);
            for (primitive.levels) |level| {
                if (level.err > size * level_error or level.indices.len == 0) break;
                indices = level.indices;
            }
        }
        return self.copied(key, primitive.mesh.vertices, indices);
    }

    /// A character's skin where its pose puts it, in the entity's own space.
    fn skinnedMesh(
        self: *Collector,
        renderer: *WorldRenderer,
        arena: Allocator,
        world: *const World,
        entity: Entity,
        asset: *const asset_cache.MeshAsset,
        primitive: *const gltf.Primitive,
        number: u32,
    ) !?*trace_scene.Mesh {
        const allocator = self.allocator;
        const vertices = try allocator.dupe(Vertex, primitive.mesh.vertices);
        var owned = true;
        errdefer if (owned) allocator.free(vertices);
        var plan = planOf(renderer, arena, world, entity, &asset.model, renderer.world_matrices.worldOf(entity));
        const weights = try wornOf(arena, world, entity, asset, primitive, if (plan) |*whole| whole else null);
        if (weights.len > 0) animation.morph.apply(primitive.mesh.vertices, &primitive.morph.?, weights, vertices);
        if (try jointsOf(renderer, arena, world, entity, &asset.model, primitive.skin.?, if (plan) |*whole| whole else null)) |joints| {
            for (vertices, primitive.skin_vertices.?) |*vertex, *skin| pose(vertex, skin, joints);
        }
        const indices = try allocator.dupe(u32, primitive.mesh.indices);
        owned = false;
        return try self.scene.addMesh(self.movedKey(entity, number), .{ .vertices = vertices, .indices = indices });
    }

    /// Of a mesh that is one entity's own, one a picture: another picture is another scene.
    fn movedKey(self: *const Collector, entity: Entity, number: u32) trace_scene.MeshKey {
        return .{ .source = std.hash.Wyhash.hash(0x736b696e, std.mem.asBytes(&entity)), .part = number, .version = @truncate(self.stamp) };
    }

    /// A part without a skin as the shapes it wears move it; null when none does.
    fn shapedMesh(
        self: *Collector,
        renderer: *WorldRenderer,
        arena: Allocator,
        world: *const World,
        entity: Entity,
        asset: *const asset_cache.MeshAsset,
        primitive: *const gltf.Primitive,
        number: u32,
    ) !?*trace_scene.Mesh {
        var plan = planOf(renderer, arena, world, entity, &asset.model, renderer.world_matrices.worldOf(entity));
        const weights = try wornOf(arena, world, entity, asset, primitive, if (plan) |*whole| whole else null);
        if (weights.len == 0) return null;
        const triangles: trace_scene.Triangles = moved: {
            const vertices = try self.allocator.alloc(Vertex, primitive.mesh.vertices.len);
            errdefer self.allocator.free(vertices);
            animation.morph.apply(primitive.mesh.vertices, &primitive.morph.?, weights, vertices);
            break :moved .{ .vertices = vertices, .indices = try self.allocator.dupe(u32, primitive.mesh.indices) };
        };
        return try self.scene.addMesh(self.movedKey(entity, number), triangles);
    }

    // ─── Characters ───────────────────────────────────────────────────────────

    /// Rounded boxes around what each joint of a skin moves, small ones joined
    /// to the nearest large one.
    fn bodyOf(self: *Collector, source: u64, number: u32, asset: *const asset_cache.MeshAsset, primitive: *const gltf.Primitive) ![]const Limb {
        const key: BodyKey = .{ .model = source, .primitive = number };
        const known = self.bodies.getPtr(key);
        if (known) |body| if (body.load == asset.load) return body.limbs;
        const joints = asset.model.skins[primitive.skin.?].joints.len;
        const limbs = try limbsOf(self.allocator, primitive.mesh.vertices, primitive.skin_vertices.?, joints);
        errdefer self.allocator.free(limbs);
        if (known) |body| {
            self.allocator.free(body.limbs);
            body.* = .{ .load = asset.load, .limbs = limbs };
        } else try self.bodies.put(self.allocator, key, .{ .load = asset.load, .limbs = limbs });
        return limbs;
    }

    /// Move the characters into the pose they are drawn in, a few a frame.
    fn followPoses(self: *Collector, renderer: *WorldRenderer, arena: Allocator, world: *const World, every: bool) !void {
        const count = self.posed.items.len;
        if (count == 0) return;
        const due = if (every) count else @min(count, poses_a_frame);
        for (0..due) |step| {
            const entity = self.posed.items[(self.pose_cursor + step) % count];
            try self.followPose(renderer, arena, world, entity);
        }
        self.pose_cursor = (self.pose_cursor + due) % count;
        // Who was only put there doesn't wait for their turn, or they would go from how they rest into their pose, a way nobody went. Of a
        // wave that comes at once that is everybody, in this one picture.
        for (self.posed.items) |entity| if (self.renderers.items[entity].rests) try self.followPose(renderer, arena, world, entity);
    }

    fn followPose(self: *Collector, renderer: *WorldRenderer, arena: Allocator, world: *const World, entity: Entity) !void {
        const component = world.getComponent(entity, components.MeshRenderer) orelse return;
        const ref = asset_path.parseRef(component.getMesh());
        const asset = renderer.assets.mesh(ref.path) orelse return;
        const group = &self.renderers.items[entity];
        const source = std.hash.Wyhash.hash(0x6d6f64656c, ref.path);
        var plan = planOf(renderer, arena, world, entity, &asset.model, group.matrix);
        // The parts are in the order `rendererParts` wanted them: a skinned
        // primitive's limbs are the ones that wear the ball.
        const ball = try self.primitiveMesh(.sphere);
        var next: usize = 0;
        for (asset.model.primitives, 0..) |*primitive, number| {
            if (ref.fragment) |fragment| if (!std.mem.eql(u8, primitive.name, fragment)) continue;
            const skin = primitive.skin orelse continue;
            if (primitive.skin_vertices == null) continue;
            const limbs = try self.bodyOf(source, @intCast(number), asset, primitive);
            while (next < group.parts.items.len and group.parts.items[next].mesh != ball) next += 1;
            // Light goes by a glass visor, and none of its limbs is there.
            if (next >= group.parts.items.len or group.parts.items[next].limb != limbKey(source, asset.load, number, 0)) continue;
            if (next + limbs.len > group.parts.items.len) return;
            const joints = try jointsOf(renderer, arena, world, entity, &asset.model, skin, if (plan) |*whole| whole else null);
            for (limbs, group.parts.items[next..][0..limbs.len]) |limb, *part| {
                part.local = if (joints) |matrices| math.mul(limbAtRest(limb), matrices[limb.joint]) else limbAtRest(limb);
                self.scene.move(part.id, math.mul(part.local, group.matrix));
            }
            next += limbs.len;
        }
        group.rests = false;
    }

    // ─── Ground, water and cloth ──────────────────────────────────────────────

    fn collectTerrains(self: *Collector, renderer: *WorldRenderer, world: *const World, eye: [3]f32, every: bool) !void {
        for (world.entitiesWith(components.Terrain)) |entity| {
            const terrain = world.getComponent(entity, components.Terrain) orelse continue;
            const matrix = renderer.world_matrices.worldOf(entity);
            const overrides = world.getComponent(entity, components.MaterialComponent) orelse renderer.materialFileFor(terrain.getMaterial());
            if (terrain.getHeightmap().len > 0) {
                try self.collectHeights(renderer, world, entity, terrain, overrides, matrix, eye, every);
                continue;
            }
            const group = try self.other(.{ .kind = .terrain, .entity = entity });
            const digest = std.hash.Wyhash.hash(digestOfMaterial(overrides, self.generation), std.mem.asBytes(terrain));
            if (group.digest == digest) {
                try self.carry(group, matrix);
                continue;
            }
            const choice = renderer.materialChoice(terrain.getMaterial());
            const material = renderer.resolveMaterial(choice.material, choice.texture, overrides, choice.filter);
            self.wanted.clearRetainingCapacity();
            if (!letsLightBy(&material)) try self.want(try self.noiseMesh(terrain), math.identity(), try self.surfaceOf(&material, terrain.cast_shadows));
            try self.settle(group, matrix, digest);
        }
    }

    fn noiseMesh(self: *Collector, terrain: *const components.Terrain) !*trace_scene.Mesh {
        const Numbers = extern struct { size: f32, resolution: u32, height: f32, frequency: f32, octaves: u32, seed: i32, spare: [6]u32 = @splat(0) };
        const Maker = struct {
            fn make(allocator: Allocator, numbers: *const [12]u32) Allocator.Error!trace_scene.Triangles {
                const own: *const Numbers = @ptrCast(numbers);
                var mesh = procgen_terrain.generateTerrain(allocator, .{
                    .size = own.size,
                    .resolution = own.resolution,
                    .height_scale = own.height * 0.5,
                    .frequency = own.frequency,
                    .octaves = own.octaves,
                    .seed = own.seed,
                }) catch return error.OutOfMemory;
                errdefer mesh.deinit();
                return taken(allocator, &mesh);
            }
        };
        const numbers: Numbers = .{
            .size = terrain.size,
            .resolution = std.math.clamp(terrain.resolution, 2, 256),
            .height = terrain.height,
            .frequency = terrain.frequency,
            .octaves = std.math.clamp(terrain.octaves, 1, 8),
            .seed = terrain.seed,
        };
        const key: trace_scene.MeshKey = .{ .source = std.hash.Wyhash.hash(0x6e6f697365, std.mem.asBytes(&numbers)) };
        if (self.scene.findMesh(key)) |mesh| return mesh;
        return self.scene.addRecipe(key, .{ .numbers = @as(*const [12]u32, @ptrCast(&numbers)).*, .make = Maker.make });
    }

    /// A height map in tiles, wider ones farther from `eye`.
    fn collectHeights(
        self: *Collector,
        renderer: *WorldRenderer,
        world: *const World,
        entity: Entity,
        terrain: *const components.Terrain,
        overrides: ?*const components.MaterialComponent,
        matrix: Mat,
        eye: [3]f32,
        every: bool,
    ) !void {
        var ground = self.heightGroundOf(renderer, world, entity, terrain, overrides, matrix, eye, every) orelse return;
        // Where a volume is its ground, the map is none.
        var held: [opening_mod.most_openings]opening_mod.Opening = undefined;
        if (renderer.chunk_source) |registry| ground.openings = registry.openingsOf(entity, .drawn, &held);
        var level: u32 = 0;
        while (ground_quads << @intCast(level) < ground.map.quads()) level += 1;
        try ground.cover(level, 0, 0);
    }

    /// The landscape a volume is set into, or null.
    fn landUnder(self: *Collector, renderer: *WorldRenderer, world: *const World, entity: Entity, eye: [3]f32, every: bool) ?HeightGround {
        if (!world.isAlive(entity)) return null;
        const terrain = world.getComponent(entity, components.Terrain) orelse return null;
        const overrides = world.getComponent(entity, components.MaterialComponent) orelse renderer.materialFileFor(terrain.getMaterial());
        return self.heightGroundOf(renderer, world, entity, terrain, overrides, renderer.world_matrices.worldOf(entity), eye, every);
    }

    /// What the ground of a height map is made of, or null where rays don't meet it.
    fn heightGroundOf(
        self: *Collector,
        renderer: *WorldRenderer,
        world: *const World,
        entity: Entity,
        terrain: *const components.Terrain,
        overrides: ?*const components.MaterialComponent,
        matrix: Mat,
        eye: [3]f32,
        every: bool,
    ) ?HeightGround {
        const handle = world.getComponent(entity, height_map.Handle) orelse return null;
        const inverse = zm.inverse(matrix);
        const local: [4]f32 = zm.mul(math.vec4(eye[0], eye[1], eye[2], 1), inverse);
        if (!std.math.isFinite(local[0] + local[1] + local[2])) return null;
        const choice = renderer.materialChoice(terrain.getMaterial());
        const own = renderer.resolveMaterial(choice.material, choice.texture, overrides, choice.filter);
        if (letsLightBy(&own)) return null;
        const set = world.getComponent(entity, components.TerrainMaterials);
        const masks = world.getComponent(entity, ground_rules.Masks);
        var hasher: std.hash.Wyhash = .init(digestOfMaterial(overrides, self.generation));
        hasher.update(std.mem.asBytes(terrain));
        hasher.update(std.mem.asBytes(&handle.id));
        if (set) |rows| hasher.update(std.mem.asBytes(rows));
        if (masks) |held| hasher.update(std.mem.asBytes(&held.id));
        return .{
            .collector = self,
            .renderer = renderer,
            .entity = entity,
            .map = handle.map,
            .scale = .of(terrain.size, terrain.height),
            .matrix = matrix,
            .eye = .{ local[0], local[1], local[2] },
            .rows = if (set) |rows| rows.rows() else &.{},
            .masks = masks,
            .own = own,
            .casts = terrain.cast_shadows,
            .digest = hasher.final() | 1,
            .every = every,
        };
    }

    fn collectChunks(self: *Collector, renderer: *WorldRenderer, world: *const World, eye: [3]f32, every: bool) !void {
        const registry = renderer.chunk_source orelse return;
        var instances = registry.iterator();
        while (instances.next()) |entry| {
            const instance = entry.*;
            const entity = instance.entity;
            if (!world.isAlive(entity)) continue;
            const matrix = renderer.world_matrices.worldOf(entity);
            const local: [4]f32 = zm.mul(math.vec4(eye[0], eye[1], eye[2], 1), zm.inverse(matrix));
            // One set into a landscape is its ground.
            var land = if (instance.window != null) self.landUnder(renderer, world, instance.terrain, eye, every) else null;
            for (instance.world.visibleChunks()) |chunk_key| {
                const chunk = instance.world.chunkAt(chunk_key) orelse continue;
                // As it is drawn: joined to those beside it, and in a game of 1.0.0 it may
                // be the ground before it that one sees there.
                const from = instance.groundAt(chunk_key);
                const standing = if (from == instance) chunk else from.world.chunkAt(chunk_key) orelse chunk;
                const mesh = standing.drawn() orelse continue;
                const apart = distanceToBox(.{ local[0], local[1], local[2] }, mesh.min, mesh.max);
                if (!(apart < chunk_reach) and !self.options.exact) continue;
                // Ground made anew counts its versions from the start.
                const place = std.hash.Wyhash.hash(from.serial, std.mem.asBytes(&[2]u64{ entity, chunk_key.pack() }));
                const group = try self.other(.{ .kind = .chunk, .entity = entity, .part = chunk_key.pack() });
                const digest = std.hash.Wyhash.hash(self.generation, std.mem.asBytes(&[4]u64{ from.serial, standing.drawnVersion(), chunk.version, if (land) |*under| under.digest else 0 })) | 1;
                if (group.digest == digest) {
                    try self.carry(group, matrix);
                } else {
                    if (!every and self.pieces >= pieces_a_frame) {
                        self.behind = true;
                        continue;
                    }
                    self.pieces += 1;
                    self.wanted.clearRetainingCapacity();
                    for (mesh.parts, 0..) |part, number| {
                        const view = mesh.partView(part);
                        if (part.material == terrain_window.map_biome) if (land) |*under| {
                            try under.wantUntouched(instance.window.?, &view, .{ .source = place, .part = @intCast(number), .version = standing.drawnVersion() });
                            continue;
                        };
                        const material = named(renderer, instance.materialFor(part.material));
                        if (letsLightBy(&material)) continue;
                        const key: trace_scene.MeshKey = .{ .source = place, .part = @intCast(number), .version = standing.drawnVersion() };
                        const traced = self.scene.findMesh(key) orelse try self.copied(key, view.vertices, view.indices);
                        try self.want(traced, math.identity(), try self.surfaceOf(&material, instance.cast_shadows));
                    }
                    try self.settle(group, matrix, digest);
                }
                if (chunk.scatter.len > 0 and (apart < scatter_reach or self.options.exact)) {
                    const grown = try self.other(.{ .kind = .scatter, .entity = entity, .part = chunk_key.pack() });
                    if (grown.digest == digest) {
                        try self.carry(grown, matrix);
                        continue;
                    }
                    self.wanted.clearRetainingCapacity();
                    for (chunk.scatter) |placed| {
                        const rule = &instance.graph.scatter[placed.rule];
                        try self.wantPlaced(renderer, rule.meshName(), rule.materialName(), world_renderer.placedMatrix(placed.axis_x, placed.axis_y, placed.axis_z, placed.position), instance.cast_shadows);
                    }
                    try self.settle(grown, matrix, digest);
                }
            }
            const structures = if (instance.world.structures) |*placed| placed else continue;
            const tileset = instance.world.tileset orelse continue;
            const group = try self.other(.{ .kind = .scatter, .entity = entity, .part = std.math.maxInt(u64) });
            const digest = std.hash.Wyhash.hash(self.generation, std.mem.asBytes(&[3]u64{ instance.serial, structures.pieces.len, @intFromPtr(structures.pieces.ptr) })) | 1;
            if (group.digest == digest) {
                try self.carry(group, matrix);
                continue;
            }
            self.wanted.clearRetainingCapacity();
            for (structures.pieces) |piece| {
                const own = &tileset.tiles[piece.tile].pieces[piece.piece];
                try self.wantPlaced(renderer, own.meshName(), own.materialName(), world_renderer.placedMatrix(piece.axis_x, piece.axis_y, piece.axis_z, piece.position), instance.cast_shadows);
            }
            try self.settle(group, matrix, digest);
        }
    }

    fn wantPlaced(self: *Collector, renderer: *WorldRenderer, mesh_name: []const u8, material_name: []const u8, local: Mat, casts: bool) !void {
        const primitive = Primitive.fromName(mesh_name) orelse return;
        const material = named(renderer, material_name);
        if (letsLightBy(&material)) return;
        try self.want(try self.primitiveMesh(primitive), local, try self.surfaceOf(&material, casts));
    }

    /// Water nobody sees through is a floor of its colour; its waves are left out. Light goes
    /// by one that is blended or seen into, as by glass: as a lid it would be dark in the pool,
    /// and right on the lid half of the light would be what is on its other side.
    fn collectWaters(self: *Collector, renderer: *WorldRenderer, world: *const World) !void {
        for (world.entitiesWith(components.Water)) |entity| {
            const water = world.getComponent(entity, components.Water) orelse continue;
            if (water.color[3] < 1 or water.isDeep()) continue;
            const group = try self.other(.{ .kind = .water, .entity = entity });
            const digest = std.hash.Wyhash.hash(0x7761746572, std.mem.asBytes(water)) | 1;
            const matrix = renderer.world_matrices.worldOf(entity);
            if (group.digest == digest) {
                try self.carry(group, matrix);
                continue;
            }
            self.wanted.clearRetainingCapacity();
            const across = zm.scaling(water.size[0] / world_renderer.plane_size, 1, water.size[1] / world_renderer.plane_size);
            try self.want(try self.primitiveMesh(.plane), across, .{
                .base = .{ @max(finite(water.color[0], 0), 0), @max(finite(water.color[1], 0), 0), @max(finite(water.color[2], 0), 0) },
                .roughness = finite(water.roughness, 0.1),
            });
            try self.settle(group, matrix, digest);
        }
    }

    fn collectCloths(self: *Collector, renderer: *WorldRenderer, world: *const World) !void {
        for (world.entitiesWith(cloth_mod.Handle)) |entity| {
            const cloth = world.getComponent(entity, components.Cloth) orelse continue;
            if (!cloth.enabled) continue;
            const handle = world.getComponent(entity, cloth_mod.Handle) orelse continue;
            const sim = &handle.instance.sim;
            if (sim.render_vertices.len < 3 or sim.topology.indices.len < 3) continue;
            const overrides = world.getComponent(entity, components.MaterialComponent) orelse renderer.materialFileFor(cloth.getMaterial());
            const choice = renderer.materialChoice(cloth.getMaterial());
            var material = renderer.resolveMaterial(choice.material, choice.texture, overrides, choice.filter);
            if (cloth.double_sided) material.double_sided = true;
            if (letsLightBy(&material)) continue;
            const group = try self.other(.{ .kind = .cloth, .entity = entity });
            const key: trace_scene.MeshKey = .{ .source = std.hash.Wyhash.hash(0x636c6f7468, std.mem.asBytes(&entity)), .version = @truncate(self.stamp) };
            const mesh = try self.copied(key, sim.render_vertices, sim.topology.indices);
            self.wanted.clearRetainingCapacity();
            try self.want(mesh, math.identity(), try self.surfaceOf(&material, cloth.cast_shadows));
            try self.settle(group, math.identity(), self.stamp);
        }
    }
};

/// One height map being covered with tiles.
const HeightGround = struct {
    collector: *Collector,
    renderer: *WorldRenderer,
    entity: Entity,
    map: *const height_map.HeightMap,
    scale: height_map.Scale,
    matrix: Mat,
    /// In the terrain's own space.
    eye: [3]f32,
    rows: []const components.terrain_materials_mod.GroundMaterial,
    masks: ?*const ground_rules.Masks,
    own: world_materials.ResolvedMaterial,
    casts: bool,
    digest: u64,
    every: bool,
    /// Its squares that are a volume's ground (`procgen/terrain_window.zig`).
    openings: []const opening_mod.Opening = &.{},

    /// Cover a tile, or its four quarters when the eye is near enough to it.
    fn cover(self: *HeightGround, level: u32, column: u32, row: u32) !void {
        const span = ground_quads << @intCast(level);
        if (column * span >= self.map.quads() or row * span >= self.map.quads()) return;
        const step = self.scale.step(self.map);
        const side = @as(f32, @floatFromInt(span)) * step;
        const spacing = @as(f32, @floatFromInt(@as(u32, 1) << @intCast(level))) * step;
        const exact = self.collector.options.exact;
        if (level > 0 and (exact or spacing > ground_step)) {
            const half = self.scale.size * 0.5;
            const low = [3]f32{ @as(f32, @floatFromInt(column)) * side - half, 0, @as(f32, @floatFromInt(row)) * side - half };
            const apart = distanceToBox(self.eye, low, .{ low[0] + side, self.scale.height, low[2] + side });
            if (apart < side * @as(f32, if (exact) 3 else 1)) {
                for (0..4) |quarter| try self.cover(level - 1, column * 2 + @as(u32, @intCast(quarter % 2)), row * 2 + @as(u32, @intCast(quarter / 2)));
                return;
            }
        }
        try self.tile(level, column, row);
    }

    fn tile(self: *HeightGround, level: u32, column: u32, row: u32) !void {
        const collector = self.collector;
        const number = @as(u64, level) << 48 | @as(u64, column) << 24 | row;
        const group = try collector.other(.{ .kind = .ground, .entity = self.entity, .part = number });
        const digest = self.digestOf(level, column, row);
        if (group.digest == digest) {
            try collector.carry(group, self.matrix);
            return;
        }
        if (!self.every and collector.pieces >= pieces_a_frame) {
            collector.behind = true;
            return;
        }
        collector.pieces += 1;
        collector.wanted.clearRetainingCapacity();
        const place = std.hash.Wyhash.hash(digest, std.mem.asBytes(&number));
        // Each material's triangles are a mesh of their own.
        for (0..1 + self.rows.len) |layer| {
            const key: trace_scene.MeshKey = .{ .source = place, .part = @intCast(layer) };
            const mesh = collector.scene.findMesh(key) orelse try collector.scene.addMesh(key, try self.triangles(level, column, row, layer));
            try collector.want(mesh, math.identity(), try self.surfaceOf(layer));
        }
        try collector.settle(group, self.matrix, digest);
    }

    /// What a tile is made of, and what of it isn't the map's ground.
    fn digestOf(self: *const HeightGround, level: u32, column: u32, row: u32) u64 {
        const wide = ground_quads << @intCast(level);
        var digest = self.digest;
        for (self.openings) |opening| {
            if (!opening.meets(column * wide, row * wide, wide)) continue;
            digest = std.hash.Wyhash.hash(digest, std.mem.asBytes(&[3]u32{ opening.column, opening.row, opening.quads })) | 1;
        }
        return digest;
    }

    /// The ground of a chunk that nobody dug is the map's still, and has its materials.
    fn wantUntouched(self: *HeightGround, window: *const terrain_window.Window, part: *const chunk_mesher.PartView, key: trace_scene.MeshKey) !void {
        const collector = self.collector;
        for (0..1 + self.rows.len) |layer| {
            const own: trace_scene.MeshKey = .{
                .source = std.hash.Wyhash.hash(key.source, std.mem.asBytes(&self.digest)),
                .part = @intCast(key.part * (1 + ground_rules.max_materials) + layer),
                .version = key.version,
            };
            const mesh = collector.scene.findMesh(own) orelse try collector.scene.addMesh(own, try self.untouched(window, part, layer));
            try collector.want(mesh, math.identity(), try self.surfaceOf(layer));
        }
    }

    /// Its triangles on which `layer` lies thickest, their pictures laid out as a tile's.
    fn untouched(self: *HeightGround, window: *const terrain_window.Window, part: *const chunk_mesher.PartView, layer: usize) !trace_scene.Triangles {
        const allocator = self.collector.allocator;
        const vertices = try allocator.dupe(Vertex, part.vertices);
        errdefer allocator.free(vertices);
        for (vertices) |*vertex| {
            const at = window.uvOf(vertex.px, vertex.pz);
            vertex.u = (at[0] - 0.5) * self.scale.size;
            vertex.v = (at[1] - 0.5) * self.scale.size;
        }
        var indices: std.ArrayList(u32) = .empty;
        errdefer indices.deinit(allocator);
        for (0..part.indices.len / 3) |triangle| {
            const corners = part.indices[triangle * 3 ..][0..3].*;
            if (self.rows.len > 0) {
                // In the map's own metres.
                var middle = middleOf(vertices, corners);
                middle[1] = (middle[1] - window.lift) / window.unit * self.scale.unit();
                if (self.thickest(middle) != layer) continue;
            }
            try indices.appendSlice(allocator, &corners);
        }
        return .{ .vertices = vertices, .indices = try indices.toOwnedSlice(allocator) };
    }

    /// The material of a layer, its pictures laid out in the ground's metres.
    fn surfaceOf(self: *HeightGround, layer: usize) !Surface {
        if (layer == 0) {
            var surface = try self.collector.surfaceOf(&self.own, self.casts);
            const across = 1 / @max(self.scale.size, 1.0e-3);
            for (&surface.uv_offset, &surface.uv_scale) |*offset, *repeat| {
                offset.* += repeat.* * 0.5;
                repeat.* *= across;
            }
            return surface;
        }
        const row = &self.rows[layer - 1];
        const material = named(self.renderer, if (row.getMaterial().len > 0) row.getMaterial() else "white");
        var surface = try self.collector.surfaceOf(&material, self.casts);
        const repeats = 1 / (if (row.tile > 0.01 and std.math.isFinite(row.tile)) row.tile else 4);
        surface.uv_scale = .{ repeats, repeats };
        surface.uv_offset = .{ 0, 0 };
        return surface;
    }

    /// The triangles of a tile on which `layer` lies thickest.
    fn triangles(self: *HeightGround, level: u32, column: u32, row: u32, layer: usize) !trace_scene.Triangles {
        const allocator = self.collector.allocator;
        const side = ground_quads + 1;
        const vertices = try allocator.alloc(Vertex, side * side);
        errdefer allocator.free(vertices);
        const step = self.scale.step(self.map);
        const half = self.scale.size * 0.5;
        const last = self.map.quads();
        const stride = @as(u32, 1) << @intCast(level);
        for (vertices, 0..) |*vertex, index| {
            const across = @min((column * ground_quads + @as(u32, @intCast(index % side))) * stride, last);
            const down = @min((row * ground_quads + @as(u32, @intCast(index / side))) * stride, last);
            const x = @as(f32, @floatFromInt(across)) * step - half;
            const z = @as(f32, @floatFromInt(down)) * step - half;
            const normal = self.map.normalAt(self.scale, std.math.clamp(x, -half, half), std.math.clamp(z, -half, half)) orelse [3]f32{ 0, 1, 0 };
            vertex.* = .{
                .px = x,
                .py = @as(f32, @floatFromInt(self.map.at(across, down))) * self.scale.unit(),
                .pz = z,
                .nx = normal[0],
                .ny = normal[1],
                .nz = normal[2],
                .u = x,
                .v = z,
            };
        }
        var indices: std.ArrayList(u32) = .empty;
        errdefer indices.deinit(allocator);
        for (0..ground_quads * ground_quads) |quad| {
            const near: u32 = @intCast(quad / ground_quads * side + quad % ground_quads);
            const open = for (self.openings) |opening| {
                if (opening.takesQuad(level, column * ground_quads + @as(u32, @intCast(quad % ground_quads)), row * ground_quads + @as(u32, @intCast(quad / ground_quads)))) break true;
            } else false;
            if (open) continue;
            // Split as `HeightMap.heightAt` splits it, from the near corner to the far one.
            for ([2][3]u32{ .{ near, near + side, near + side + 1 }, .{ near, near + side + 1, near + 1 } }) |corners| {
                if (self.rows.len > 0 and self.thickest(middleOf(vertices, corners)) != layer) continue;
                try indices.appendSlice(allocator, &corners);
            }
        }
        return .{ .vertices = vertices, .indices = try indices.toOwnedSlice(allocator) };
    }

    /// The middle of a triangle, where it is on the map and how high it is.
    fn middleOf(vertices: []const Vertex, corners: [3]u32) [3]f32 {
        var at = [3]f32{ 0, 0, 0 };
        for (corners) |corner| {
            const vertex = &vertices[corner];
            for (&at, [3]f32{ vertex.u, vertex.py, vertex.v }) |*sum, value| sum.* += value / 3;
        }
        return at;
    }

    fn thickest(self: *const HeightGround, at: [3]f32) usize {
        const half = self.scale.size * 0.5;
        const normal = self.map.normalAt(self.scale, std.math.clamp(at[0], -half, half), std.math.clamp(at[2], -half, half)) orelse [3]f32{ 0, 1, 0 };
        const masks: []const ?*const ground_rules.Mask = if (self.masks) |held| &held.materials else &(@as([ground_rules.max_materials]?*const ground_rules.Mask, @splat(null)));
        const shares = ground_rules.shares(self.rows, masks, .{
            .slope = ground_rules.slopeOf(normal[1]),
            .height = at[1],
            .x = at[0],
            .z = at[2],
            .u = at[0] / self.scale.size + 0.5,
            .v = at[2] / self.scale.size + 0.5,
        });
        return std.mem.indexOfMax(f32, shares[0 .. 1 + self.rows.len]);
    }
};

// ─── Helpers ──────────────────────────────────────────────────────────────────

/// The material a name alone gives.
fn named(renderer: *WorldRenderer, name: []const u8) world_materials.ResolvedMaterial {
    const choice = renderer.materialChoice(name);
    return renderer.resolveMaterial(choice.material, choice.texture, renderer.materialFileFor(name), choice.filter);
}

/// What `entity` plays as this frame draws it at `matrix` (`collectInstances` works out
/// the same): its clips and layers, the bones turned by hand over those, then the limbs
/// the tick bent, and over all of it what the physics made of a body that falls.
fn planOf(renderer: *WorldRenderer, arena: Allocator, world: *const World, entity: Entity, model: *const gltf.Model, matrix: Mat) ?animation.Plan {
    var shown: components.Animator = undefined;
    const state: ?*const components.Animator = presented: {
        const live = world.getComponent(entity, components.Animator) orelse break :presented null;
        if (renderer.presentation) |view| if (view.animator(entity, live)) |blended| {
            shown = blended;
            break :presented &shown;
        };
        break :presented live;
    };
    const recipe: ?animation.Recipe = if (state) |animator| animation.motion.recipeFor(model, animator, world.getComponent(entity, components.BlendTree)) else null;
    var plan: ?animation.Plan = if (world.getComponent(entity, components.AnimationLayers) != null)
        renderer.planFor(arena, world, entity, model, recipe, state)
    else if (recipe) |base| .{ .base = base } else null;
    if (animation.bone_turns.storeOf(world) != null) {
        const lag: f32 = if (renderer.presentation) |view| view.lag() else 0;
        const bones = animation.bone_turns.of(arena, world, entity, model, lag);
        if (bones.len > 0) {
            if (plan == null) plan = .{ .base = .{} };
            plan.?.bones = bones;
        }
    }
    if (animation.layers.limbStoreOf(world) != null) if (animation.layers.limbsOf(world, entity)) |solve| {
        if (plan == null) plan = .{ .base = .{} };
        plan.?.limbs = solve;
        plan.?.ranges = animation.layers.rangesOf(world, entity, solve);
    };
    if (animation.body_pose.storeOf(world) != null) if (renderer.bodyFor(arena, world, entity, matrix)) |body| {
        if (plan == null) plan = .{ .base = .{} };
        plan.?.body = body;
    };
    return plan;
}

/// How much a part wears of each of its shapes, as it is drawn (`world_shapes.wornBy`); empty when
/// nothing moves it. The rays never read the vertices a frame draws: the graphics card may have moved
/// those (`morph_pass.zig`).
fn wornOf(arena: Allocator, world: *const World, entity: Entity, asset: *const asset_cache.MeshAsset, primitive: *const gltf.Primitive, plan: ?*const animation.Plan) ![]const f32 {
    if (primitive.morph == null) return &.{};
    const stores = world_instances.Stores.of(world);
    const worn = try world_shapes.wornBy(arena, world, &stores, entity, asset, plan);
    return animation.morph.weightsUnder(arena, &asset.model, if (plan) |whole| &whole.base else null, if (plan) |whole| whole.layers else &.{}, primitive, worn);
}

/// Where each joint of `skin` takes what rests, or null at rest.
fn jointsOf(renderer: *const WorldRenderer, arena: Allocator, world: *const World, entity: Entity, model: *const gltf.Model, skin: u32, plan: ?*const animation.Plan) !?[]const Mat {
    _ = renderer;
    const whole = plan orelse return null;
    if (skin >= model.skins.len or model.skins[skin].joints.len == 0) return null;
    const feet: ?*const animation.foot_ik.Targets = if (world.getComponent(entity, animation.foot_ik.Targets)) |targets| (if (targets.any() and targets.weight > 0) targets else null) else null;
    return animation.motion.evaluateSkinLayered(arena, model, whole, &model.skins[skin], feet) catch null;
}

fn pose(vertex: *Vertex, skin: *const gltf.SkinVertex, joints: []const Mat) void {
    var position: [3]f32 = @splat(0);
    var normal: [3]f32 = @splat(0);
    for (skin.joints, skin.weights) |joint, weight| {
        if (weight == 0 or joint >= joints.len) continue;
        const matrix = &joints[joint];
        for (&position, &normal, 0..) |*at, *up, axis| {
            const rows = [4]f32{ lane(matrix[0], axis), lane(matrix[1], axis), lane(matrix[2], axis), lane(matrix[3], axis) };
            at.* += weight * (vertex.px * rows[0] + vertex.py * rows[1] + vertex.pz * rows[2] + rows[3]);
            up.* += weight * (vertex.nx * rows[0] + vertex.ny * rows[1] + vertex.nz * rows[2]);
        }
    }
    vertex.px, vertex.py, vertex.pz = position;
    vertex.nx, vertex.ny, vertex.nz = normal;
}

fn lane(row: math.Vec, axis: usize) f32 {
    const values: [4]f32 = row;
    return values[axis];
}

/// The unit ball stretched around a limb. A ball touches its box in six points
/// only, so it is a little larger than the box.
/// `Part.limb` for the limb `index` of a model's primitive `number`, as of one `load` of its file.
fn limbKey(source: u64, load: u32, number: usize, index: usize) u64 {
    const which = [3]u32{ load, @intCast(number), @intCast(index) };
    return std.hash.Wyhash.hash(source, std.mem.asBytes(&which));
}

fn limbAtRest(limb: Limb) Mat {
    const size = zm.scaling(limb.half[0] * 2.2, limb.half[1] * 2.2, limb.half[2] * 2.2);
    return zm.mul(size, zm.translation(limb.centre[0], limb.centre[1], limb.centre[2]));
}

/// How much a limb shows of itself from the side that shows most, beside the others.
fn roundness(limb: Limb) f32 {
    const half = limb.half;
    return @max(half[0] * half[1], half[1] * half[2], half[2] * half[0], std.math.floatMin(f32));
}

/// The most limbs one primitive is given.
const most_limbs = 28;

/// The limbs of a skin: a box around the vertices each joint moves most, and
/// each small one joined to the nearest that isn't. The caller owns them.
pub fn limbsOf(allocator: Allocator, vertices: []const Vertex, skins: []const gltf.SkinVertex, joints: usize) Allocator.Error![]Limb {
    const Reach = struct { low: [3]f32 = @splat(std.math.inf(f32)), high: [3]f32 = @splat(-std.math.inf(f32)) };
    const reaches = try allocator.alloc(Reach, joints);
    defer allocator.free(reaches);
    @memset(reaches, .{});
    for (vertices, skins) |*vertex, *skin| {
        const most = std.mem.indexOfMax(f32, &skin.weights);
        const joint = skin.joints[most];
        if (joint >= joints or !(skin.weights[most] > 0)) continue;
        for (&reaches[joint].low, &reaches[joint].high, [3]f32{ vertex.px, vertex.py, vertex.pz }) |*low, *high, value| {
            low.* = @min(low.*, value);
            high.* = @max(high.*, value);
        }
    }
    var limbs: std.ArrayList(Limb) = .empty;
    errdefer limbs.deinit(allocator);
    for (reaches, 0..) |reach, joint| {
        if (!(reach.low[0] <= reach.high[0])) continue;
        var limb: Limb = .{ .joint = @intCast(joint), .centre = undefined, .half = undefined };
        for (&limb.centre, &limb.half, reach.low, reach.high) |*centre, *half, low, high| {
            centre.* = (low + high) * 0.5;
            half.* = @max((high - low) * 0.5, 1.0e-3);
        }
        try limbs.append(allocator, limb);
    }
    std.mem.sortUnstable(Limb, limbs.items, {}, largerFirst);
    // Small is under a sixth of the largest: fingers, toes and faces.
    const least = if (limbs.items.len > 0) sizeOf(limbs.items[0]) / 6 else 0;
    var kept: usize = 0;
    while (kept < @min(limbs.items.len, most_limbs) and sizeOf(limbs.items[kept]) >= least) kept += 1;
    for (limbs.items[kept..]) |small| {
        var nearest: usize = 0;
        for (limbs.items[0..kept], 0..) |large, index| {
            if (apartSquared(large.centre, small.centre) < apartSquared(limbs.items[nearest].centre, small.centre)) nearest = index;
        }
        const large = &limbs.items[nearest];
        for (&large.centre, &large.half, small.centre, small.half) |*centre, *half, other_centre, other_half| {
            const low = @min(centre.* - half.*, other_centre - other_half);
            const high = @max(centre.* + half.*, other_centre + other_half);
            centre.* = (low + high) * 0.5;
            half.* = (high - low) * 0.5;
        }
    }
    limbs.shrinkRetainingCapacity(kept);
    return limbs.toOwnedSlice(allocator);
}

fn sizeOf(limb: Limb) f32 {
    return @max(limb.half[0], limb.half[1], limb.half[2]);
}

fn largerFirst(_: void, left: Limb, right: Limb) bool {
    if (sizeOf(left) != sizeOf(right)) return sizeOf(left) > sizeOf(right);
    return left.joint < right.joint;
}

fn apartSquared(from: [3]f32, to: [3]f32) f32 {
    var sum: f32 = 0;
    for (from, to) |one, two| sum += (one - two) * (one - two);
    return sum;
}

/// A generated mesh's triangles, taken out of it.
fn taken(allocator: Allocator, mesh: *mesh_mod.Mesh) Allocator.Error!trace_scene.Triangles {
    if (mesh.allocator.ptr == allocator.ptr and mesh.allocator.vtable == allocator.vtable) return .{ .vertices = @constCast(mesh.vertices), .indices = @constCast(mesh.indices) };
    const vertices = try allocator.dupe(Vertex, mesh.vertices);
    errdefer allocator.free(vertices);
    const indices = try allocator.dupe(u32, mesh.indices);
    mesh.deinit();
    return .{ .vertices = vertices, .indices = indices };
}

/// Half the longest side of what holds the vertices.
fn reachOf(vertices: []const Vertex) f32 {
    var low: [3]f32 = @splat(std.math.inf(f32));
    var high: [3]f32 = @splat(-std.math.inf(f32));
    for (vertices) |*vertex| for (&low, &high, [3]f32{ vertex.px, vertex.py, vertex.pz }) |*least, *most, value| {
        least.* = @min(least.*, value);
        most.* = @max(most.*, value);
    };
    var reach: f32 = 0;
    for (low, high) |least, most| reach = @max(reach, (most - least) * 0.5);
    return reach;
}

/// A number that is another one when the component names another mesh or
/// material, nearly always: `digestOf` comes round for the rest.
fn glanceAt(component: *const components.MeshRenderer) u64 {
    var mixed = @as(u64, component.mesh_len) | @as(u64, component.material_len) << 8 | @as(u64, component.variant_len) << 16 | @as(u64, @intFromBool(component.cast_shadows)) << 24;
    for ([_]*const [8]u8{ component.mesh[0..8], component.mesh[8..16], component.material[0..8], component.material[8..16] }) |part| {
        mixed = (mixed ^ std.mem.readInt(u64, part, .little)) *% 0x9e37_79b9_7f4a_7c15;
        mixed ^= mixed >> 32;
    }
    return mixed | 1;
}

fn sameBits(left: *const Mat, right: *const Mat) bool {
    const Bits = @Vector(16, u32);
    return @reduce(.And, @as(Bits, @bitCast(left.*)) == @as(Bits, @bitCast(right.*)));
}

/// `surface` with the glow of a lamp that is as far up as `lamp`.
fn dimmed(surface: Surface, lamp: f32) Surface {
    var out = surface;
    for (&out.glow) |*part| part.* *= lamp;
    return out;
}

fn digestOf(component: *const components.MeshRenderer, overrides: ?*const components.MaterialComponent, mesh_name: []const u8, lamp: f32, generation: u64) u64 {
    var hasher: std.hash.Wyhash = .init(digestOfMaterial(overrides, generation));
    hasher.update(std.mem.asBytes(component));
    hasher.update(mesh_name);
    hasher.update(std.mem.asBytes(&lamp));
    return hasher.final() | 1;
}

/// Whether light goes by as though it were not there: what is blended, and clear glass, which shows more of
/// what is behind it than of itself. Glass that glows is there for its light, and one that a map says is
/// glass in places may be the wall around the window too.
fn letsLightBy(material: *const world_materials.ResolvedMaterial) bool {
    if (material.isTranslucent()) return true;
    const layers = &material.layers;
    if (layers.numbers.transmission <= 0.5) return false;
    if (layers.textures) |maps| if (!layers.renamed.contains(.transmission) and maps.layer.get(.transmission) != null) return false;
    const glow = material.params.emissive;
    return glow[0] + glow[1] + glow[2] <= 0;
}

fn digestOfMaterial(overrides: ?*const components.MaterialComponent, generation: u64) u64 {
    const material = overrides orelse return generation;
    return std.hash.Wyhash.hash(generation, std.mem.asBytes(material));
}

fn finite(value: f32, otherwise: f32) f32 {
    return if (std.math.isFinite(value)) value else otherwise;
}

fn distanceTo(matrix: Mat, eye: [3]f32) f32 {
    const origin: [4]f32 = matrix[3];
    return @sqrt(apartSquared(origin[0..3].*, eye));
}

fn distanceToBox(point: [3]f32, low: [3]f32, high: [3]f32) f32 {
    var sum: f32 = 0;
    for (point, low, high) |value, least, most| {
        const outside = @max(least - value, value - most, 0);
        sum += outside * outside;
    }
    return @sqrt(sum);
}

test {
    _ = @import("trace_collect_tests.zig");
}
