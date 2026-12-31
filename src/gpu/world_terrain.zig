//! Generated ground in the frame: `Terrain` meshes from noise, a planet's
//! streamed chunks (docs/PROCGEN.md) and `Water` surfaces from the clock — each
//! built when its description changes and dropped when its entity goes. Methods
//! of `WorldRenderer`, re-declared there.

const std = @import("std");
const wgpu = @import("wgpu");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const components = @import("../components/mod.zig");
const gpu_errors = @import("gpu_errors.zig");
const gpu_types = @import("gpu_types.zig");
const forward = @import("forward_pipeline.zig");
const mesh_mod = @import("../scene/mesh/mesh.zig");
const procgen_terrain = @import("../procgen/terrain.zig");
const culling = @import("culling.zig");
const texture_mod = @import("../assets/texture.zig");
const uv_density = @import("../assets/uv_density.zig");
const height_terrain = @import("height_terrain.zig");
const height_map = @import("../terrain/height_map.zig");
const height_ground = @import("height_ground.zig");
const height_scatter = @import("height_scatter.zig");
const height_window = @import("height_window.zig");
const opening_mod = @import("../terrain/opening.zig");
const ground_rules = @import("../terrain/ground_rules.zig");
const world_materials = @import("world_materials.zig");
const Vec = math.Vec;
const Mat = math.Mat;
const InstanceData = gpu_types.InstanceData;
const log = @import("../util/log.zig").scoped(.render);

const world_renderer = @import("world_renderer.zig");
const world_camera = @import("world_camera.zig");
const world_downfall = @import("world_downfall.zig");
const world_air = @import("world_air.zig");
const per_view = @import("per_view.zig");
const world_instances = @import("world_instances.zig");
const world_motion = @import("world_motion.zig");
const world_surface = @import("world_surface.zig");
const world_water = @import("world_water.zig");
const water_pipeline = @import("water_pipeline.zig");
const Primitive = world_renderer.Primitive;
const placedMatrix = world_renderer.placedMatrix;
const WorldRenderer = world_renderer.WorldRenderer;
const finite = world_camera.finite;
const meshTriangles = world_instances.meshTriangles;

/// One uploaded part of one streamed chunk (docs/PROCGEN.md → "Drawing").
pub const ChunkBufferKey = struct {
    entity: Entity,
    chunk: u64,
    part: u8,
};

/// The GPU copy of one chunk part, kept while the chunk stands at that
/// version and dropped when it is rebuilt, evicted or its instance goes.
pub const ChunkBuffer = struct {
    /// The instance it is of: one made anew counts its versions from the start.
    serial: u64,
    version: u32,
    material: u8,
    buffer: forward.MeshBuffer,
    bounds: ?culling.Box,
    seen: u64,
};

/// What a `Terrain`'s mesh is built from: equal means the kept mesh is still
/// right (docs/RENDERING.md → "Terrain and water").
const TerrainKey = struct {
    size: f32,
    resolution: u32,
    height: f32,
    frequency: f32,
    octaves: u32,
    seed: i32,

    pub fn of(terrain: *const components.Terrain) TerrainKey {
        return .{
            .size = terrain.size,
            .resolution = std.math.clamp(terrain.resolution, 2, 256),
            .height = terrain.height,
            .frequency = terrain.frequency,
            .octaves = std.math.clamp(terrain.octaves, 1, 8),
            .seed = terrain.seed,
        };
    }
};

/// One `Terrain` entity's built mesh, kept across frames.
pub const TerrainMesh = struct {
    key: TerrainKey,
    buffer: forward.MeshBuffer,
    bounds: ?culling.Box,
    seen: u64,
};

/// One `Water` entity's grid: its buffers (the vertices rewritten whenever
/// the waves move) and what they were last written for.
pub const WaterMesh = struct {
    resolution: u32,
    buffer: forward.MeshBuffer,
    /// CPU copy of the grid, rewritten in place and uploaded.
    vertices: []mesh_mod.Vertex,
    /// Size, waves and clock the vertices hold (bit for bit).
    written: [8]u32,
    bounds: culling.Box,
    seen: u64,
    /// What water one sees into has on the card besides (`world_water.zig`).
    look: ?*water_pipeline.Surface = null,

    fn deinit(self: *WaterMesh, allocator: std.mem.Allocator) void {
        self.buffer.deinit();
        allocator.free(self.vertices);
        if (self.look) |look| {
            look.deinit();
            allocator.destroy(look);
        }
        self.* = undefined;
    }
};

