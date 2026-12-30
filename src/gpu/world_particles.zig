//! Particles in the frame: CPU emitters' billboards and mesh particles,
//! GPU-simulated emitters, ribbon strips, each run sorted by depth and
//! cross-sorted among the translucent meshes (docs/RENDERING.md -> "Particles").
//! Methods of `WorldRenderer`, re-declared there.

const std = @import("std");
const wgpu = @import("wgpu");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const gpu_types = @import("gpu_types.zig");
const forward = @import("forward_pipeline.zig");
const smooth_motion = @import("../scene/smooth_motion.zig");
const asset_cache = @import("../assets/cache.zig");
const asset_path = @import("../assets/asset_path.zig");
const texture_mod = @import("../assets/texture.zig");
const particles = @import("../particles/particles.zig");
const crowd_draw_mod = @import("crowd_draw.zig");
const particle_pipeline_mod = @import("particle_pipeline.zig");
const small_particles_mod = @import("small_particles.zig");
const FrameSize = @import("render_scale.zig").FrameSize;
const velocity_pass_mod = @import("velocity_pass.zig");
const culling = @import("culling.zig");
const transparency = @import("transparency.zig");
const world_water = @import("world_water.zig");
const GpuLight = @import("../scene/light/light.zig").GpuLight;
const Vec = math.Vec;
const Mat = math.Mat;
const InstanceData = gpu_types.InstanceData;
const Texture = asset_cache.Texture;
const log = @import("../util/log.zig").scoped(.render);

const world_renderer = @import("world_renderer.zig");
const world_materials = @import("world_materials.zig");
const Primitive = world_renderer.Primitive;
const WorldRenderer = world_renderer.WorldRenderer;
const default_roughness = world_materials.default_roughness;
const ResolvedMaterial = world_materials.ResolvedMaterial;

/// One particle pass over emitter draws `[range.start, range.end)` (in
/// the plan's order); nothing at all for an empty range. `leaves_small`: the small
/// particles are `renderSmallParticles`'.
pub fn renderParticles(self: *WorldRenderer, color_view: wgpu.WGPUTextureView, range: transparency.Range, hdr: bool, leaves_small: bool) void {
    if (range.end <= range.start) return;
    const began = self.work.begin(true);
    defer self.work.end(.drawn_particles, began);
    self.particle_pipeline.render(
        self.pipeline.scene_bind_group,
        color_view,
        self.pipeline.depth_view,
        self.particle_instance_buffer,
        self.strip_buffer,
        self.particle_draws.items[range.start..range.end],
        hdr,
        if (leaves_small) smallParticles(self) else null,
    );
}

fn smallParticles(self: *WorldRenderer) *small_particles_mod.SmallParticles {
    if (self.small_particles == null) self.small_particles = small_particles_mod.SmallParticles.init(self.device, self.queue);
    return &self.small_particles.?;
}

/// The small particles of the same draws, onto the whole picture `target`
/// (`small_particles.zig`).
pub fn renderSmallParticles(self: *WorldRenderer, target: wgpu.WGPUTextureView, light: bool, range: transparency.Range, size: FrameSize, jitter: [2]f32) void {
    if (range.end <= range.start) return;
    const began = self.work.begin(true);
    defer self.work.end(.drawn_particles, began);
    smallParticles(self).render(&self.particle_pipeline, .{
        .target = target,
        .light = light,
        .scene = self.pipeline.scene_bind_group,
        .depth = self.pipeline.depth_view,
        .size = size,
        .jitter = jitter,
        .instances = self.particle_instance_buffer,
        .draws = self.particle_draws.items[range.start..range.end],
    });
}

