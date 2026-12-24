//! Live cloth meshes in the frame: uploads each simulated `Cloth` entity's
//! world-space `render_vertices` in place via `wgpuQueueWriteBuffer` whenever
//! the simulation steps, with zero per-frame GPU buffer reallocation.
//! Methods of `WorldRenderer`, re-declared there.
const std = @import("std");
const wgpu = @import("wgpu");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const components = @import("../components/mod.zig");
const cloth_mod = @import("../cloth/cloth.zig");
const gpu_types = @import("gpu_types.zig");
const forward = @import("forward_pipeline.zig");
const mesh_mod = @import("../scene/mesh/mesh.zig");
const culling = @import("culling.zig");

const Vec = math.Vec;
const InstanceData = gpu_types.InstanceData;
const world_renderer = @import("world_renderer.zig");
const world_instances = @import("world_instances.zig");
const world_motion = @import("world_motion.zig");
const WorldRenderer = world_renderer.WorldRenderer;
const meshTriangles = world_instances.meshTriangles;

/// One `Cloth` entity's GPU vertex/index buffers, updated in place each tick.
pub const ClothMesh = struct {
    topology_version: u64,
    written_version: u64,
    written_alpha: f32,
    vertex_count: usize,
    index_count: usize,
    buffer: forward.MeshBuffer,
    seen: u64,
};