/// Every `Terrain` becomes one draw of its noise field (docs/RENDERING.md
/// → "Terrain and water"), built by `procgen/terrain.zig` when first seen
/// or when what shapes it changed, and kept otherwise. Its material is
/// resolved like a `MeshRenderer`'s: the `material` name, then a
/// `Material` component or file over it.
pub fn collectTerrains(self: *WorldRenderer, world: *const World, camera_pos: Vec) !void {
    const began = self.work.begin(world.entitiesWith(components.Terrain).len != 0);
    defer self.work.end(.drawn_ground, began);
    // What of a map is a volume's ground goes by the chunks there are.
    if (self.chunk_stream_on_render) streamChunks(self, world, camera_pos);
    self.window_looks.clearRetainingCapacity();
    self.height_terrains.begin();
    defer self.height_terrains.finish(self.allocator, self.device, self.queue);
    self.height_scatter.begin(self.allocator, world, if (self.readback or self.capturing) per_view.picture else world_air.liveView(self));
    defer pruneGrounds(self);
    for (world.entitiesWith(components.Terrain)) |entity| {
        const terrain = world.getComponent(entity, components.Terrain) orelse continue;
        if (terrain.getHeightmap().len > 0) {
            try collectHeightTerrain(self, world, entity, terrain, camera_pos);
            continue;
        }
        const key = TerrainKey.of(terrain);
        var slot = try self.terrain_meshes.getOrPut(self.allocator, entity);
        if (slot.found_existing and !std.meta.eql(slot.value_ptr.key, key)) {
            slot.value_ptr.buffer.deinit();
            slot.found_existing = false;
        }
        if (!slot.found_existing) {
            var cpu = procgen_terrain.generateTerrain(self.allocator, .{
                .size = key.size,
                .resolution = key.resolution,
                // `fbm2d` spans -1..1: half the height each way.
                .height_scale = key.height * 0.5,
                .frequency = key.frequency,
                .octaves = key.octaves,
                .seed = key.seed,
            }) catch |err| {
                _ = self.terrain_meshes.remove(entity);
                return err;
            };
            defer cpu.deinit();
            slot.value_ptr.* = .{ .key = key, .buffer = self.pipeline.uploadMesh(&cpu), .bounds = culling.boxOfVertices(cpu.vertices), .seen = self.frame_index };
            slot.value_ptr.buffer.uv_density[0] = uv_density.of(cpu.vertices, cpu.indices);
            self.terrain_builds_total +|= 1;
        }
        slot.value_ptr.seen = self.frame_index;
        const choice = self.materialChoice(terrain.getMaterial());
        const overrides = world.getComponent(entity, components.MaterialComponent) orelse self.materialFileFor(terrain.getMaterial());
        var material = self.resolveMaterial(choice.material, choice.texture, overrides, choice.filter);
        world_surface.putWearOf(self, world, entity, overrides, &material);
        const flags = InstanceData.Flags{ .receive_shadows = terrain.receive_shadows, .receiver = self.receiverOf(entity, true) };
        const model = self.world_matrices.worldOf(entity);
        if (hasShader(self, overrides)) self.stylizeMaterial(&material, overrides, null, model, null, false);
        self.draw_scene_group = self.probeGroupFor(model);
        if (try self.pushDraw(&slot.value_ptr.buffer, model, self.previousWorld(entity, model), material, flags, terrain.cast_shadows, camera_pos, null, 0, slot.value_ptr.bounds) == .drawn) {
            self.noteHeaviest(entity, meshTriangles(slot.value_ptr.buffer));
        }
    }
    self.pruneMeshes(TerrainMesh, &self.terrain_meshes);
}