/// **Mesh particles** (`ParticleEmitter.render = mesh`): every live
/// particle is a copy of the emitter's `mesh` (a primitive, empty for a
/// cube, or every primitive of a glTF file) `size` metres across, turned
/// `rotation` about `spin_axis` (or an axis of the particle's own), with
/// the colour curve as its albedo and alpha. Opaque, all of one emitter's
/// particles are ONE instanced draw per primitive of the mesh (and they
/// cast shadows); translucent, each particle is a draw of its own in the
/// sorted translucent queue, so it sorts against translucent meshes too.
pub fn collectMeshParticles(self: *WorldRenderer, world: *const World, camera_pos: Vec) !void {
    const began = self.work.begin(world.entitiesWith(components.ParticleEmitter).len != 0);
    defer self.work.end(.drawn_particles, began);
    for (world.entitiesWith(components.ParticleEmitter)) |entity| {
        const emitter = world.getComponent(entity, components.ParticleEmitter) orelse continue;
        if (emitter.render != .mesh) continue;
        const pool = world.getComponent(entity, particles.Pool) orelse continue;
        const cap = @min(emitter.max_particles, particles.max_capacity);
        if (cap == 0) continue;
        const model = self.world_matrices.worldOf(entity);
        const translucent = emitter.color_start[3] < 1 or emitter.color_end[3] < 1;
        const texture: ?*const Texture = if (emitter.getTexture().len > 0) self.assets.texture(emitter.getTexture()) else null;
        const filter: texture_mod.Filter = if (texture != null) self.assets.filterFor(emitter.getTexture()) else .linear;

        var parts_buffer: [1]MeshPart = undefined;
        const parts = try self.meshParticleParts(emitter.getMesh(), &parts_buffer) orelse continue;
        const history = self.motion.particles(self, entity, cap);
        for (parts.items) |part| {
            const first: u32 = @intCast(self.instances.items.len);
            var count: u32 = 0;
            for (pool.slots[0..cap], 0..) |particle, slot| {
                if (!particle.isAlive()) continue;
                const position = particles.worldPositionIn(particle, model, emitter.local_space);
                const life_t = std.math.clamp(particle.age / particle.lifetime, 0.0, 1.0);
                const size = math.lerpf(emitter.size_start, emitter.size_end, life_t);
                const color = math.lerp(emitter.color_start, emitter.color_end, life_t);
                const axis = particles.meshSpinAxis(emitter.spin_axis, emitter.seed, @intCast(slot));
                const placement = math.mul(
                    math.scalingV(math.splat3(size)),
                    math.mul(math.quatToMat(math.quatFromNormAxisAngle(axis, particle.rotation)), math.translationV(position)),
                );
                const params = InstanceData.Material{
                    .albedo = math.vec4(color[0], color[1], color[2], 1),
                    .alpha = color[3],
                    .roughness = default_roughness,
                };
                const material = ResolvedMaterial{ .params = params, .maps = .{ .base_color = texture }, .filter = filter };
                const matrix = math.mul(part.transform, placement);
                if (translucent) {
                    _ = try self.pushDrawWithin(part.buffer, matrix, matrix, material, .{}, false, camera_pos, null, 0, part.box, null);
                    continue;
                }
                try self.instances.append(self.allocator, InstanceData.fromMatrixWithFlags(matrix, material.params, .{}));
                if (self.velocity_frame) {
                    const before = if (history) |places| places.step(slot, particle.age, placement) else placement;
                    try self.instance_previous.append(self.allocator, velocity_pass_mod.PreviousModel.of(math.mul(part.transform, before)));
                }
                count += 1;
            }
            if (count == 0) continue;
            // Receivers with no box measured: no floor under the crowds'
            // shadows this frame (`noteReceiver`).
            self.receiver_floor = -crowd_draw_mod.unbounded;
            const material = ResolvedMaterial{ .maps = .{ .base_color = texture }, .filter = filter };
            try self.draws.append(self.allocator, .{
                .vertex_buffer = part.buffer.vertex_buffer,
                .vertex_count = part.buffer.vertex_count,
                .index_buffer = part.buffer.index_buffer,
                .index_count = part.buffer.index_count,
                .instance_buffer = self.instance_buffer,
                .instance_offset = first,
                .instance_count = count,
                .material_bind_group = self.assets.materialGroup(material.maps, material.filter),
                .cast_shadows = true,
                .alpha_cutoff = 0,
                .translucent = false,
                .double_sided = false,
                .toon = false,
                .skin_vertex_buffer = null,
                .joint_offset = 0,
            });
        }
    }
}

