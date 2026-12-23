//! **What a world has for rays to meet** (docs/RENDERING.md → "The scene rays are
//! traced through"): reads a `World` as the renderer does and tells a
//! `gpu/trace_scene.zig` which meshes stand where and what they look like.
//!
//! In it: the built-in shapes, glTF models, `Terrain` from noise and from height
//! maps, planets and voxel ground with what stands on them, opaque water and
//! cloth, and skinned characters. Out of it: see-through surfaces, sprites,
//! particles, decals and crowds.
//!
//! Two uses, two amounts of detail (`Options.exact`). A picture traced ray by ray
//! asks for every triangle, and a character's skin where its pose puts it. Light
//! bouncing around asks for less: a model's coarser detail levels, ground in
//! wider steps farther off, and a character as a rounded box around each joint,
//! which moves without a mesh being built.
//!
//! What it told is kept by entity (`Group`), so a frame in which nothing was
//! written says nothing. **`written` is the one place that decides whether
//! anything has to be looked at again.**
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
const mesh_mod = @import("../scene/mesh/mesh.zig");
const cube_mesh = @import("../scene/mesh/cube.zig");
const sphere_mesh = @import("../scene/mesh/sphere.zig");
const plane_mesh = @import("../scene/mesh/plane.zig");
const cylinder_mesh = @import("../scene/mesh/cylinder.zig");
const cone_mesh = @import("../scene/mesh/cone.zig");
const torus_mesh = @import("../scene/mesh/torus.zig");
const procgen_terrain = @import("../procgen/terrain.zig");
const texture_mod = @import("../assets/texture.zig");
const trace_scene = @import("trace_scene.zig");
const trace_tiles = @import("trace_tiles.zig");
const world_materials = @import("world_materials.zig");
const world_renderer = @import("world_renderer.zig");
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
};

/// Entities whose components are compared a frame, when many have to be.
const looks_a_frame = 1024;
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
};

/// What one entity, or one piece of ground, put in the scene.
const Group = struct {
    parts: std.ArrayList(Part) = .empty,
    matrix: Mat = math.identity(),
    /// Everything its parts were made from; 0 when they have to be looked at again.
    digest: u64 = 0,
    /// When it was last there. Not kept for a `MeshRenderer`: `Collector.listed`.
    seen: u64 = 0,
};

/// What is known of a `MeshRenderer` beside its group.
const Look = struct {
    /// A few bytes of the component (`glanceAt`); 0 while it isn't in the scene.
    glance: u64 = 0,
    /// A character whose parts follow its pose.
    posed: bool = false,
};

/// What a frame is collected from.
const View = struct {
    renderer: *WorldRenderer,
    arena: Allocator,
    world: *const World,
    eye: [3]f32,
};

const Wanted = struct { mesh: *trace_scene.Mesh, local: Mat, surface: Surface };

/// A rounded box around what one joint moves, in the space the skin rests in.
const Limb = struct { joint: u32, centre: [3]f32, half: [3]f32 };
const BodyKey = struct { model: u64, primitive: u32 };