/// A `Terrain` on a height map becomes a draw per tile the eye needs
/// (docs/RENDERING.md → "Height maps"), each culled on its own. Nothing while
/// its file is still being read.
fn collectHeightTerrain(self: *WorldRenderer, world: *const World, entity: Entity, terrain: *const components.Terrain, camera_pos: Vec) !void {
    const handle = world.getComponent(entity, height_map.Handle) orelse return;
    const model = self.world_matrices.worldOf(entity);
    var stretch: [3]f32 = undefined;
    for (&stretch, 0..) |*axis, row| {
        axis.* = math.length3(model[row])[0];
        // Squashed flat, or not a number: nothing to see.
        if (!(axis.* > 1.0e-6 and axis.* < 1.0e6)) return;
    }
    const eye = zm.mul(math.vec4(camera_pos[0], camera_pos[1], camera_pos[2], 1), zm.inverse(model));
    const scale = height_map.Scale.of(terrain.size, terrain.height);
    var held: [opening_mod.most_openings]opening_mod.Opening = undefined;
    const openings = if (self.chunk_source) |registry| registry.openingsOf(entity, .drawn, &held) else &.{};
    const picks = try self.height_terrains.choose(self.allocator, self.device, self.queue, .{
        .entity = entity,
        .map = handle.map,
        .id = handle.id,
        .scale = scale,
        .stretch = stretch,
        .eye = .{ eye[0], eye[1], eye[2] },
        .pixels = self.detail.height,
        .whole = self.chunk_stream_on_render or self.readback,
        .glance = self.capturing,
        .openings = openings,
    });
    const choice = self.materialChoice(terrain.getMaterial());
    const overrides = world.getComponent(entity, components.MaterialComponent) orelse self.materialFileFor(terrain.getMaterial());
    var material = self.resolveMaterial(choice.material, choice.texture, overrides, choice.filter);
    world_surface.putWearOf(self, world, entity, overrides, &material);
    const rows = if (world.getComponent(entity, components.TerrainMaterials)) |set| set.rows() else &.{};
    const own = material;
    const shaded = hasShader(self, overrides);
    if (shaded) self.stylizeMaterial(&material, overrides, null, model, null, false);
    const rocks: ?height_window.Rocks = if (openings.len > 0) .of(self.chunk_source.?, entity, rows) else null;
    if (rows.len > 0 and !shaded) {
        // Its own material and every row read in the ground's metres, the
        // map's UVs as they are.
        material.ground = try groundOf(self, world, entity, terrain, rows, if (rocks) |*held_rocks| held_rocks else null, model, own);
        material.params.uv_scale = .{ 1, 1 };
        material.params.uv_offset = .{ 0, 0 };
        // The number of a volume's rock is told here (`height_window.Look`).
        material.params.second_uv = 0;
    }
    if (rocks) |*held_rocks| {
        const ground = material.ground orelse try groundOf(self, world, entity, terrain, rows, held_rocks, model, own);
        try self.window_looks.put(self.allocator, entity, .{ .own = material, .ground = ground, .rocks = held_rocks.* });
    }
    const flags = InstanceData.Flags{ .receive_shadows = terrain.receive_shadows, .receiver = self.receiverOf(entity, true) };
    const previous = self.previousWorld(entity, model);
    self.draw_scene_group = self.probeGroupFor(model);
    var triangles: u64 = 0;
    for (picks) |pick| {
        const mesh = try self.height_terrains.meshOf(self.allocator, self.device, pick) orelse continue;
        const visibility = try self.pushDraw(&mesh, model, previous, material, flags, terrain.cast_shadows, camera_pos, null, 0, height_terrain.boxOf(handle.map, scale, pick));
        if (visibility == .culled) continue;
        try self.height_terrains.need(self.allocator, pick);
        if (visibility == .drawn) triangles += meshTriangles(mesh);
    }
    self.noteHeaviest(entity, triangles);
    try height_scatter.collect(self, world, entity, terrain, model, camera_pos);
}