/// One drawable piece of a mesh particle's mesh: the GPU buffer and the
/// primitive's placement inside the model (identity for a primitive).
const MeshPart = struct {
    buffer: *const forward.MeshBuffer,
    transform: Mat,
    box: ?culling.Box,
};

/// A list of `MeshPart`s: the one primitive in `inline_part`, or every
/// primitive of a glTF file (the cache owns those buffers).
const MeshParts = struct {
    items: []const MeshPart,
};

/// The parts `mesh` names for a mesh particle: a primitive (empty is a
/// cube), or every primitive of a glTF file (`#Node` picks one). Null
/// when it names nothing drawable (logged once, like a `MeshRenderer`).
pub fn meshParticleParts(self: *WorldRenderer, mesh: []const u8, inline_part: *[1]MeshPart) !?MeshParts {
    const name = if (mesh.len == 0) "cube" else mesh;
    if (Primitive.fromName(name)) |primitive| {
        inline_part[0] = .{ .buffer = try self.meshBuffer(primitive), .transform = math.identity(), .box = self.mesh_bounds[@backingInt(primitive)] };
        return .{ .items = inline_part };
    }
    if (!asset_path.isAssetRef(name)) {
        if (!self.warned_unknown_mesh) {
            log.warn("particle mesh '{s}' is neither a primitive nor assets/<file>.glb", .{name});
            self.warned_unknown_mesh = true;
        }
        return null;
    }
    const ref = asset_path.parseRef(name);
    const asset = self.assets.mesh(ref.path) orelse return null;
    const arena = self.frame_arena.allocator();
    var parts: std.ArrayList(MeshPart) = .empty;
    for (asset.model.primitives, asset.buffers) |*primitive, *buffer| {
        if (ref.fragment) |fragment| {
            if (!std.mem.eql(u8, primitive.name, fragment)) continue;
        }
        try parts.append(arena, .{ .buffer = buffer, .transform = primitive.transform, .box = try self.primitiveBounds(primitive) });
    }
    if (parts.items.len == 0) return null;
    return .{ .items = parts.items };
}

/// Sort key for one emitter's own live particles, back-to-front, when
/// `blend == alpha` (`additive` skips the sort — order does not matter
/// for an unsorted add). Deliberately NOT the 48-byte `ParticleInstance`
/// itself: sorting this 8-byte key and then gathering once is far
/// cheaper than swapping full instances through the sort (measured on an
/// RTX 4080 SUPER: sorting instances directly cost ~8.7 ms of the ~9.5 ms
/// a dense 10k-particle alpha emitter added over baseline; the indirect
/// sort below drops that to the same ballpark as `additive`'s ~1.4 ms —
/// see docs/RENDERING.md → "Particles" → "Cost").
const SortKey = struct {
    depth: f32,
    /// Index into this emitter's own run, not into `particle_instances`.
    local_index: u32,

    fn farthestFirst(_: void, left: SortKey, right: SortKey) bool {
        return left.depth > right.depth;
    }
};

/// One emitter's contiguous run in `particle_instances`, before the
/// frame decides how the runs are ordered (`collectParticles`).
const ParticleRun = struct {
    offset: u32,
    count: u32,
    bind_group: wgpu.WGPUBindGroup,
    blend: particle_pipeline_mod.Blend,
};

/// Sort key for the cross-emitter order: every live particle of every
/// emitter, back-to-front. `index` points into `particle_instances`.
const GlobalSortKey = struct {
    depth: f32,
    index: u32,
    run: u32,

    fn farthestFirst(_: void, left: GlobalSortKey, right: GlobalSortKey) bool {
        return left.depth > right.depth;
    }
};

/// Most draws the cross-emitter particle sort may make in one frame before
/// it falls back to ordering whole emitters by mean depth (a draw costs
/// about a microsecond; see `collectParticles`).
pub const max_cross_sorted_particle_draws: usize = 256;

/// How many particle draws the last `collectParticles` made after sorting
/// ACROSS emitters (0 when the frame kept one draw per emitter) — the
/// number the cross-emitter tests read.
pub fn crossSortedParticleDraws(self: *const WorldRenderer) u32 {
    return self.particle_cross_sorted_draws;
}