/// Collect every simulated `Cloth` entity (`cloth.Handle`), updating its GPU
/// vertex buffer in place when `sim.version` or `smooth_motion` presentation
/// `alpha` changes, keeping cloth strictly synchronized with interpolated limbs
/// at any display refresh rate. One that is out of the picture, its shadow with
/// it, is simulated by the tick as ever and keeps its buffer, but nothing is
/// written into it until it is seen again (docs/CLOTH.md).
pub fn collectCloths(self: *WorldRenderer, world: *const World, camera_pos: Vec) !void {
    const began = self.work.begin(world.entitiesWith(cloth_mod.Handle).len != 0);
    defer self.work.end(.drawn_cloth, began);
    const pres_alpha: f32 = if (self.presentation) |pres| std.math.clamp(pres.alpha, 0.0, 1.0) else 1.0;
    const use_interp = self.presentation != null and pres_alpha < 0.9999;

    for (world.entitiesWith(cloth_mod.Handle)) |entity| {
        const cloth_comp = world.getComponent(entity, components.Cloth) orelse continue;
        if (!cloth_comp.enabled) continue;
        const handle = world.getComponent(entity, cloth_mod.Handle) orelse continue;
        const instance = handle.instance;
        const sim = &instance.sim;
        const vertices = sim.render_vertices;
        const indices = sim.topology.indices;
        if (vertices.len < 3 or indices.len < 3) continue;

        const choice = self.materialChoice(cloth_comp.getMaterial());
        const overrides = world.getComponent(entity, components.MaterialComponent) orelse self.materialFileFor(cloth_comp.getMaterial());
        var material = self.resolveMaterial(choice.material, choice.texture, overrides, choice.filter);
        if (cloth_comp.double_sided) material.double_sided = true;
        const identity = math.identity();
        var bounds = culling.Box{ .min = sim.bounds.min, .max = sim.bounds.max };
        // Drawn between the last step's two ends, it is in the box of both.
        if (use_interp) if (culling.boxOfVertices(sim.prev_render_vertices)) |before| {
            for (0..3) |axis| {
                bounds.min[axis] = @min(bounds.min[axis], before.min[axis]);
                bounds.max[axis] = @max(bounds.max[axis], before.max[axis]);
            }
        };
        if (self.isUnseen(bounds, identity, cloth_comp.cast_shadows and !material.isTranslucent() and !material.params.unlit)) {
            if (self.cloth_meshes.getPtr(entity)) |kept| {
                kept.seen = self.frame_index;
                // Its textures keep the levels it would need where it hangs.
                self.askTextures(&kept.buffer, &material, identity, bounds, false);
            }
            self.motion.noteUnseen(self, .{ .shape = .cloth, .entity = entity });
            continue;
        }

        const upload_verts: []const mesh_mod.Vertex = if (use_interp) blk: {
            try self.cloth_interp_scratch.resize(self.allocator, vertices.len);
            sim.interpolateRenderVertices(pres_alpha, self.cloth_interp_scratch.items);
            break :blk self.cloth_interp_scratch.items;
        } else vertices;

        var slot = try self.cloth_meshes.getOrPut(self.allocator, entity);
        const topology_changed = slot.found_existing and
            (slot.value_ptr.topology_version != instance.topology_version or
                slot.value_ptr.vertex_count != vertices.len or
                slot.value_ptr.index_count != indices.len);
        if (topology_changed) {
            slot.value_ptr.buffer.deinit();
            slot.found_existing = false;
        }
        const target_alpha: f32 = if (use_interp) pres_alpha else 1.0;
        const key = world_motion.ShapeKey{ .shape = .cloth, .entity = entity };
        if (!slot.found_existing) {
            const cpu = struct { vertices: []const mesh_mod.Vertex, indices: []const u32 }{
                .vertices = upload_verts,
                .indices = indices,
            };
            slot.value_ptr.* = .{
                .topology_version = instance.topology_version,
                .written_version = sim.version,
                .written_alpha = target_alpha,
                .vertex_count = vertices.len,
                .index_count = indices.len,
                .buffer = self.pipeline.uploadMesh(&cpu),
                .seen = self.frame_index,
            };
        } else if (slot.value_ptr.written_version != sim.version or slot.value_ptr.written_alpha != target_alpha) {
            self.motion.rewrite(self, key, &slot.value_ptr.buffer.vertex_buffer, slot.value_ptr.buffer.vertex_count);
            const bytes = std.mem.sliceAsBytes(upload_verts);
            wgpu.wgpuQueueWriteBuffer(self.queue, slot.value_ptr.buffer.vertex_buffer, 0, bytes.ptr, bytes.len);
            slot.value_ptr.written_version = sim.version;
            slot.value_ptr.written_alpha = target_alpha;
        }
        slot.value_ptr.seen = self.frame_index;
        // Its vertices are in the world: what they were on the last frame is all
        // its motion.
        slot.value_ptr.buffer.previous_vertex_buffer = self.motion.shapeBefore(self, key, slot.value_ptr.buffer.vertex_count);
        self.noteShown(entity);

        const flags = InstanceData.Flags{ .receive_shadows = cloth_comp.receive_shadows, .receiver = self.receiverOf(entity, true) };
        self.draw_scene_group = self.probeGroupFor(self.world_matrices.worldOf(entity));
        if (try self.pushDraw(&slot.value_ptr.buffer, identity, identity, material, flags, cloth_comp.cast_shadows, camera_pos, null, 0, bounds) == .drawn) {
            self.noteHeaviest(entity, meshTriangles(slot.value_ptr.buffer));
        }
    }
    self.pruneClothMeshes();
}

/// Release cloth GPU buffers whose entities are no longer drawn this frame.
pub fn pruneClothMeshes(self: *WorldRenderer) void {
    var stale: [16]Entity = undefined;
    while (true) {
        var count: usize = 0;
        var iter = self.cloth_meshes.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.seen == self.frame_index) continue;
            stale[count] = entry.key_ptr.*;
            count += 1;
            if (count == stale.len) break;
        }
        if (count == 0) return;
        for (stale[0..count]) |entity| {
            if (self.cloth_meshes.fetchRemove(entity)) |removed| {
                var value = removed.value;
                value.buffer.deinit();
            }
        }
    }
}

/// Release every cloth GPU buffer of a line of frames: the renderer's own, or a
/// `frame_past.FramePast`.
pub fn dropCloths(line: anytype) void {
    var iter = line.cloth_meshes.valueIterator();
    while (iter.next()) |mesh| mesh.buffer.deinit();
    line.cloth_meshes.clearRetainingCapacity();
}