/// The ground materials of a terrain with `TerrainMaterials` (docs/RENDERING.md
/// → "Ground materials"): its own material in slot 0, each row after it and the
/// rock of the volumes set into it after those, their pictures copied into the
/// ground's arrays when they change and their numbers written when only those do.
fn groundOf(self: *WorldRenderer, world: *const World, entity: Entity, terrain: *const components.Terrain, rows: []const components.GroundMaterial, rocks: ?*const height_window.Rocks, model: Mat, own: world_materials.ResolvedMaterial) !*const height_ground.Ground {
    const masks = world.getComponent(entity, ground_rules.Masks);
    const scale = height_map.Scale.of(terrain.size, terrain.height);
    const inverse = zm.inverse(model);
    var params = height_ground.Params{
        .local_y = .{ inverse[0][1], inverse[1][1], inverse[2][1], inverse[3][1] },
        .shape = .{ scale.size, @floatFromInt(rows.len), 0, 0 },
        .local_x = .{ inverse[0][0], inverse[1][0], inverse[2][0], inverse[3][0] },
        .local_z = .{ inverse[0][2], inverse[1][2], inverse[2][2], inverse[3][2] },
    };
    var pictures: [height_ground.slots]height_ground.Pictures = @splat(.{});
    var sources: [ground_rules.max_materials]height_ground.MaskSource = @splat(.none);
    // Its own material repeats as its UV scale says across the whole map.
    fillLayer(&params.layers[0], &pictures[0], own, finite(own.params.uv_scale[0], 1) / scale.size, 0, 90, 0, components.terrain_materials_mod.lowest, components.terrain_materials_mod.highest, 0);
    if (rows.len == 0) {
        // The tiles are drawn with that material as any surface is: so is the
        // ground of a volume where nobody dug.
        params.shape[2] = 1;
        params.layers[0].slope = .{ own.params.uv_scale[0], own.params.uv_scale[1], own.params.uv_offset[0], 0 };
        params.layers[0].height[0] = own.params.uv_offset[1];
    }
    for (rows, 0..) |*row, index| {
        const name = if (row.getMaterial().len > 0) row.getMaterial() else "white";
        const choice = self.materialChoice(name);
        const material = self.resolveMaterial(choice.material, choice.texture, self.materialFileFor(name), choice.filter);
        const tile = if (row.tile > 0.01 and std.math.isFinite(row.tile)) row.tile else 4;
        fillLayer(&params.layers[1 + index], &pictures[1 + index], material, 1 / tile, row.slope_min, row.slope_max, row.slope_blend, row.height_min, row.height_max, row.height_blend);
        if (row.mask_len > 0) sources[index] = if (masks) |held| (if (held.materials[index]) |mask| .{ .there = .{ .mask = mask, .channel = row.mask_channel } } else .missing) else .missing;
    }
    if (rocks) |held| for (held.names[0..held.count], held.slots[0..held.count]) |name, slot| {
        if (slot <= rows.len) continue;
        const choice = self.materialChoice(if (name.len > 0) name else "white");
        const material = self.resolveMaterial(choice.material, choice.texture, self.materialFileFor(name), choice.filter);
        // As far apart as on any chunk: four metres a repeat.
        fillLayer(&params.layers[slot], &pictures[slot], material, 0.25 * finite(material.params.uv_scale[0], 1), 0, 90, 0, components.terrain_materials_mod.lowest, components.terrain_materials_mod.highest, 0);
    };

    // What the arrays are made of, and the numbers alone.
    var hasher = std.hash.Wyhash.init(0x6A0D);
    hasher.update(std.mem.asBytes(&self.assets.generation));
    for (pictures) |slot| for ([_]?*const texture_mod.Texture{ slot.color, slot.normal }) |picture| {
        const texture = picture orelse {
            hasher.update("-");
            continue;
        };
        // Copied at this size once: again when that much of it is there.
        const side = @min(texture.side(), height_ground.most_picture_side);
        if (texture.stream) |streamed| streamed.ask(@floatFromInt(streamed.rest.table.firstWithin(height_ground.most_picture_side)), ground_cover);
        hasher.update(std.mem.asBytes(&[2]usize{ @intFromPtr(texture), side }));
    };
    for (sources) |source| switch (source) {
        .none => hasher.update("n"),
        .missing => hasher.update("m"),
        .there => |there| hasher.update(std.mem.asBytes(&[2]usize{ @intFromPtr(there.mask), @backingInt(there.channel) })),
    };
    if (masks) |held| hasher.update(std.mem.asBytes(&held.id));
    const key = hasher.final() | 1;
    const numbers = std.hash.Wyhash.hash(0x6A0E, std.mem.asBytes(&params));

    const slot = try self.grounds.getOrPut(self.allocator, entity);
    if (!slot.found_existing) {
        slot.value_ptr.* = self.allocator.create(height_ground.Ground) catch |err| {
            _ = self.grounds.remove(entity);
            return err;
        };
        slot.value_ptr.*.* = .{};
    }
    const ground = slot.value_ptr.*;
    if (ground.key != key) {
        ground.key = key;
        ground.numbers = numbers;
        const dropped = gpu_errors.droppedSubmits();
        self.pipeline.ground.build(self.allocator, self.device, self.queue, ground, params, &pictures, &sources);
        // Its pictures are copied once: refused by the graphics card, they are copied again.
        if (gpu_errors.droppedSubmits() != dropped) ground.key = 0;
    } else if (ground.numbers != numbers) {
        ground.numbers = numbers;
        height_ground.GroundPipelines.rewrite(self.queue, ground, params);
    }
    ground.seen = self.frame_index;
    return ground;
}

/// How much of the screen the ground is taken to fill, for its pictures' levels.
const ground_cover = 0.3;

/// One slot of the ground's numbers, and the pictures it reads, from a
/// resolved material.
fn fillLayer(layer: *height_ground.Layer, pictures: *height_ground.Pictures, material: world_materials.ResolvedMaterial, repeats: f32, slope_min: f32, slope_max: f32, slope_blend: f32, height_min: f32, height_max: f32, height_blend: f32) void {
    const albedo = material.params.albedo;
    const normal_strength = if (material.maps.normal != null) material.params.normal_scale else 0;
    layer.* = .{
        .color = .{ finite(albedo[0], 1), finite(albedo[1], 1), finite(albedo[2], 1), 0 },
        .surface = .{ finite(material.params.roughness, 0.5), finite(material.params.metallic, 0), finite(repeats, 0.25), 0 },
        .slope = .{ finite(slope_min, 0), finite(slope_max, 90), @max(finite(slope_blend, 0), 0), 0 },
        .height = .{ finite(height_min, components.terrain_materials_mod.lowest), finite(height_max, components.terrain_materials_mod.highest), @max(finite(height_blend, 0), 0), finite(normal_strength, 1) },
    };
    pictures.* = .{ .color = material.maps.base_color, .normal = if (normal_strength != 0) material.maps.normal else null };
}