/// Every entity's `ParticleEmitter` becomes a run of instances: its live
/// particles (`particles.Pool`, the hidden side-table
/// `particles/system.zig` owns — an entity that has never ticked has no
/// pool yet and is skipped). A texture-less emitter draws through
/// `ParticlePipeline`'s procedural default dot exactly like a named one
/// draws through `AssetCache` — both are just a `MaterialMaps.base_color`
/// choice, memoized by `materialGroup` either way.
///
/// **The order is across emitters** (docs/RENDERING.md → "Particles" →
/// "Sorting"): when two or more emitters have live particles and at least
/// one of them blends `alpha`, every particle of every emitter is sorted
/// back-to-front together — the far smoke of one chimney is drawn before
/// the near smoke of the other, and an `additive` spark behind the smoke
/// is covered by it — and consecutive particles that share a texture and a
/// blend are drawn as one instanced draw. Otherwise (one emitter, or only
/// additive ones) each emitter keeps its own run, sorted alone when it
/// blends `alpha`, exactly as before cross-emitter sorting existed: a
/// scene with one emitter renders byte for byte as it did.
pub fn collectParticles(self: *WorldRenderer, arena: std.mem.Allocator, world: *const World, camera_pos: Vec, lights: []const GpuLight) !void {
    const began = self.work.begin(world.entitiesWith(components.ParticleEmitter).len != 0);
    defer self.work.end(.drawn_particles, began);
    self.particle_instances.clearRetainingCapacity();
    self.particle_draws.clearRetainingCapacity();
    self.particle_cross_sorted_draws = 0;
    var runs: std.ArrayList(ParticleRun) = .empty;
    var any_alpha = false;
    const shown_lag: f32 = if (self.presentation) |view| view.lag() else 0;
    for (world.entitiesWith(components.ParticleEmitter)) |entity| {
        const emitter = world.getComponent(entity, components.ParticleEmitter) orelse continue;
        // A mesh emitter's particles went through the forward pipeline.
        if (emitter.render != .billboard) continue;
        const pool = world.getComponent(entity, particles.Pool) orelse continue;
        const cap = @min(emitter.max_particles, particles.max_capacity);
        if (cap == 0) continue;
        const model = self.world_matrices.worldOf(entity);

        const blend: particle_pipeline_mod.Blend = switch (emitter.blend) {
            .alpha => .alpha,
            .additive => .additive,
        };
        const offset: u32 = @intCast(self.particle_instances.items.len);
        var run_count: u32 = 0;
        for (pool.slots[0..cap]) |slot| {
            if (!slot.isAlive()) continue;
            // On a live frame, where the particle was at the moment the
            // frame is drawn (docs/RENDERING.md → "Smooth motion").
            const particle = if (shown_lag > 0) smooth_motion.particleAt(slot, shown_lag) orelse continue else slot;
            const world_pos = particles.worldPositionIn(particle, model, emitter.local_space);
            const life_t = std.math.clamp(particle.age / particle.lifetime, 0.0, 1.0);
            const size = math.lerpf(emitter.size_start, emitter.size_end, life_t);
            // Out of view (docs/RENDERING.md → "Culling"): the quad,
            // turned any way, cannot reach the picture.
            if (self.cull_view) |view| {
                const quad = culling.billboardBox(world_pos, size * 0.5, size * 0.5);
                if (!view.intersects(quad) or self.occludedBox(quad)) {
                    self.cull_stats.particles +|= 1;
                    continue;
                }
            }
            const color = math.lerp(emitter.color_start, emitter.color_end, life_t);
            try self.particle_instances.append(self.allocator, gpu_types.ParticleInstance.init(world_pos, size, color, particle.rotation));
            run_count += 1;
        }
        if (run_count == 0) continue;
        if (blend == .alpha) any_alpha = true;
        const maps = texture_mod.MaterialMaps{ .base_color = self.particleTexture(emitter) };
        try runs.append(arena, .{
            .offset = offset,
            .count = run_count,
            .bind_group = self.assets.materialGroup(maps, .linear),
            .blend = blend,
        });
    }
    // What whoever wades throws up (docs/RENDERING.md → "Wading").
    const drops_from: u32 = @intCast(self.particle_instances.items.len);
    const drops = try world_water.addDrops(self, lights);
    if (drops > 0) {
        any_alpha = true;
        try runs.append(arena, .{
            .offset = drops_from,
            .count = drops,
            .bind_group = self.assets.materialGroup(.{ .base_color = &self.particle_pipeline.default_dot_texture }, .linear),
            .blend = .alpha,
        });
    }
    if (runs.items.len == 0) return;

    if (runs.items.len == 1 or !any_alpha) {
        for (runs.items) |run| {
            if (run.blend == .alpha) try self.sortRun(arena, run, camera_pos);
            try self.particle_draws.append(self.allocator, .{
                .instance_offset = run.offset,
                .instance_count = run.count,
                .material_bind_group = run.bind_group,
                .blend = run.blend,
            });
        }
        return;
    }

    // Across emitters: one sort over every live particle, then one draw
    // per stretch of particles that share a texture and a blend.
    const total = self.particle_instances.items.len;
    const keys = try arena.alloc(GlobalSortKey, total);
    for (runs.items, 0..) |run, run_index| {
        for (run.offset..run.offset + run.count) |index| {
            const position = self.particle_instances.items[index].position;
            const depth = math.length3(math.vec3(position[0], position[1], position[2]) - camera_pos)[0];
            keys[index] = .{ .depth = depth, .index = @intCast(index), .run = @intCast(run_index) };
        }
    }
    std.mem.sort(GlobalSortKey, keys, {}, GlobalSortKey.farthestFirst);

    // Count the draws first: two emitters with different textures that
    // interleave closely would need a draw per particle (4,587 draws and
    // +4.8 ms for 10,200 particles, measured), so past
    // `max_cross_sorted_particle_draws` the frame orders whole emitters
    // by their mean depth instead — still back-to-front across emitters,
    // at emitter granularity.
    var draw_count: usize = 1;
    for (keys[1..], keys[0 .. total - 1]) |key, previous| {
        const run = runs.items[key.run];
        const before = runs.items[previous.run];
        if (run.bind_group != before.bind_group or run.blend != before.blend) draw_count += 1;
    }
    if (draw_count > max_cross_sorted_particle_draws) {
        try self.drawRunsByMeanDepth(arena, runs.items, keys, camera_pos);
        return;
    }

    const reordered = try arena.alloc(gpu_types.ParticleInstance, total);
    for (keys, 0..) |key, index| reordered[index] = self.particle_instances.items[key.index];
    @memcpy(self.particle_instances.items, reordered);

    var start: usize = 0;
    while (start < total) {
        const first = runs.items[keys[start].run];
        var stop = start + 1;
        while (stop < total) : (stop += 1) {
            const next = runs.items[keys[stop].run];
            if (next.bind_group != first.bind_group or next.blend != first.blend) break;
        }
        try self.particle_draws.append(self.allocator, .{
            .instance_offset = @intCast(start),
            .instance_count = @intCast(stop - start),
            .material_bind_group = first.bind_group,
            .blend = first.blend,
        });
        start = stop;
    }
    self.particle_cross_sorted_draws = @intCast(self.particle_draws.items.len);
}