pub const Collector = struct {
    allocator: Allocator,
    options: Options,
    scene: TraceScene,
    /// The group of each `MeshRenderer`, by entity, and what else is known of it.
    renderers: std.ArrayList(Group) = .empty,
    looks: std.ArrayList(Look) = .empty,
    /// Every entity's matrix, and the entities with a `MeshRenderer`, as of the
    /// last look. There may be ten thousand and nothing new about most: these two
    /// are all that is read of them in every frame.
    stood: std.ArrayList(Mat) = .empty,
    listed: std.ArrayList(Entity) = .empty,
    others: std.AutoHashMapUnmanaged(GroupKey, Group) = .empty,
    bodies: std.AutoHashMapUnmanaged(BodyKey, []Limb) = .empty,
    wanted: std.ArrayList(Wanted) = .empty,
    posed: std.ArrayList(Entity) = .empty,
    stamp: u64 = 0,
    seen_revision: ?u64 = null,
    seen_generation: u64 = 0,
    seen_matrices: ?u64 = null,
    /// It is another world than the last one, so all of it is compared at once.
    another: bool = false,
    /// `MeshRenderer`s still to be compared since the last write, and the next.
    unchecked: usize = 0,
    cursor: usize = 0,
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
            .scene = .init(allocator, device, queue, .{ .tile = options.tile, .background = options.background }),
        };
    }

    pub fn deinit(self: *Collector) void {
        for (self.renderers.items) |*group| group.parts.deinit(self.allocator);
        self.renderers.deinit(self.allocator);
        self.looks.deinit(self.allocator);
        self.stood.deinit(self.allocator);
        self.listed.deinit(self.allocator);
        var others = self.others.valueIterator();
        while (others.next()) |group| group.parts.deinit(self.allocator);
        self.others.deinit(self.allocator);
        var bodies = self.bodies.valueIterator();
        while (bodies.next()) |limbs| self.allocator.free(limbs.*);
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
        const look = self.written(renderer, world);
        const view: View = .{ .renderer = renderer, .arena = arena, .world = world, .eye = eye };
        try self.lookAround(view, every, look);
        if (!every) return;
        try self.scene.finishBuilding(null);
        // Where something else stood in for what is there now.
        if (self.unfinished) try self.lookAround(view, every, look);
    }

    fn lookAround(self: *Collector, view: View, every: bool, look: bool) !void {
        const renderer = view.renderer;
        const world = view.world;
        self.unfinished = false;
        self.pieces = 0;
        const was_behind = self.behind;
        self.behind = false;
        try self.collectRenderers(view, every, look);
        if (look or was_behind or every or world.entitiesWith(components.Terrain).len > 0 or renderer.chunk_source != null or world.entitiesWith(cloth_mod.Handle).len > 0) {
            try self.collectTerrains(renderer, world, view.eye, every);
            try self.collectChunks(renderer, world, view.eye, every);
            try self.collectWaters(renderer, world);
            if (self.options.exact) try self.collectCloths(renderer, world);
            self.sweepOthers();
        }
        self.behind = self.behind or self.unfinished;
    }

    /// Whether anything a group is made from may have changed since the last
    /// call: a component written, an asset landed, something moved.
    fn written(self: *Collector, renderer: *const WorldRenderer, world: *const World) bool {
        const revision = world.write_revision;
        const generation: u64 = renderer.assets.generation;
        const matrices = renderer.world_matrices.revision;
        const changed = self.seen_revision == null or self.seen_revision.? != revision or self.seen_generation != generation;
        if (changed) self.unchecked = world.entitiesWith(components.MeshRenderer).len;
        const moved = self.seen_matrices == null or self.seen_matrices.? != matrices;
        self.another = self.seen_revision == null or self.seen_revision.? >> world_mod.world_epoch_shift != revision >> world_mod.world_epoch_shift;
        self.seen_revision = revision;
        self.seen_generation = generation;
        self.seen_matrices = matrices;
        return changed or moved;
    }

    // ─── Groups ───────────────────────────────────────────────────────────────

    /// Make `self.wanted` the parts of `group`, standing at `matrix`. A mesh
    /// that isn't built yet leaves what it replaces where it is.
    fn settle(self: *Collector, group: *Group, matrix: Mat, digest: u64) !void {
        group.digest = digest;
        group.matrix = matrix;
        for (self.wanted.items, 0..) |wanted, index| {
            const at = math.mul(wanted.local, matrix);
            if (index >= group.parts.items.len) {
                try group.parts.ensureUnusedCapacity(self.allocator, 1);
                const id = try self.scene.place(wanted.mesh, at, wanted.surface);
                group.parts.appendAssumeCapacity(.{ .id = id, .mesh = wanted.mesh, .local = wanted.local });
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
                part.* = .{ .id = id, .mesh = wanted.mesh, .local = wanted.local };
                continue;
            }
            part.local = wanted.local;
            try self.scene.move(part.id, at);
            try self.scene.repaint(part.id, wanted.surface);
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
        for (group.parts.items) |*part| try self.scene.move(part.id, math.mul(part.local, matrix));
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

    /// Take out what wasn't seen. Ground whose finer or coarser pieces aren't
    /// built yet stays until they are.
    fn sweepOthers(self: *Collector) void {
        if (self.behind or self.unfinished) return;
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
            for (stale[0..count]) |key| {
                var removed = self.others.fetchRemove(key).?;
                self.trim(&removed.value, 0);
                removed.value.parts.deinit(self.allocator);
            }
        }
    }

    // ─── MeshRenderer ─────────────────────────────────────────────────────────

    fn collectRenderers(self: *Collector, view: View, every: bool, look: bool) !void {
        const world = view.world;
        const entities = world.entitiesWith(components.MeshRenderer);
        if (!look and !every and self.unchecked == 0 and world.entitiesWith(components.Lod).len == 0) return;
        const matrices = view.renderer.world_matrices.matrices;
        if (self.renderers.items.len < matrices.len) {
            const more = matrices.len - self.renderers.items.len;
            try self.looks.ensureUnusedCapacity(self.allocator, more);
            try self.stood.ensureUnusedCapacity(self.allocator, more);
            try self.renderers.appendNTimes(self.allocator, .{}, more);
            self.looks.appendNTimesAssumeCapacity(.{}, more);
            self.stood.appendNTimesAssumeCapacity(math.identity(), more);
        }
        const all = every or self.another;

        // Who came and who went.
        try self.listed.ensureTotalCapacity(self.allocator, entities.len);
        for (0..@max(entities.len, self.listed.items.len)) |index| {
            const was = if (index < self.listed.items.len) self.listed.items[index] else null;
            const is = if (index < entities.len) entities[index] else null;
            if (was == is) continue;
            for ([_]?Entity{ was, is }) |either| if (either) |entity| try self.check(view, entity, false);
        }
        self.listed.clearRetainingCapacity();
        self.listed.appendSliceAssumeCapacity(entities);

        // Who moved.
        for (self.stood.items[0..matrices.len], matrices, 0..) |*stood, *matrix, entity| {
            if (sameBits(stood, matrix)) continue;
            stood.* = matrix.*;
            if (!all and self.looks.items[entity].glance != 0) try self.check(view, @intCast(entity), false);
        }

        // Some are compared in full, whatever else is new.
        const window = if (all) entities.len else @min(@max(looks_a_frame, entities.len / 32), @max(self.unchecked, @min(entities.len, 64)));
        for (0..window) |_| {
            if (self.cursor >= entities.len) self.cursor = 0;
            try self.check(view, entities[self.cursor], true);
            self.cursor += 1;
        }
        self.unchecked -|= window;
        // What waits for its mesh has to be asked again.
        if (self.unfinished) self.unchecked = entities.len;
        if (!self.options.exact) try self.followPoses(view.renderer, view.arena, world, every);
    }

    /// Look at one entity that has or had a `MeshRenderer`. Unless it is asked for
    /// everything about it (`whole`), one with the same mesh and material as before
    /// has only moved.
    fn check(self: *Collector, view: View, entity: Entity, whole: bool) !void {
        if (entity >= view.renderer.world_matrices.matrices.len) return self.drop(entity);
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
        const digest = digestOf(component, overrides, mesh_name, self.seen_generation);
        if (group.digest == digest) return self.carry(group, matrix);
        self.wanted.clearRetainingCapacity();
        const was_posed = known.posed;
        known.posed = false;
        try self.rendererParts(view, entity, component, overrides, mesh_name, known);
        if (known.posed and !was_posed) try self.posed.append(self.allocator, entity);
        if (was_posed and !known.posed) self.stopPosing(entity);
        try self.settle(group, matrix, digest);
    }

    /// An entity's `MeshRenderer` is gone, or doesn't show.
    fn drop(self: *Collector, entity: Entity) void {
        if (entity >= self.renderers.items.len) return;
        if (self.looks.items[entity].posed) self.stopPosing(entity);
        self.looks.items[entity] = .{};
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
            if (material.isTranslucent()) return;
            try self.want(try self.primitiveMesh(primitive), math.identity(), try self.surfaceOf(&material, component.cast_shadows));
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
            var material = renderer.resolveMaterialMaps(base, maps, overrides, .linear, .{});
            if (choice.material == null) if (file) |own| {
                material.double_sided = material.double_sided or own.double_sided;
            };
            if (material.isTranslucent()) continue;
            const surface = try self.surfaceOf(&material, component.cast_shadows);
            if (primitive.skin != null and primitive.skin_vertices != null) {
                if (self.options.exact) {
                    const mesh = try self.skinnedMesh(renderer, view.arena, view.world, entity, asset, primitive, @intCast(number)) orelse continue;
                    try self.want(mesh, math.identity(), surface);
                    continue;
                }
                known.posed = true;
                const limbs = try self.bodyOf(source, @intCast(number), &asset.model, primitive);
                const ball = try self.primitiveMesh(.sphere);
                for (limbs) |limb| try self.want(ball, limbAtRest(limb), surface);
                continue;
            }
            try self.want(try self.modelMesh(source, primitive, @intCast(number)), primitive.transform, surface);
        }
    }

    /// A material as a ray sees it.
    fn surfaceOf(self: *Collector, material: *const world_materials.ResolvedMaterial, casts: bool) !Surface {
        const params = &material.params;
        const maps = &material.maps;
        var surface: Surface = .{
            .base = .{ finite(params.albedo[0], 0.8), finite(params.albedo[1], 0.8), finite(params.albedo[2], 0.8) },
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
        errdefer mesh.deinit();
        return self.scene.addMesh(key, try taken(allocator, &mesh));
    }

    /// One primitive of a model, or the coarsest of its detail levels that
    /// still has its shape.
    fn modelMesh(self: *Collector, source: u64, primitive: *const gltf.Primitive, number: u32) !*trace_scene.Mesh {
        var indices = primitive.mesh.indices;
        if (!self.options.exact and indices.len / 3 > plain_triangles) {
            const size = reachOf(primitive.mesh.vertices);
            for (primitive.levels) |level| {
                if (level.err > size * level_error or level.indices.len == 0) break;
                indices = level.indices;
            }
        }
        const key: trace_scene.MeshKey = .{ .source = source, .part = number, .version = fingerprint(primitive.mesh.vertices, indices) };
        if (self.scene.findMesh(key)) |mesh| return mesh;
        const vertices = try self.allocator.dupe(Vertex, primitive.mesh.vertices);
        errdefer self.allocator.free(vertices);
        return self.scene.addMesh(key, .{ .vertices = vertices, .indices = try self.allocator.dupe(u32, indices) });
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
        var plan = planOf(renderer, arena, world, entity, &asset.model);
        if (primitive.morph) |morph| {
            const weights = animation.morph.weightsUnder(&asset.model, if (plan) |*whole| &whole.base else null, if (plan) |whole| whole.layers else &.{}, primitive, world.getComponent(entity, components.Morph));
            if (animation.morph.anyWeight(weights)) animation.morph.apply(primitive.mesh.vertices, morph, weights, vertices);
        }
        if (try jointsOf(renderer, arena, world, entity, &asset.model, primitive.skin.?, if (plan) |*whole| whole else null)) |joints| {
            for (vertices, primitive.skin_vertices.?) |*vertex, *skin| pose(vertex, skin, joints);
        }
        const indices = try allocator.dupe(u32, primitive.mesh.indices);
        owned = false;
        // One a picture: another picture is another scene.
        const key: trace_scene.MeshKey = .{ .source = std.hash.Wyhash.hash(0x736b696e, std.mem.asBytes(&entity)), .part = number, .version = @truncate(self.stamp) };
        return try self.scene.addMesh(key, .{ .vertices = vertices, .indices = indices });
    }

    // ─── Characters ───────────────────────────────────────────────────────────

    /// Rounded boxes around what each joint of a skin moves, small ones joined
    /// to the nearest large one.
    fn bodyOf(self: *Collector, source: u64, number: u32, model: *const gltf.Model, primitive: *const gltf.Primitive) ![]const Limb {
        const key: BodyKey = .{ .model = source ^ fingerprint(primitive.mesh.vertices, primitive.mesh.indices), .primitive = number };
        if (self.bodies.get(key)) |limbs| return limbs;
        const joints = model.skins[primitive.skin.?].joints.len;
        const limbs = try limbsOf(self.allocator, primitive.mesh.vertices, primitive.skin_vertices.?, joints);
        errdefer self.allocator.free(limbs);
        try self.bodies.put(self.allocator, key, limbs);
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
    }

    fn followPose(self: *Collector, renderer: *WorldRenderer, arena: Allocator, world: *const World, entity: Entity) !void {
        const component = world.getComponent(entity, components.MeshRenderer) orelse return;
        const ref = asset_path.parseRef(component.getMesh());
        const asset = renderer.assets.mesh(ref.path) orelse return;
        const group = &self.renderers.items[entity];
        const source = std.hash.Wyhash.hash(0x6d6f64656c, ref.path);
        var plan = planOf(renderer, arena, world, entity, &asset.model);
        // The parts are in the order `rendererParts` wanted them: a skinned
        // primitive's limbs are the ones that wear the ball.
        const ball = try self.primitiveMesh(.sphere);
        var next: usize = 0;
        for (asset.model.primitives, 0..) |*primitive, number| {
            if (ref.fragment) |fragment| if (!std.mem.eql(u8, primitive.name, fragment)) continue;
            const skin = primitive.skin orelse continue;
            if (primitive.skin_vertices == null) continue;
            const limbs = try self.bodyOf(source, @intCast(number), &asset.model, primitive);
            while (next < group.parts.items.len and group.parts.items[next].mesh != ball) next += 1;
            if (next + limbs.len > group.parts.items.len) return;
            const joints = try jointsOf(renderer, arena, world, entity, &asset.model, skin, if (plan) |*whole| whole else null);
            for (limbs, group.parts.items[next..][0..limbs.len]) |limb, *part| {
                part.local = if (joints) |matrices| math.mul(limbAtRest(limb), matrices[limb.joint]) else limbAtRest(limb);
                try self.scene.move(part.id, math.mul(part.local, group.matrix));
            }
            next += limbs.len;
        }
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
            const digest = std.hash.Wyhash.hash(digestOfMaterial(overrides, self.seen_generation), std.mem.asBytes(terrain));
            if (group.digest == digest) {
                try self.carry(group, matrix);
                continue;
            }
            const choice = renderer.materialChoice(terrain.getMaterial());
            const material = renderer.resolveMaterial(choice.material, choice.texture, overrides, choice.filter);
            self.wanted.clearRetainingCapacity();
            if (!material.isTranslucent()) try self.want(try self.noiseMesh(terrain), math.identity(), try self.surfaceOf(&material, terrain.cast_shadows));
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
        const handle = world.getComponent(entity, height_map.Handle) orelse return;
        const inverse = zm.inverse(matrix);
        const local: [4]f32 = zm.mul(math.vec4(eye[0], eye[1], eye[2], 1), inverse);
        if (!std.math.isFinite(local[0] + local[1] + local[2])) return;
        const choice = renderer.materialChoice(terrain.getMaterial());
        const own = renderer.resolveMaterial(choice.material, choice.texture, overrides, choice.filter);
        if (own.isTranslucent()) return;
        const set = world.getComponent(entity, components.TerrainMaterials);
        const masks = world.getComponent(entity, ground_rules.Masks);
        var hasher: std.hash.Wyhash = .init(digestOfMaterial(overrides, self.seen_generation));
        hasher.update(std.mem.asBytes(terrain));
        hasher.update(std.mem.asBytes(&handle.id));
        if (set) |rows| hasher.update(std.mem.asBytes(rows));
        if (masks) |held| hasher.update(std.mem.asBytes(&held.id));
        var ground: HeightGround = .{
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
        var level: u32 = 0;
        while (ground_quads << @intCast(level) < handle.map.quads()) level += 1;
        try ground.cover(level, 0, 0);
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
            for (instance.world.visibleChunks()) |chunk_key| {
                const chunk = instance.world.chunkAt(chunk_key) orelse continue;
                const mesh = if (chunk.mesh) |*live| live else continue;
                const apart = distanceToBox(.{ local[0], local[1], local[2] }, mesh.min, mesh.max);
                if (!(apart < chunk_reach) and !self.options.exact) continue;
                const place = std.hash.Wyhash.hash(entity, std.mem.asBytes(&chunk_key.pack()));
                const group = try self.other(.{ .kind = .chunk, .entity = entity, .part = chunk_key.pack() });
                const digest = std.hash.Wyhash.hash(self.seen_generation, std.mem.asBytes(&chunk.version)) | 1;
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
                        const material = named(renderer, instance.materialFor(part.material));
                        if (material.isTranslucent()) continue;
                        const key: trace_scene.MeshKey = .{ .source = place, .part = @intCast(number), .version = chunk.version };
                        const traced = self.scene.findMesh(key) orelse added: {
                            const view = mesh.partView(part);
                            const vertices = try self.allocator.dupe(Vertex, view.vertices);
                            errdefer self.allocator.free(vertices);
                            break :added try self.scene.addMesh(key, .{ .vertices = vertices, .indices = try self.allocator.dupe(u32, view.indices) });
                        };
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
            const digest = std.hash.Wyhash.hash(self.seen_generation, std.mem.asBytes(&[2]u64{ structures.pieces.len, @intFromPtr(structures.pieces.ptr) })) | 1;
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
        if (material.isTranslucent()) return;
        try self.want(try self.primitiveMesh(primitive), local, try self.surfaceOf(&material, casts));
    }

    /// Water nobody sees through is a floor of its colour; its waves are left out.
    fn collectWaters(self: *Collector, renderer: *WorldRenderer, world: *const World) !void {
        for (world.entitiesWith(components.Water)) |entity| {
            const water = world.getComponent(entity, components.Water) orelse continue;
            if (water.color[3] < 1) continue;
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
                .base = .{ finite(water.color[0], 0), finite(water.color[1], 0), finite(water.color[2], 0) },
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
            if (material.isTranslucent()) continue;
            const group = try self.other(.{ .kind = .cloth, .entity = entity });
            const key: trace_scene.MeshKey = .{ .source = std.hash.Wyhash.hash(0x636c6f7468, std.mem.asBytes(&entity)), .version = @truncate(self.stamp) };
            const vertices = try self.allocator.dupe(Vertex, sim.render_vertices);
            const mesh = added: {
                errdefer self.allocator.free(vertices);
                const indices = try self.allocator.dupe(u32, sim.topology.indices);
                break :added try self.scene.addMesh(key, .{ .vertices = vertices, .indices = indices });
            };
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
        if (group.digest == self.digest) {
            try collector.carry(group, self.matrix);
            return;
        }
        if (!self.every and collector.pieces >= pieces_a_frame) {
            collector.behind = true;
            return;
        }
        collector.pieces += 1;
        collector.wanted.clearRetainingCapacity();
        const place = std.hash.Wyhash.hash(self.digest, std.mem.asBytes(&number));
        // Each material's triangles are a mesh of their own.
        for (0..1 + self.rows.len) |layer| {
            const key: trace_scene.MeshKey = .{ .source = place, .part = @intCast(layer) };
            const mesh = collector.scene.findMesh(key) orelse try collector.scene.addMesh(key, try self.triangles(level, column, row, layer));
            try collector.want(mesh, math.identity(), try self.surfaceOf(layer));
        }
        try collector.settle(group, self.matrix, self.digest);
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
            // Split as `HeightMap.heightAt` splits it, from the near corner to the far one.
            for ([2][3]u32{ .{ near, near + side, near + side + 1 }, .{ near, near + side + 1, near + 1 } }) |corners| {
                if (self.rows.len > 0 and self.thickest(vertices, corners) != layer) continue;
                try indices.appendSlice(allocator, &corners);
            }
        }
        return .{ .vertices = vertices, .indices = try indices.toOwnedSlice(allocator) };
    }

    fn thickest(self: *const HeightGround, vertices: []const Vertex, corners: [3]u32) usize {
        var at = [3]f32{ 0, 0, 0 };
        for (corners) |corner| {
            const vertex = &vertices[corner];
            for (&at, [3]f32{ vertex.px, vertex.py, vertex.pz }) |*sum, value| sum.* += value / 3;
        }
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

/// What `entity` plays as this frame draws it (`collectInstances` works out the same).
fn planOf(renderer: *WorldRenderer, arena: Allocator, world: *const World, entity: Entity, model: *const gltf.Model) ?animation.Plan {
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
    if (animation.layers.limbStoreOf(world) != null) if (animation.layers.limbsOf(world, entity)) |solve| {
        if (plan == null) plan = .{ .base = .{} };
        plan.?.limbs = solve;
    };
    return plan;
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
fn limbAtRest(limb: Limb) Mat {
    const size = zm.scaling(limb.half[0] * 2.2, limb.half[1] * 2.2, limb.half[2] * 2.2);
    return zm.mul(size, zm.translation(limb.centre[0], limb.centre[1], limb.centre[2]));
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

/// A few of a mesh's bytes, spread over all of it, and how much there is: tells
/// a file that was made again from the one it was.
fn fingerprint(vertices: []const Vertex, indices: []const u32) u32 {
    var hasher: std.hash.Wyhash = .init(vertices.len);
    hasher.update(std.mem.asBytes(&indices.len));
    const samples = 128;
    for (0..@min(vertices.len, samples)) |sample| hasher.update(std.mem.asBytes(&vertices[sample * vertices.len / @min(vertices.len, samples)]));
    for (0..@min(indices.len, samples)) |sample| hasher.update(std.mem.asBytes(&indices[sample * indices.len / @min(indices.len, samples)]));
    return @truncate(hasher.final());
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

fn digestOf(component: *const components.MeshRenderer, overrides: ?*const components.MaterialComponent, mesh_name: []const u8, generation: u64) u64 {
    var hasher: std.hash.Wyhash = .init(digestOfMaterial(overrides, generation));
    hasher.update(std.mem.asBytes(component));
    hasher.update(mesh_name);
    return hasher.final() | 1;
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