/// Let go of the grounds of terrains no longer drawn with materials.
fn pruneGrounds(self: *WorldRenderer) void {
    while (true) {
        var stale: ?Entity = null;
        var entries = self.grounds.iterator();
        while (entries.next()) |entry| if (entry.value_ptr.*.seen != self.frame_index) {
            stale = entry.key_ptr.*;
            break;
        };
        const entity = stale orelse return;
        const removed = self.grounds.fetchRemove(entity).?;
        removed.value.deinit();
        self.allocator.destroy(removed.value);
    }
}

/// Have every procedural world build what this camera wants of it: a still
/// picture is complete.
fn streamChunks(self: *WorldRenderer, world: *const World, camera_pos: Vec) void {
    const registry = self.chunk_source orelse return;
    var instances = registry.iterator();
    while (instances.next()) |entry| {
        const instance = entry.*;
        const entity = instance.entity;
        if (!world.isAlive(entity)) continue;
        const local = zm.mul(math.vec4(camera_pos[0], camera_pos[1], camera_pos[2], 1), zm.inverse(self.world_matrices.worldOf(entity)));
        instance.world.update(.{ local[0], local[1], local[2] }) catch |err| {
            log.warn("entity {d}: chunk streaming failed ({s})", .{ entity, @errorName(err) });
            continue;
        };
        instance.world.flush() catch |err| log.warn("entity {d}: chunk build failed ({s})", .{ entity, @errorName(err) });
    }
}

/// Every visible chunk of every `Planet` / `TerrainVolume` in
/// `chunk_source` becomes one draw per part — the biome's material, the
/// entity's world matrix, the component's shadow flags — uploaded when the
/// chunk's version changed and kept otherwise (docs/PROCGEN.md → "Drawing").
pub fn collectChunks(self: *WorldRenderer, world: *const World, camera_pos: Vec) !void {
    const registry = self.chunk_source orelse return;
    const began = self.work.begin(registry.count() != 0);
    defer self.work.end(.drawn_ground, began);
    var instances = registry.iterator();
    while (instances.next()) |entry| {
        const instance = entry.*;
        const entity = instance.entity;
        if (!world.isAlive(entity)) continue;
        const model = self.world_matrices.worldOf(entity);
        // One set into a landscape is its ground.
        const look: ?*const height_window.Look = if (instance.window != null) self.window_looks.getPtr(instance.terrain) else null;
        const flags = InstanceData.Flags{ .receive_shadows = instance.receive_shadows, .receiver = self.receiverOf(entity, true) };
        const previous = self.previousWorld(entity, model);
        self.draw_scene_group = self.probeGroupFor(model);
        for (instance.world.visibleChunks()) |key| {
            const chunk = instance.world.chunkAt(key) orelse continue;
            // In a game of 1.0.0 it may be the ground before it that one sees there.
            const ground = instance.groundAt(key);
            const drawn_chunk = if (ground == instance) chunk else ground.world.chunkAt(key) orelse chunk;
            const mesh = drawn_chunk.drawn() orelse continue;
            for (mesh.parts, 0..) |part, part_index| {
                const buffer_key = ChunkBufferKey{ .entity = entity, .chunk = key.pack(), .part = @intCast(@min(part_index, 255)) };
                var slot = try self.chunk_buffers.getOrPut(self.allocator, buffer_key);
                if (slot.found_existing and (slot.value_ptr.version != drawn_chunk.drawnVersion() or slot.value_ptr.serial != ground.serial)) {
                    slot.value_ptr.buffer.deinit();
                    slot.found_existing = false;
                }
                if (!slot.found_existing) {
                    errdefer _ = self.chunk_buffers.remove(buffer_key);
                    var view = mesh.partView(part);
                    const placed: ?[]mesh_mod.Vertex = if (instance.window) |window| try height_window.verticesOf(self.allocator, window, mesh) else null;
                    defer if (placed) |vertices| self.allocator.free(vertices);
                    if (placed) |vertices| view.vertices = vertices;
                    slot.value_ptr.* = .{
                        .serial = ground.serial,
                        .version = drawn_chunk.drawnVersion(),
                        .material = part.material,
                        .buffer = self.pipeline.uploadMesh(view),
                        .bounds = culling.boxOfVertices(view.vertices),
                        .seen = self.frame_index,
                    };
                    slot.value_ptr.buffer.uv_density[0] = uv_density.of(view.vertices, view.indices);
                    self.chunk_uploads_total +|= 1;
                }
                slot.value_ptr.seen = self.frame_index;
                const untouched = instance.window != null and slot.value_ptr.material == height_window.map_biome;
                const name = instance.materialFor(slot.value_ptr.material);
                const material = if (look) |seen| seen.materialOf(if (untouched) null else name) else plain: {
                    const choice = self.materialChoice(name);
                    break :plain self.resolveMaterial(choice.material, choice.texture, self.materialFileFor(name), choice.filter);
                };
                if (try self.pushDraw(&slot.value_ptr.buffer, model, previous, material, flags, instance.cast_shadows, camera_pos, null, 0, slot.value_ptr.bounds) == .drawn) {
                    self.noteHeaviest(entity, meshTriangles(slot.value_ptr.buffer));
                }
            }
            // The chunk's scatter (docs/PROCGEN.md → "Scattering"): one
            // primitive per instance, batched with its equals.
            for (chunk.scatter) |placed| {
                const rule = &instance.graph.scatter[placed.rule];
                try self.pushPlaced(rule.meshName(), rule.materialName(), placedMatrix(placed.axis_x, placed.axis_y, placed.axis_z, placed.position), model, previous, flags, instance.cast_shadows, camera_pos);
            }
        }
        // The structures placed by rule (docs/PROCGEN.md → "Structures by
        // rule"): every piece a primitive in the world's frame.
        if (instance.world.structures) |*placed_structures| {
            if (instance.world.tileset) |tileset| {
                for (placed_structures.pieces) |piece| {
                    const tile_piece = &tileset.tiles[piece.tile].pieces[piece.piece];
                    try self.pushPlaced(tile_piece.meshName(), tile_piece.materialName(), placedMatrix(piece.axis_x, piece.axis_y, piece.axis_z, piece.position), model, previous, flags, instance.cast_shadows, camera_pos);
                }
            }
        }
    }
    self.draw_scene_group = null;
    self.pruneChunkBuffers();
}