/// The fallback when sorting particle by particle would cost too many
/// draws: every emitter sorted alone (alpha ones), and the emitters drawn
/// farthest first by the mean depth of their live particles.
pub fn drawRunsByMeanDepth(self: *WorldRenderer, arena: std.mem.Allocator, runs: []const ParticleRun, keys: []const GlobalSortKey, camera_pos: Vec) !void {
    const RunDepth = struct {
        depth: f32,
        run: u32,

        fn farthestFirst(_: void, left: @This(), right: @This()) bool {
            return left.depth > right.depth;
        }
    };
    const sums = try arena.alloc(f64, runs.len);
    @memset(sums, 0);
    for (keys) |key| sums[key.run] += key.depth;
    const order = try arena.alloc(RunDepth, runs.len);
    for (runs, 0..) |run, index| {
        order[index] = .{ .depth = @floatCast(sums[index] / @as(f64, @floatFromInt(run.count))), .run = @intCast(index) };
    }
    std.mem.sort(RunDepth, order, {}, RunDepth.farthestFirst);
    for (order) |entry| {
        const run = runs[entry.run];
        if (run.blend == .alpha) try self.sortRun(arena, run, camera_pos);
        try self.particle_draws.append(self.allocator, .{
            .instance_offset = run.offset,
            .instance_count = run.count,
            .material_bind_group = run.bind_group,
            .blend = run.blend,
        });
    }
}