/// One primitive placed in a procedural world's frame (a scatter
/// instance, a ruin's piece): `local` the instance's matrix in the
/// world's local space, `model` the world entity's.
pub fn pushPlaced(self: *WorldRenderer, mesh_name: []const u8, material_name: []const u8, local: Mat, model: Mat, previous: Mat, flags: InstanceData.Flags, cast_shadows: bool, camera_pos: Vec) !void {
    const primitive = Primitive.fromName(mesh_name) orelse return;
    const mesh = try self.meshBuffer(primitive);
    const name = if (material_name.len > 0) material_name else "white";
    const choice = self.materialChoice(name);
    const material = self.resolveMaterial(choice.material, choice.texture, self.materialFileFor(name), choice.filter);
    _ = try self.pushDraw(mesh, math.mul(local, model), math.mul(local, previous), material, flags, cast_shadows, camera_pos, null, 0, self.mesh_bounds[@backingInt(primitive)]);
}

/// Drop every chunk part not drawn this frame: its chunk was rebuilt,
/// evicted, or its instance is gone.
pub fn pruneChunkBuffers(self: *WorldRenderer) void {
    var stale: std.ArrayList(ChunkBufferKey) = .empty;
    defer stale.deinit(self.allocator);
    var entries = self.chunk_buffers.iterator();
    while (entries.next()) |entry| {
        if (entry.value_ptr.seen == self.frame_index) continue;
        stale.append(self.allocator, entry.key_ptr.*) catch break;
    }
    for (stale.items) |key| {
        if (self.chunk_buffers.fetchRemove(key)) |removed| {
            self.chunk_drops_total +%= 1;
            var value = removed.value;
            value.buffer.deinit();
        }
    }
}

/// Release every chunk part (renderer teardown).
pub fn dropChunkBuffers(self: *WorldRenderer) void {
    var buffers = self.chunk_buffers.valueIterator();
    while (buffers.next()) |buffer| buffer.buffer.deinit();
    self.chunk_buffers.clearRetainingCapacity();
}