/// Each billboard draw's distance from the camera — the centre of its
/// particles — for the transparency plan (docs/RENDERING.md →
/// "Transparency"), parallel to `particle_draws` as `collectParticles`
/// left it.
pub fn noteBillboardDepths(self: *WorldRenderer, camera_pos: Vec) void {
    self.particle_depths.clearRetainingCapacity();
    self.particle_depths.ensureTotalCapacity(self.allocator, self.particle_draws.items.len) catch return;
    for (self.particle_draws.items) |draw| {
        var centre = math.vec3(0, 0, 0);
        const run = self.particle_instances.items[draw.instance_offset..][0..draw.instance_count];
        for (run) |instance| centre += math.vec3(instance.position[0], instance.position[1], instance.position[2]);
        if (run.len > 0) centre /= math.splat(@floatFromInt(run.len));
        self.particle_depths.appendAssumeCapacity(self.looks.depthOf(centre, math.length3(centre - camera_pos)[0]));
    }
}

/// One draw per GPU-simulated emitter: every slot of its buffer as a
/// billboard instance (an empty slot collapses to nothing in `vs_gpu`),
/// its texture and blend as a CPU emitter's. Unsorted within the emitter
/// — `additive` is what a GPU emitter is for.
pub fn collectGpuParticles(self: *WorldRenderer, world: *const World, camera_pos: Vec) !void {
    const began = self.work.begin(world.entitiesWith(components.ParticleEmitter).len != 0);
    defer self.work.end(.drawn_particles, began);
    for (world.entitiesWith(components.ParticleEmitter)) |entity| {
        const emitter = world.getComponent(entity, components.ParticleEmitter) orelse continue;
        if (emitter.simulation != .gpu) continue;
        const state = self.gpu_particles.stateOf(entity) orelse continue;
        const maps = texture_mod.MaterialMaps{ .base_color = self.particleTexture(emitter) };
        try self.particle_draws.append(self.allocator, .{
            .instance_offset = 0,
            .instance_count = state.capacity,
            .material_bind_group = self.assets.materialGroup(maps, .linear),
            .blend = switch (emitter.blend) {
                .alpha => .alpha,
                .additive => .additive,
            },
            .kind = .gpu,
            .gpu_group = state.render_group,
        });
        // Placed among the translucent meshes by the emitter's own place.
        const origin = self.world_matrices.worldOf(entity)[3];
        try self.particle_depths.append(self.allocator, math.length3(math.vec3(origin[0], origin[1], origin[2]) - camera_pos)[0]);
    }
}

/// **Ribbons and trails** (`render: ribbon` / `trail`): each emitter's
/// strips as one run of vertices (`particles/ribbon.zig` builds them
/// facing the camera), one draw per emitter, appended after the billboard
/// draws and ordered among themselves farthest first by the mean depth of
/// their corners. A custom `texture` runs along the strip (u 0 at the head,
/// 1 at the tail); the default soft dot is sampled down its middle column,
/// which is its soft-edged profile.
pub fn collectStrips(self: *WorldRenderer, arena: std.mem.Allocator, world: *const World, camera_pos: Vec) !void {
    const began = self.work.begin(world.entitiesWith(components.ParticleEmitter).len != 0);
    defer self.work.end(.drawn_particles, began);
    self.strip_vertices.clearRetainingCapacity();
    const StripRun = struct {
        draw: particle_pipeline_mod.DrawCommand,
        depth: f32,

        fn farthestFirst(_: void, left: @This(), right: @This()) bool {
            return left.depth > right.depth;
        }
    };
    var runs: std.ArrayList(StripRun) = .empty;
    for (world.entitiesWith(components.ParticleEmitter)) |entity| {
        const emitter = world.getComponent(entity, components.ParticleEmitter) orelse continue;
        if (emitter.render != .ribbon and emitter.render != .trail) continue;
        const pool = world.getComponent(entity, particles.Pool) orelse continue;
        const cap = @min(emitter.max_particles, particles.max_capacity);
        if (cap == 0) continue;
        const model = self.world_matrices.worldOf(entity);
        const along = emitter.getTexture().len > 0;
        const first: u32 = @intCast(self.strip_vertices.items.len);
        switch (emitter.render) {
            .ribbon => {
                const points = try arena.alloc(particles.ribbon.Point, cap);
                const count = particles.ribbon.ribbonPoints(emitter, pool, model, points);
                try particles.ribbon.appendStrip(self.allocator, &self.strip_vertices, points[0..count], camera_pos, along);
            },
            else => {
                var buffer: [particles.ribbon.trail_points]particles.ribbon.Point = undefined;
                for (pool.slots[0..cap]) |particle| {
                    if (!particle.isAlive()) continue;
                    const points = particles.ribbon.trailPoints(emitter, particle, model, &buffer);
                    try particles.ribbon.appendStrip(self.allocator, &self.strip_vertices, points, camera_pos, along);
                }
            },
        }
        const count: u32 = @as(u32, @intCast(self.strip_vertices.items.len)) - first;
        if (count == 0) continue;
        var depth_sum: f32 = 0;
        for (self.strip_vertices.items[first..][0..count]) |corner| {
            depth_sum += math.length3(math.vec3(corner.position[0], corner.position[1], corner.position[2]) - camera_pos)[0];
        }
        const maps = texture_mod.MaterialMaps{ .base_color = self.particleTexture(emitter) };
        try runs.append(arena, .{
            .draw = .{
                .instance_offset = first,
                .instance_count = count,
                .material_bind_group = self.assets.materialGroup(maps, .linear),
                .blend = switch (emitter.blend) {
                    .alpha => .alpha,
                    .additive => .additive,
                },
                .kind = .strip,
            },
            .depth = depth_sum / @as(f32, @floatFromInt(count)),
        });
    }
    std.mem.sort(StripRun, runs.items, {}, StripRun.farthestFirst);
    // The strip pipelines are built the first frame one is drawn.
    if (runs.items.len > 0) self.particle_pipeline.ensureStrips();
    for (runs.items) |run| {
        try self.particle_draws.append(self.allocator, run.draw);
        try self.particle_depths.append(self.allocator, run.depth);
    }
}

/// Sort ONE emitter's run back-to-front in place: a small `{depth,
/// index}` key sorted and gathered once (see `SortKey`).
pub fn sortRun(self: *WorldRenderer, arena: std.mem.Allocator, run: ParticleRun, camera_pos: Vec) !void {
    const instances = self.particle_instances.items[run.offset..][0..run.count];
    const keys = try arena.alloc(SortKey, run.count);
    for (instances, 0..) |instance, index| {
        const position = math.vec3(instance.position[0], instance.position[1], instance.position[2]);
        keys[index] = .{ .depth = math.length3(position - camera_pos)[0], .local_index = @intCast(index) };
    }
    std.mem.sort(SortKey, keys, {}, SortKey.farthestFirst);
    const reordered = try arena.alloc(gpu_types.ParticleInstance, run.count);
    for (keys, 0..) |key, index| reordered[index] = instances[key.local_index];
    @memcpy(instances, reordered);
}

/// `emitter.texture` loaded through the same `AssetCache` a `MeshRenderer`
/// uses, or the pipeline's procedural soft dot when it names none (or the
/// PNG fails to load — the cache already logged that once).
pub fn particleTexture(self: *WorldRenderer, emitter: *const components.ParticleEmitter) *const Texture {
    const path = emitter.getTexture();
    if (path.len == 0) return &self.particle_pipeline.default_dot_texture;
    return self.assets.texture(path) orelse &self.particle_pipeline.default_dot_texture;
}