/// Every `Water` becomes one draw of its grid, the three waves of
/// `components.water_mod` summed at this frame's clock — rewritten only
/// when the clock or the water changed, so a stopped scene's water costs
/// nothing (docs/RENDERING.md → "Terrain and water").
pub fn collectWaters(self: *WorldRenderer, world: *const World, camera_pos: Vec) !void {
    const began = self.work.begin(world.entitiesWith(components.Water).len != 0);
    defer self.work.end(.waves, began);
    // A frame that waits for its textures is collected more than once.
    if (self.downfall) |*state| state.waters.clearRetainingCapacity();
    self.looks.list.clearRetainingCapacity();
    self.looks.under = null;
    for (world.entitiesWith(components.Water)) |entity| {
        const water = world.getComponent(entity, components.Water) orelse continue;
        const resolution = std.math.clamp(water.resolution, 2, 256);
        var slot = try self.water_meshes.getOrPut(self.allocator, entity);
        if (slot.found_existing and slot.value_ptr.resolution != resolution) {
            self.dropWater(slot.value_ptr);
            slot.found_existing = false;
        }
        if (!slot.found_existing) {
            slot.value_ptr.* = self.buildWater(resolution) catch |err| {
                _ = self.water_meshes.remove(entity);
                return err;
            };
        }
        const mesh = slot.value_ptr;
        mesh.seen = self.frame_index;
        const written = [8]u32{
            @bitCast(water.size[0]),     @bitCast(water.size[1]),
            @bitCast(water.wave_height), @bitCast(water.wave_length),
            @bitCast(water.wave_speed),  @bitCast(water.direction),
            @bitCast(self.frame_time),   resolution,
        };
        const key = world_motion.ShapeKey{ .shape = .water, .entity = entity };
        // Water one sees into is drawn pixel by pixel, and its grid is only for a
        // probe's picture and for the map of what falls: here it is the box its
        // surface lies in.
        const sees_into = water.isDeep() and !self.capturing;
        // While its shaders are made a window goes on with its grid, as water one doesn't
        // see into, and that is under it still as it comes.
        const deep = sees_into and world_water.isReady(self, water, mesh.look);
        const flat = !deep or world_water.isOnItsWay(self, mesh.look);
        const falls_on = deep and world_downfall.takesWater(self);
        if ((flat or falls_on) and !std.mem.eql(u32, &written, &mesh.written)) {
            if (flat) self.motion.rewrite(self, key, &mesh.buffer.vertex_buffer, mesh.buffer.vertex_count);
            self.writeWater(mesh, water, resolution);
            mesh.written = written;
        }
        mesh.bounds = waterBounds(water);
        const params = InstanceData.Material{
            .albedo = math.vec4(water.color[0], water.color[1], water.color[2], 1),
            .alpha = std.math.clamp(finite(water.color[3], 1), 0.0, 1.0),
            .roughness = std.math.clamp(finite(water.roughness, 0.08), 0.0, 1.0),
            .metallic = 0,
        };
        var material = self.resolveMaterial(params, null, world.getComponent(entity, components.MaterialComponent), .linear);
        if (sees_into) try world_water.dress(self, &mesh.look, &material, deep);
        const placed = self.world_matrices.worldOf(entity);
        var model = placed;
        // The tide is in metres, and not in the entity's own.
        const tide = water.tideAt(self.frame_time);
        if (tide != 0) model[3] += math.normalize3(model[1]) * @as(math.Vec, @splat(tide));
        self.draw_scene_group = self.probeGroupFor(model);
        if (material.isTranslucent()) try world_downfall.addWater(self, &mesh.buffer, model, material);
        // The waves are vertex motion no model matrix carries: the motion
        // vectors read them out of the last frame's grid.
        mesh.buffer.previous_vertex_buffer = self.motion.shapeBefore(self, key, mesh.buffer.vertex_count);
        if (try self.pushDraw(&mesh.buffer, model, self.previousWorld(entity, model), material, .{}, true, camera_pos, null, 0, mesh.bounds) == .drawn) {
            self.noteHeaviest(entity, meshTriangles(mesh.buffer));
            if (deep and material.isTranslucent()) {
                try world_water.note(self, &mesh.look, world, entity, placed, material.params.albedo, camera_pos, true);
            } else if (sees_into and !deep) try world_water.noteFlat(self, water, &mesh.look);
        } else if (deep) try world_water.note(self, &mesh.look, world, entity, placed, material.params.albedo, camera_pos, false);
    }
    self.pruneMeshes(WaterMesh, &self.water_meshes);
}

/// The box that holds the surface of `water`, in its entity's frame.
fn waterBounds(water: *const components.Water) culling.Box {
    const under, const over = world_water.reachOf(water);
    const half_x = @abs(finite(water.size[0], 1)) * 0.5;
    const half_z = @abs(finite(water.size[1], 1)) * 0.5;
    return .{ .min = .{ -half_x, -under, -half_z }, .max = .{ half_x, over, half_z } };
}

/// A water grid's buffers at `resolution`, flat until `writeWater`.
pub fn buildWater(self: *WorldRenderer, resolution: u32) !WaterMesh {
    const count = @as(usize, resolution) * resolution;
    const vertices = try self.allocator.alloc(mesh_mod.Vertex, count);
    errdefer self.allocator.free(vertices);
    @memset(vertices, mesh_mod.Vertex.new(math.vec3(0, 0, 0), math.vec3(0, 1, 0), math.vec2(0, 0)));
    const indices = try self.allocator.alloc(u32, @as(usize, resolution - 1) * (resolution - 1) * 6);
    defer self.allocator.free(indices);
    var cursor: usize = 0;
    for (0..resolution - 1) |row| {
        for (0..resolution - 1) |col| {
            // Counter-clockwise seen from above: the winding contract.
            const top_left: u32 = @intCast(row * resolution + col);
            const bottom_left = top_left + resolution;
            indices[cursor..][0..6].* = .{ top_left, bottom_left, top_left + 1, top_left + 1, bottom_left, bottom_left + 1 };
            cursor += 6;
        }
    }
    const cpu = struct { vertices: []const mesh_mod.Vertex, indices: []const u32 }{ .vertices = vertices, .indices = indices };
    return .{
        .resolution = resolution,
        .buffer = self.pipeline.uploadMesh(&cpu),
        .vertices = vertices,
        // Never a real state: the first frame always writes.
        .written = @splat(std.math.maxInt(u32)),
        .bounds = .{ .min = .{ 0, 0, 0 }, .max = .{ 0, 0, 0 } },
        .seen = self.frame_index,
    };
}

/// Sum the waves over the grid at this frame's clock and upload it.
pub fn writeWater(self: *WorldRenderer, mesh: *WaterMesh, water: *const components.Water, resolution: u32) void {
    const waves = components.water_mod.waves(.library, water);
    const span_x = finite(water.size[0], 1);
    const span_z = finite(water.size[1], 1);
    const last: f32 = @floatFromInt(resolution - 1);
    for (0..resolution) |row| {
        for (0..resolution) |col| {
            const u = @as(f32, @floatFromInt(col)) / last;
            const v = @as(f32, @floatFromInt(row)) / last;
            const x = (u - 0.5) * span_x;
            const z = (v - 0.5) * span_z;
            const sample = components.water_mod.surfaceAt(.library, &waves, x, z, self.frame_time);
            mesh.vertices[row * resolution + col] = mesh_mod.Vertex.new(
                math.vec3(x, sample.height, z),
                math.vec3(sample.normal[0], sample.normal[1], sample.normal[2]),
                math.vec2(u, v),
            );
        }
    }
    const bytes = std.mem.sliceAsBytes(mesh.vertices);
    wgpu.wgpuQueueWriteBuffer(self.queue, mesh.buffer.vertex_buffer, 0, bytes.ptr, bytes.len);
}

pub fn dropWater(self: *WorldRenderer, mesh: *WaterMesh) void {
    mesh.deinit(self.allocator);
}

/// Drop every kept terrain mesh or water grid not seen this frame (its
/// entity lost the component, or the scene was replaced).
pub fn pruneMeshes(self: *WorldRenderer, comptime T: type, map: *std.AutoHashMapUnmanaged(Entity, T)) void {
    var stale: [16]Entity = undefined;
    while (true) {
        var count: usize = 0;
        var iter = map.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.seen == self.frame_index) continue;
            stale[count] = entry.key_ptr.*;
            count += 1;
            if (count == stale.len) break;
        }
        if (count == 0) return;
        for (stale[0..count]) |entity| {
            if (map.fetchRemove(entity)) |removed| {
                var value = removed.value;
                if (T == WaterMesh) self.dropWater(&value) else value.buffer.deinit();
            }
        }
    }
}

/// Release every terrain mesh and water grid (renderer teardown).
pub fn dropTerrainAndWater(self: *WorldRenderer) void {
    var terrains = self.terrain_meshes.valueIterator();
    while (terrains.next()) |mesh| mesh.buffer.deinit();
    self.terrain_meshes.clearRetainingCapacity();
    self.height_terrains.deinit(self.allocator);
    var grounds = self.grounds.valueIterator();
    while (grounds.next()) |ground| {
        ground.*.deinit();
        self.allocator.destroy(ground.*);
    }
    self.grounds.clearAndFree(self.allocator);
    self.window_looks.deinit(self.allocator);
    self.height_scatter.deinit(self.allocator);
    dropWaters(self, self.allocator);
}

/// Release every water grid of a line of frames: the renderer's own, or a
/// `frame_past.FramePast`.
pub fn dropWaters(line: anytype, allocator: std.mem.Allocator) void {
    var waters = line.water_meshes.valueIterator();
    while (waters.next()) |mesh| mesh.deinit(allocator);
    line.water_meshes.clearRetainingCapacity();
}

/// Whether the ground is drawn through its material's own shader.
fn hasShader(self: *const WorldRenderer, overrides: ?*const components.MaterialComponent) bool {
    const authored = overrides orelse return false;
    return self.shades_all and authored.getShader().len > 0;
}
