//! **GPU-driven crowd drawing** (docs/SCALE.md → "Drawing"; Phase 25 part 2):
//! a crowd's rows go to the GPU once a frame, a compute pass decides what
//! every drawn instance is this frame, and the passes draw what it counted
//! through indirect draws. The CPU never walks the rows to draw them.
//!
//! Per `Crowd` entity, every frame (`CrowdDraw.prepare`):
//!
//! 1. **The rows** — the simulation's own arrays (`crowd/units.zig`: `x y z
//!    hx hz phase vx vz id` and the alive bytes) — are copied into one storage
//!    buffer, field after field, with one `wgpuQueueWriteBuffer` each: a
//!    memcpy per array, no loop over the units.
//! 2. **The cull pass** (`shaders/crowd_cull.wgsl`) runs one invocation per
//!    drawn instance — a unit, or one of its visual-only followers — places it
//!    (`crowd_place`, shared with every draw stage), and appends its number to
//!    each list it belongs in: the camera's mesh list, the impostor list past
//!    `impostor_distance`, every sun cascade whose volume its sphere meets
//!    AND whose receivers its shadow can reach (`cascadeSlabs`), the nearby
//!    page if it meets a tile, and the point/spot list. Each append counts
//!    itself into that list's indirect-args slot with an atomic.
//! 3. **The draws** are ordinary `forward.DrawCommand`s carrying an
//!    `IndirectDraw`: the main pass draws the mesh list (and the card list)
//!    with `drawIndexedIndirect` / `drawIndirect`, every shadow pass the list
//!    the cull pass filled for it.
//!
//! **Authority stays on the CPU**: nothing here writes the rows, so the
//! simulation, its digest and a replay never depend on the GPU. The followers
//! are placed from each unit's stable id, never simulated.
//!
//! The counts come back one frame late through a small readback ring
//! (`counts`); a test reads them at once with `readCountsNow`. The browser
//! build draws the same way and reads nothing back.
const std = @import("std");
const builtin = @import("builtin");
const wgpu = @import("wgpu");
const pipeline_share = @import("pipeline_share.zig");
const passes = @import("passes.zig");
const pipeline_builder = @import("pipeline_builder.zig");
const math = @import("../math/vec.zig");
const forward = @import("forward_pipeline.zig");
const gpu_types = @import("gpu_types.zig");
const shadow_system = @import("shadow_system.zig");
const constants = @import("constants.zig");
const submit = @import("submit.zig");
const sun_asks = @import("sun_asks.zig");
const compute = @import("compute.zig");
const culling = @import("culling.zig");
const crowd_motion = @import("crowd_motion.zig");
const light_depth = @import("light_depth.zig");
const depth_pyramid = @import("depth_pyramid.zig");
const units_mod = @import("../crowd/units.zig");
const simulation_mod = @import("../crowd/simulation.zig");
const footprint_mod = @import("../crowd/footprint.zig");
const gltf = @import("../assets/gltf.zig");
const vat_mod = @import("../assets/vat.zig");
const Entity = @import("../ecs/sparse_set.zig").Entity;
const GpuLight = @import("../scene/light/light.zig").GpuLight;
const Vertex = @import("../scene/mesh/mesh.zig").Vertex;
const log = @import("../util/log.zig").scoped(.render);

const Mat = math.Mat;
const Vec = math.Vec;

/// The crowd's parameters for one frame (`CrowdParams` in
/// `shaders/crowd_common.wgsl`, field for field).
pub const Params = extern struct {
    counts: [4]u32 = @splat(0),
    lists: [4]u32 = @splat(0),
    size: [4]f32 = @splat(0),
    inverse: [4]f32 = @splat(0),
    follow: [4]f32 = @splat(0),
    camera: [4]f32 = @splat(0),
    planes: [6][4]f32 = @splat(@splat(0)),
    cascade_planes: [max_cascades * 6][4]f32 = @splat(@splat(0)),
    under: Under = .{},
    spheres: [max_spheres][4]f32 = @splat(@splat(0)),
    albedo: [4]f32 = @splat(0),
    pbr: [4]f32 = @splat(0),
    emissive: [4]f32 = @splat(0),
    flags: [4]f32 = @splat(0),
    vat: [4]u32 = @splat(0),
    vat_more: [4]f32 = @splat(0),
    atlas: [4]f32 = @splat(0),
    box: [4]f32 = @splat(0),
    /// The camera's forward axis (a receiver's view depth is along it), w 1
    /// when each cascade keeps only the casters that can shadow its slice.
    slices: [4]f32 = @splat(0),
    /// The direction the sun's light travels, w the receiver floor.
    sun: [4]f32 = @splat(0),
    /// Per sun cascade: the view depths of the receivers that sample it, and
    /// how far around a receiver its sample reads (`cascadeSlabs`).
    cascade_slabs: [max_cascades][4]f32 = @splat(@splat(0)),
    /// The model's own look (`Crowd.look` = model): x 1 when every vertex
    /// wears its primitive's material, y the vec4 in the vertex animation
    /// buffer the looks start at (two a vertex, after every frame).
    look: [4]u32 = @splat(0),
    /// The attack and climb clips (`Crowd.attack_clip`, `climb_clip`): x the
    /// attack's first frame, y its frames (0: none), z the climb's first, w
    /// its frames.
    clips: [4]u32 = @splat(0),
    /// x the attackables in `attackables`, y the mid-distance mesh's
    /// vertices, z where its looks start in its own buffer, w 1 when a unit
    /// past `act_more.z` draws it.
    act: [4]u32 = @splat(0),
    /// x the attack range (0: no unit shows the attack), y how far up the
    /// pile a unit climbs before it shows the climb (0: none), z the
    /// mid-distance mesh's distance, w how far a mid-distance unit still
    /// casts its own mesh's shadow (past it, its card's quad).
    act_more: [4]f32 = @splat(0),
    /// The camera again, 1; the way to one without perspective, 0 (`math.eyeOf`).
    eye: [4]f32 = .{ 0, 0, 0, 1 },
    /// What the units attack, nearest the camera first: two vec4 each —
    /// (centre x, centre z, half x, half z; half z below 0 for a disc of
    /// radius half x) and the footprint's turn (x and z of the box's own X
    /// and Z axes: `local.x = a·dx + b·dz`, `local.z = c·dx + d·dz`).
    attackables: [max_attackables * 2][4]f32 = @splat(@splat(0)),
};

comptime {
    std.debug.assert(@sizeOf(Params) == (21 + 6 + 6 + max_cascades * 7 + max_spheres + max_attackables * 2) * 16);
}

/// The most attackables whose reach a crowd's units show their attack in,
/// the nearest the camera (a turret far off is too small to see strike).
pub const max_attackables: u32 = 32;
/// How far up the pile, in unit heights, a unit shows the climb.
pub const climb_share: f32 = 0.25;
/// How far, in mid-distance meshes' distances, a unit drawn as its mid level
/// still casts that mesh's shadow; past it, its card's quad, as a card does
/// (docs/SCALE.md -> "A mid-distance mesh"): inside the million the
/// meshes' shadows were 60 % of the frame (35.9 ms with them, 14.6 without).
pub const lod_mesh_shadow_reach: f32 = 2;

/// Sun cascades the cull pass keeps a list for (`constants.MAX_SUN_CASCADES`).
pub const max_cascades: u32 = constants.MAX_SUN_CASCADES;
/// Point and spot lights whose reach the cull pass tests: every point light
/// with a cube map and every spot with a map, at most.
pub const max_spheres: u32 = constants.MAX_SHADOW_CASTING_LIGHTS + constants.MAX_SPOT_SHADOWS;

/// The lists, in order: the camera's meshes, its cards, the mesh casters of
/// each sun cascade, the point/spot mesh casters, the card casters of each
/// sun cascade, the point/spot card casters, then the mid-distance mesh's
/// three — the camera's, each sun cascade's and the point/spot casters
/// (`SECTION_*` in the shader). A crowd with no mid-distance mesh allocates
/// only the first twelve in its main binding.
pub const section_mesh: u32 = 0;
pub const section_impostor: u32 = 1;
pub const section_cascade: u32 = 2;
pub const section_local: u32 = section_cascade + max_cascades;
pub const section_card_cascade: u32 = section_local + 1;
pub const section_card_local: u32 = section_card_cascade + max_cascades;
pub const section_lod: u32 = section_card_local + 1;
pub const section_lod_cascade: u32 = section_lod + 1;
pub const section_lod_local: u32 = section_lod_cascade + max_cascades;
/// The page has its own counts, even when its lists borrow the unused
/// fourth cascade's space. Mesh, card, then the mid-distance mesh.
const section_under: u32 = section_lod_local + 1;
const section_under_card: u32 = section_under + 1;
const section_under_lod: u32 = section_under + 2;
pub const section_count: u32 = section_under_lod + 1;
/// The sections a crowd without a mid-distance mesh lays out.
pub const sections_without_lod: u32 = section_lod;
/// Words in one indirect-args slot (an indexed draw's five).
const args_words: u32 = 5;
/// One slot per list, and one more no draw reads: its word 1 counts the
/// instances the camera's frustum kept and the occluders hid
/// (`OCCLUDED_SLOT` in the shader).
const occluded_slot: u32 = section_count;
const args_bytes: u64 = @as(u64, section_count + 1) * args_words * 4;

/// Row fields copied, in the shader's `ROW_*` order; the alive bytes follow.
/// `climb` is read by the draw alone: how far up the pile a unit stands.
const row_fields = [_][]const u8{ "x", "y", "z", "hx", "hz", "phase", "vx", "vz", "climb" };
const row_id_field: u32 = row_fields.len;
const row_state_field: u32 = row_id_field + 1;

/// The most visual-only followers one unit brings (`Crowd.followers`).
pub const max_followers: u32 = 15;
/// The most instances one crowd draws, units and followers together: the
/// placed records are 32 bytes an instance and the lists 48 (twelve sections
/// of 4), each one binding, and a storage binding may not pass 128 MiB
/// (WebGPU's default limit): 2.7 million lists are 123.6 MiB.
pub const max_drawn: u32 = 2_700_000;
/// The same with a mid-distance mesh: eighteen sections of 4 bytes, 1.86
/// million lists are 127.7 MiB.
pub const max_drawn_lod: u32 = 1_860_000;

/// Invocations per cull workgroup, and workgroups per dispatch row.
const cull_group_size: u32 = 256;
pub const cull_groups_x: u32 = 4096;
/// Impostor atlas: cells around the unit, cells from the side to above, and
/// texels per cell side.
pub const atlas_yaw_cells: u32 = 8;
pub const atlas_pitch_cells: u32 = 4;
pub const atlas_cell_texels: u32 = 64;
/// A `CardOutline` for every cell of an atlas.
const outlines_bytes: u64 = atlas_yaw_cells * atlas_pitch_cells * @sizeOf([6]f32);
/// Up to how many drawn units a crowd's cards throw the figure's own outline, cut
/// from the atlas. Past it a rectangle as large as the outline: in a dense swarm an
/// alpha test is all overdraw (docs/SCALE.md → "Impostors").
pub const cut_shadow_cap: u32 = 50_000;

/// Whether a crowd of `drawn` units, followers too, has its cards' shadows cut. One
/// that `was` keeps them until a quarter past the cap, so a crowd whose size goes
/// up and down around it doesn't change its shadows with it.
pub fn cutsShadows(was: bool, drawn: u64, cap: u32) bool {
    return drawn <= if (was) cap + cap / 4 else cap;
}

/// All four tiles of the sun's page have the same axes. Project a sphere
/// just once, then test its extents against all four translations at once.
const Under = extern struct {
    /// xyz project a point, w projects a radius (zero without a page).
    axes: [3][4]f32 = @splat(@splat(0)),
    /// One translation per tile, with depth centred on zero like x and y.
    offsets: [3][4]f32 = @splat(@splat(0)),

    fn from(page: *const shadow_system.ShadowFrameData.Under) Under {
        var result = Under{};
        const m = page.matrices[0];
        inline for (0..3) |i| {
            const axis = math.vec3(m[0][i], m[1][i], m[2][i]);
            result.axes[i] = .{ axis[0], axis[1], axis[2], math.length3(axis)[0] };
            for (page.matrices, 0..) |matrix, tile| {
                result.offsets[i][tile] = matrix[3][i] - (if (i == 2) @as(f32, 0.5) else 0);
            }
        }
        return result;
    }
};

/// This frame's view, for every crowd's cull pass (`cullFor`).
pub const Cull = struct {
    /// Off: every instance is in every list (the culling tests' reference).
    enabled: bool = true,
    /// The camera frustum, normalised planes.
    planes: [6][4]f32 = @splat(.{ 0, 0, 0, 1 }),
    camera: [3]f32 = .{ 0, 0, 0 },
    /// `Params.eye`.
    eye: [4]f32 = .{ 0, 0, 0, 1 },
    cascade_count: u32 = 0,
    cascade_planes: [max_cascades][6][4]f32 = @splat(@splat(.{ 0, 0, 0, 1 })),
    under: Under = .{},
    sphere_count: u32 = 0,
    spheres: [max_spheres][4]f32 = @splat(@splat(0)),
    /// The frame's clock (the idle clip's).
    time: f32 = 0,
    /// On: a sun cascade lists only the casters whose shadow can land on a
    /// receiver that samples it (`cascadeSlabs`). Off: every caster in the
    /// cascade's light volume (the reference the tests compare against).
    slices: bool = true,
    /// The camera's forward axis: a receiver's view depth is along it.
    forward: [3]f32 = .{ 0, 0, -1 },
    /// The direction the sun's light travels (zero: no sun).
    light: [3]f32 = .{ 0, 0, 0 },
    /// The lowest point any receiver of this frame has (`WorldRenderer`
    /// sets it once every other draw is collected): no shadow travels past
    /// it. `-unbounded` when it is not known.
    floor: f32 = -unbounded,
    /// Per cascade: `cascadeSlabs`.
    cascade_slabs: [max_cascades][4]f32 = @splat(.{ -unbounded, unbounded, 0, 0 }),
};

/// A distance no scene reaches: an open end of a slab, an unknown floor.
/// Finite, so the shader's products never meet an infinity times a zero.
pub const unbounded: f32 = 1e30;

/// How far around a receiver its sun-shadow lookup reads, in texels of the
/// cascade it reads (`pbr.wgsl`'s `sample_cascade`): the 1.5-texel normal
/// offset, then the tent's ±1 texel and the comparison sampler's bilinear
/// footprint on both axes (2√2) — 4.33, rounded up.
const footprint_texels: f32 = 5;
/// The same with contact-hardening shadows: the blocker search and the
/// filter reach 64 texels on each axis (`PCSS_MAX_TEXELS`), plus the
/// bilinear texel: 1.5 + 65√2 = 93.4, rounded up.
const pcss_footprint_texels: f32 = 95;

/// Room for float error in a receiver's view depth (`pbr.wgsl` works it out
/// per fragment from the interpolated position).
fn depthSlack(depth: f32) f32 {
    return 0.05 + @abs(depth) * 1e-4;
}

/// **Which receivers sample each sun cascade** (docs/SCALE.md → "Drawing"):
/// per cascade, the view depths `pbr.wgsl`'s `sample_sun_shadow_tent` reads it at
/// — its own slice, from where the cascade before it starts fading into it
/// (the blend band) to its split — and, in metres, how far around a receiver
/// that lookup reads (`footprint_texels`). One cascade reads at every depth.
/// `x` near, `y` far, `z` the footprint.
pub fn cascadeSlabs(frame: *const shadow_system.ShadowFrameData) [max_cascades][4]f32 {
    var slabs: [max_cascades][4]f32 = @splat(.{ -unbounded, unbounded, 0, 0 });
    const count = @min(frame.cascade_count, max_cascades);
    const texels = if (frame.sun_penumbra > 0) pcss_footprint_texels else footprint_texels;
    for (0..count) |index| {
        var near = -unbounded;
        var far = unbounded;
        if (count > 1) {
            const split = frame.cascade_splits[index];
            far = split + depthSlack(split);
            if (index > 0) {
                // The shader's band: a share of the cascade before, measured
                // from the split before that (0 for the first).
                const end = frame.cascade_splits[index - 1];
                const start = if (index > 1) frame.cascade_splits[index - 2] else 0;
                const band_start = end - frame.cascade_blend * (end - start);
                near = band_start - depthSlack(band_start);
            }
        }
        slabs[index] = .{ near, far, frame.cascades[index].texel_world * texels + 0.01, 0 };
    }
    return slabs;
}

/// The cull volumes of one frame: the camera frustum from the very
/// view-projection the frame draws with, the sun's cascades as the shadow
/// passes will draw them, and the reach of every point light with a cube map
/// and every spot with a map.
pub fn cullFor(view_proj: Mat, camera: Vec, frame: *const shadow_system.ShadowFrameData, lights: []const GpuLight, time: f32, enabled: bool) Cull {
    var cull = Cull{ .enabled = enabled, .camera = .{ camera[0], camera[1], camera[2] }, .eye = math.eyeOf(view_proj, camera), .time = time };
    cull.planes = normalizedPlanes(culling.Frustum.fromViewProj(view_proj));
    if (frame.has_directional) {
        cull.cascade_count = @min(frame.cascade_count, max_cascades);
        for (frame.cascades[0..cull.cascade_count], 0..) |cascade, index| {
            cull.cascade_planes[index] = normalizedPlanes(culling.Frustum.fromViewProj(cascade.view_proj));
        }
        cull.cascade_slabs = cascadeSlabs(frame);
        if (frame.under) |*page| cull.under = .from(page);
        cull.forward = .{ frame.camera_forward[0], frame.camera_forward[1], frame.camera_forward[2] };
        // The orthographic depth grows the way the light travels.
        const depth_row = frame.cascades[0].view_proj;
        const travel = math.normalize3(math.vec3(depth_row[0][2], depth_row[1][2], depth_row[2][2]));
        if (std.math.isFinite(travel[0]) and std.math.isFinite(travel[1]) and std.math.isFinite(travel[2])) {
            cull.light = .{ travel[0], travel[1], travel[2] };
        }
    }
    for (frame.local_shadows[0..@min(frame.local_shadow_count, constants.MAX_SHADOW_CASTING_LIGHTS)]) |local| {
        if (local.light_index >= lights.len) continue;
        const light = lights[local.light_index];
        cull.spheres[cull.sphere_count] = .{ light.pos_x, light.pos_y, light.pos_z, @max(local.range, 0.2) };
        cull.sphere_count += 1;
    }
    for (frame.spot_shadows[0..@min(frame.spot_shadow_count, constants.MAX_SPOT_SHADOWS)]) |spot| {
        if (spot.light_index >= lights.len) continue;
        const light = lights[spot.light_index];
        cull.spheres[cull.sphere_count] = .{ light.pos_x, light.pos_y, light.pos_z, spot.far };
        cull.sphere_count += 1;
    }
    return cull;
}

/// Planes scaled to a unit normal, so a sphere test is one dot product. A
/// degenerate plane (no normal) keeps everything.
fn normalizedPlanes(frustum: culling.Frustum) [6][4]f32 {
    var out: [6][4]f32 = undefined;
    for (frustum.planes, &out) |plane, *slot| {
        const length = @sqrt(plane[0] * plane[0] + plane[1] * plane[1] + plane[2] * plane[2]);
        slot.* = if (length > 0 and std.math.isFinite(length))
            .{ plane[0] / length, plane[1] / length, plane[2] / length, plane[3] / length }
        else
            .{ 0, 0, 0, 1 };
    }
    return out;
}

/// A crowd's vertex animation on the GPU (`assets/vat.zig`, uploaded by
/// the renderer): the rest mesh to draw (uv and triangles), every baked
/// frame's positions and normals, and where its two clips are.
pub const VatGpu = struct {
    mesh: *const forward.MeshBuffer,
    frames: wgpu.WGPUBuffer,
    frames_bytes: u64,
    vertex_count: u32,
    fps: f32,
    walk_first: u32,
    walk_frames: u32,
    idle_first: u32,
    idle_frames: u32,
    /// The attack and climb clips' frames (0 frames: not baked).
    attack_first: u32 = 0,
    attack_frames: u32 = 0,
    climb_first: u32 = 0,
    climb_frames: u32 = 0,
    /// The box the walk and the idle fill, in the model's own frame: what a
    /// unit is scaled to `unit_height` by.
    bounds: culling.Box,
    /// The box every baked frame fits in — the attack rears up past the
    /// walk: what a unit is culled by. `bounds` when nothing more is baked.
    reach: ?culling.Box = null,
    /// Where every vertex's look starts in `frames`, in vec4s (`vat.Vat.looks`,
    /// uploaded after the frames).
    look_first: u32 = 0,
    /// Primitives whose base-colour texture the look leaves out.
    textured: u32 = 0,
    /// A closed mesh (`vat.Vat.closed`): its shadow culls back faces — the
    /// faces toward the light are the whole shadow (4.8 ms of the million's
    /// 44 as swarmlings).
    closed: bool = false,
    /// Monotonic id assigned when baked: bind groups and atlases key on this
    /// instead of raw buffer pointers (which can alias after eviction).
    cache_id: u64 = 0,

    /// Whether `other` plays the same clips on the same frames: a
    /// mid-distance mesh is drawn from the model's frame numbers.
    pub fn sameFrames(self: *const VatGpu, other: *const VatGpu) bool {
        return self.fps == other.fps and
            self.walk_first == other.walk_first and self.walk_frames == other.walk_frames and
            self.idle_first == other.idle_first and self.idle_frames == other.idle_frames and
            self.attack_first == other.attack_first and self.attack_frames == other.attack_frames and
            self.climb_first == other.climb_first and self.climb_frames == other.climb_frames;
    }
};

/// The clips a crowd's model bakes (`Crowd.walk_clip` … `climb_clip`): empty
/// walk is the file's first clip, an empty other is not baked.
pub const Clips = struct {
    walk: []const u8 = "",
    idle: []const u8 = "",
    attack: []const u8 = "",
    climb: []const u8 = "",
};

/// The biggest vertex animation one crowd uploads (a storage binding's
/// 128 MiB): Afterimage's fighters' two crowd clips are 4 MB.
pub const max_vat_bytes: u64 = 128 << 20;

/// One baked model on the GPU, and what it was baked from.
const VatEntry = struct {
    key: []u8,
    generation: u32,
    seen: u64,
    mesh: forward.MeshBuffer = undefined,
    has_mesh: bool = false,
    gpu: VatGpu = undefined,
    failed: bool = false,

    fn release(self: *VatEntry, allocator: std.mem.Allocator) void {
        if (self.has_mesh) self.mesh.deinit();
        if (!self.failed and self.has_mesh) wgpu.wgpuBufferRelease(self.gpu.frames);
        allocator.free(self.key);
        allocator.destroy(self);
    }
};

/// How one crowd looks this frame (from its `Crowd` component).
pub const Look = struct {
    /// The primitive every unit is (ignored when `vat` is set).
    mesh: *const forward.MeshBuffer,
    /// That mesh's box in its own frame.
    bounds: culling.Box,
    material: gpu_types.InstanceData.Material,
    material_group: wgpu.WGPUBindGroup,
    /// `2 × radius` and `unit_height`.
    wide: f32,
    tall: f32,
    followers: u32 = 0,
    /// Which crowd it is (`crowd.Instance.serial`): the units of another one that comes
    /// on the same entity have the same ids.
    crowd: u64 = 0,
    /// A closed mesh (every primitive but `plane`): its shadow pass culls
    /// back faces, half the triangles for the same map.
    closed: bool = true,
    /// 0: never a card.
    impostor_distance: f32 = 0,
    /// The follower hash's seed (`Crowd.seed`).
    seed: u32 = 0,
    vat: ?*const VatGpu = null,
    /// Every unit wears the model's own look (`Crowd.look` = model): each
    /// vertex its primitive's colour, metal, roughness and glow, the cards
    /// baked from the same. Only with `vat`.
    model_look: bool = false,
    /// The mid-distance mesh (`Crowd.lod_model`, baked with the same clips),
    /// drawn past `lod_distance` at the model's own scale and frames. Only
    /// with `vat`, and only when it plays the same frames (`sameFrames`).
    lod: ?*const VatGpu = null,
    lod_distance: f32 = 0,
    /// What the units attack (`crowd/simulation.zig`'s attackables, read,
    /// never written) and from how far: a unit in reach plays the attack
    /// clip. Empty, or a range of 0, shows no attack.
    attackables: []const Attackable = &.{},
    attack_range: f32 = 0,
    /// A unit standing more than this far up the pile plays the climb clip;
    /// 0 never.
    climb_threshold: f32 = 0,
};

/// Something a crowd's units attack (`crowd/simulation.zig`).
pub const Attackable = simulation_mod.Attackable;

/// What a crowd's lists held when last read back.
pub const Counts = struct {
    /// Instances drawn as meshes, as the mid-distance mesh, and as cards, by
    /// the main pass.
    mesh: u32 = 0,
    lod: u32 = 0,
    impostor: u32 = 0,
    /// Instances in each mesh shadow list (cascades, lamps, then the page).
    shadow: [forward.indirect_shadow_lists]u32 = @splat(0),
    /// Instances casting the mid-distance mesh's shadow (the same lists).
    lod_shadow: [forward.indirect_shadow_lists]u32 = @splat(0),
    /// Instances casting their card's shadow (cascades, lamps, then the page).
    card_shadow: [forward.indirect_shadow_lists]u32 = @splat(0),
    /// Instances the cull pass looked at (rows × (followers + 1)).
    considered: u32 = 0,
    /// Instances in the camera's frustum that the occluders hid (Hi-Z;
    /// docs/SCALE.md → "Occlusion"): part of `culled`.
    occluded: u32 = 0,
    /// Whether any readback has landed yet.
    valid: bool = false,

    /// Drawn by the main pass, meshes (either level) and cards.
    pub fn drawn(self: Counts) u32 {
        return self.mesh + self.lod + self.impostor;
    }

    /// Looked at and not drawn by the main pass.
    pub fn culled(self: Counts) u32 {
        return self.considered -| self.drawn();
    }
};

/// The draws one crowd adds this frame: the meshes, the mid-distance meshes
/// when it has them, and the cards when impostors are on.
pub const Prepared = struct {
    draws: [3]forward.DrawCommand = undefined,
    count: usize = 0,

    pub fn slice(self: *const Prepared) []const forward.DrawCommand {
        return self.draws[0..self.count];
    }
};

const ReadbackState = enum(u8) { idle, pending, ready, failed };

const Readback = struct {
    buffer: wgpu.WGPUBuffer,
    state: std.atomic.Value(ReadbackState) = .init(.idle),
    /// `considered` when the copy was made.
    considered: u32 = 0,
};

/// The impostor atlas of one crowd and what it was baked from: the unit's
/// normals and coverage, and the look a card wears with `model_look` — the
/// albedo and metal, the glow and roughness, each premultiplied by coverage
/// (`crowd_bake.wgsl`).
const Atlas = struct {
    texture: wgpu.WGPUTexture,
    view: wgpu.WGPUTextureView,
    albedo_texture: wgpu.WGPUTexture,
    albedo_view: wgpu.WGPUTextureView,
    glow_texture: wgpu.WGPUTexture,
    glow_view: wgpu.WGPUTextureView,
    /// How the outline lies in each cell (`crowd_outline.wgsl`).
    outlines: wgpu.WGPUBuffer,
    key: u64,
    id: u64 = 0,

    fn release(self: *Atlas) void {
        wgpu.wgpuTextureViewRelease(self.view);
        wgpu.wgpuTextureRelease(self.texture);
        wgpu.wgpuTextureViewRelease(self.albedo_view);
        wgpu.wgpuTextureRelease(self.albedo_texture);
        wgpu.wgpuTextureViewRelease(self.glow_view);
        wgpu.wgpuTextureRelease(self.glow_texture);
        wgpu.wgpuBufferRelease(self.outlines);
    }
};

/// One crowd entity's buffers.
const State = struct {
    capacity: u32,
    instance_capacity: u32,
    /// Words per list section (a multiple of 64: every section starts on
    /// the 256-byte storage offset alignment).
    list_stride: u32,
    rows: wgpu.WGPUBuffer,
    /// Where every listed instance stands this frame: two vec4 each, written
    /// by the cull pass, read by every draw stage.
    placed: wgpu.WGPUBuffer,
    params: wgpu.WGPUBuffer,
    lists: wgpu.WGPUBuffer,
    args: wgpu.WGPUBuffer,
    cull_group: wgpu.WGPUBindGroup,
    /// One per section; rebuilt when the VAT buffer or the atlas changes.
    render_groups: [section_count]wgpu.WGPUBindGroup = @splat(null),
    groups_vat_id: u64 = 0,
    groups_lod_id: u64 = 0,
    groups_atlas_id: u64 = 0,
    /// Sections in the main binding, including the mid-distance mesh's
    /// six only when there is one.
    sections: u32,
    /// Extra list sections needed only when all four cascades are taken.
    extra: u32,
    mesh_draw: forward.IndirectDraw = undefined,
    lod_draw: forward.IndirectDraw = undefined,
    impostor_draw: forward.IndirectDraw = undefined,
    readbacks: [2]Readback,
    counts: Counts = .{},
    /// Instances the last cull looked at.
    considered: u32 = 0,
    /// Prepared this frame and not culled yet (`CrowdDraw.dispatch`).
    pending: bool = false,
    /// Where its units stood on the last frame of either line of frames
    /// (`crowd_motion.CrowdMotion.line`), kept on frames that draw motion
    /// vectors.
    motion: [2]?crowd_motion.Places = @splat(null),
    /// Whose places they are (`Look.crowd`).
    crowd: u64 = 0,
    atlas: ?Atlas = null,
    /// Whether its cards' shadows are cut to the outline (`cutsShadows`).
    cuts_shadows: bool = true,
    seen: u64 = 0,

    fn shadowLists(self: *const State, draw: *forward.IndirectDraw, first: u32, page: u32, cascades: u32) void {
        for (0..forward.under_list) |list| {
            draw.shadow_groups[list] = self.render_groups[first + list];
            draw.shadow_offsets[list] = (first + list) * args_words * 4;
        }
        const section = if (cascades < max_cascades) first + max_cascades - 1 else page;
        draw.shadow_groups[forward.under_list] = self.render_groups[section];
        draw.shadow_offsets[forward.under_list] = page * args_words * 4;
    }

    fn releaseGroups(self: *State) void {
        for (&self.render_groups) |*group| {
            if (group.*) |handle| wgpu.wgpuBindGroupRelease(handle);
            group.* = null;
        }
    }

    /// Let go of where the units stood on `line`'s last frame.
    fn dropPlaces(self: *State, line: u1) void {
        if (self.motion[line]) |*places| places.release();
        self.motion[line] = null;
    }

    fn release(self: *State, device: wgpu.WGPUDevice) void {
        self.releaseGroups();
        for (0..self.motion.len) |line| self.dropPlaces(@intCast(line));
        wgpu.wgpuBindGroupRelease(self.cull_group);
        wgpu.wgpuBufferRelease(self.rows);
        wgpu.wgpuBufferRelease(self.placed);
        wgpu.wgpuBufferRelease(self.params);
        wgpu.wgpuBufferRelease(self.lists);
        wgpu.wgpuBufferRelease(self.args);
        var any_pending = false;
        for (&self.readbacks) |*readback| {
            const current = readback.state.load(.acquire);
            if (current == .ready) wgpu.wgpuBufferUnmap(readback.buffer);
            if (current == .pending) any_pending = true;
            wgpu.wgpuBufferDestroy(readback.buffer);
        }
        if (any_pending and comptime builtin.cpu.arch != .wasm32) {
            // Drain every cancelled mapAsync callback before the caller frees
            // `*State`, so `mapped` can never write through a dangling pointer.
            var polls: u32 = 0;
            while (polls < 1024) : (polls += 1) {
                var still_pending = false;
                for (&self.readbacks) |*readback| {
                    if (readback.state.load(.acquire) == .pending) still_pending = true;
                }
                if (!still_pending) break;
                _ = wgpu.wgpuDevicePoll(device, @intFromBool(true), null);
            }
        }
        for (&self.readbacks) |*readback| wgpu.wgpuBufferRelease(readback.buffer);
        if (self.atlas) |*atlas| atlas.release();
    }
};

/// One crowd's lowest ground, and the ground it was read from.
const GroundFloor = struct {
    ground: [*]const f32,
    cells: usize,
    signature: u64,
    lowest: f32,
    seen: u64,
};

/// The pipelines of one target format and one shading (`CrowdDraw.main`).
const MainStage = enum {
    mesh,
    vat,
    /// The mid-distance mesh's: its own vertex count and looks.
    vat_lod,
    impostor,

    fn vertexEntry(self: MainStage) []const u8 {
        return switch (self) {
            .mesh => "vs_crowd",
            .vat => "vs_crowd_vat",
            .vat_lod => "vs_crowd_vat_lod",
            .impostor => "vs_impostor",
        };
    }
};
const MainPipelines = std.EnumArray(MainStage, pipeline_builder.Slot);
/// What one crowd is drawn through.
const MainDrawn = std.EnumArray(MainStage, ?wgpu.WGPURenderPipeline);

/// All that one of the main pipelines is made from (`gpu/pipeline_builder.zig`).
pub const Recipe = struct {
    device: wgpu.WGPUDevice,
    layouts: [3]wgpu.WGPUBindGroupLayout,
    format: wgpu.WGPUTextureFormat,
    hdr: bool,
    lit: [9]wgpu.WGPUConstantEntry,
    suns: sun_asks.Suns,
    stage: MainStage,
    /// Null has the shader compiled for this pipeline alone.
    module: wgpu.WGPUShaderModule = null,

    fn createModule(self: *const Recipe) wgpu.WGPUShaderModule {
        return forward.createLitShader(self.device, "crowd_main", main_source, self.suns);
    }

    pub fn make(self: *const Recipe) wgpu.WGPURenderPipeline {
        const own = if (self.module == null) self.createModule() else null;
        defer if (own) |module| pipeline_share.releaseShaderModule(module);
        const card = self.stage == .impostor;
        const fragment = if (card) (if (self.hdr) "fs_impostor_hdr" else "fs_impostor") else if (self.hdr) "fs_main_hdr" else "fs_main";
        return createLitPipeline(self.device, own orelse self.module, &self.lit, &self.layouts, self.stage.vertexEntry(), fragment, &.{self.format}, !card, if (card) .none else .back, .whole);
    }
};

/// Every crowd's GPU side, owned by the `WorldRenderer`.
pub const CrowdDraw = struct {
    allocator: std.mem.Allocator,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    cull_layout: ?wgpu.WGPUBindGroupLayout = null,
    cull_pipeline: ?wgpu.WGPUComputePipeline = null,
    render_layout: ?wgpu.WGPUBindGroupLayout = null,
    /// `[weather][hdr][toon][holes][probes][soft sun]`: a crowd's own material says whether
    /// its pixels need toon shading and an alpha test (`forward_pipeline.LitVariant`),
    /// so a plain PBR crowd compiles only the cheapest set.
    main: [3][2][2][2][2][2]MainPipelines = @splat(@splat(@splat(@splat(@splat(@splat(.initFill(.{}))))))),
    /// Depth-only: a closed primitive's back faces culled (its light-facing
    /// side is the whole shadow), an open one's (a `plane`) kept, and a
    /// vertex-animated model's kept (a stranger's mesh need not be closed).
    /// Each for the lights' maps and, from the first coat of hair in view on, for those that hair asks (`shadowsOnCoats`).
    shadow: ShadowPair = @splat(null),
    shadow_open: ShadowPair = @splat(null),
    shadow_vat: ShadowPair = @splat(null),
    /// A closed vertex-animated model's (`vat.Vat.closed`): back faces culled,
    /// as a closed primitive's are.
    shadow_vat_closed: ShadowPair = @splat(null),
    /// The mid-distance mesh's shadow, open and closed.
    shadow_vat_lod: ShadowPair = @splat(null),
    shadow_vat_lod_closed: ShadowPair = @splat(null),
    /// One line, once: a mid-distance mesh that plays other frames.
    warned_lod: bool = false,
    /// The heights units are drawn at before their first step (`Simulation.drawnUnits`).
    heights: std.ArrayList(f32) = .empty,
    /// A card's shadow: a rectangle as large as the unit's outline from the light, depth only.
    shadow_card: ShadowPair = @splat(null),
    /// The outline itself, for a crowd of at most `cuts_shadows_to`.
    shadow_card_cut: ShadowPair = @splat(null),
    /// `cut_shadow_cap`, or what a test sets to see the other kind of a small crowd.
    cuts_shadows_to: u32 = cut_shadow_cap,
    /// The depth and the way it faces, for the picture of the bounced light (`IndirectDraw.seen`):
    /// of a mesh, of a vertex-animated model and of its mid-distance mesh. Made with such light on.
    seen: ?wgpu.WGPURenderPipeline = null,
    seen_vat: ?wgpu.WGPURenderPipeline = null,
    seen_vat_lod: ?wgpu.WGPURenderPipeline = null,
    bake: ?wgpu.WGPURenderPipeline = null,
    outline_layout: ?wgpu.WGPUBindGroupLayout = null,
    outline: ?wgpu.WGPUComputePipeline = null,
    /// Bound where a crowd has no vertex animation / no atlas.
    dummy_vat: ?wgpu.WGPUBuffer = null,
    dummy_atlas: ?Atlas = null,
    sampler: ?wgpu.WGPUSampler = null,
    states: std.AutoHashMapUnmanaged(Entity, *State) = .empty,
    /// Every model baked to vertex animation, by model and clips.
    vats: std.ArrayList(*VatEntry) = .empty,
    /// Models baked, ever (a test reads it to see a model bake once).
    vat_bakes: u32 = 0,
    /// Monotonic id for baked VATs and atlases, so freed GPU handles cannot alias.
    next_id: u64 = 1,
    frame: u64 = 0,
    /// Atlases baked, ever (a test reads it to see a still crowd bake once).
    atlas_bakes: u32 = 0,
    warned_followers: bool = false,
    /// One line, once: a model look leaves a base-colour texture out.
    warned_textured: bool = false,
    /// The lowest ground each crowd's units can stand on (`groundFloor`).
    ground_floors: std.AutoHashMapUnmanaged(Entity, GroundFloor) = .empty,

    pub fn init(allocator: std.mem.Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) CrowdDraw {
        return .{ .allocator = allocator, .device = device, .queue = queue };
    }

    pub fn deinit(self: *CrowdDraw) void {
        var states = self.states.valueIterator();
        while (states.next()) |state| {
            state.*.release(self.device);
            self.allocator.destroy(state.*);
        }
        self.states.deinit(self.allocator);
        self.ground_floors.deinit(self.allocator);
        self.heights.deinit(self.allocator);
        for (self.vats.items) |entry| entry.release(self.allocator);
        self.vats.deinit(self.allocator);
        for (&self.main) |*targets| for (targets) |*shadings| for (shadings) |*sets| for (sets) |*lights| for (lights) |*suns| for (suns) |*set| {
            for (&set.values) |*slot| slot.release();
        };
        inline for (throwers) |thrower| for (@field(self, thrower.slot)) |slot| {
            if (slot) |pipeline| pipeline_share.releaseRenderPipeline(pipeline);
        };
        inline for (.{ &self.seen, &self.seen_vat, &self.seen_vat_lod, &self.bake }) |slot| {
            if (slot.*) |pipeline| pipeline_share.releaseRenderPipeline(pipeline);
        }
        if (self.cull_pipeline) |pipeline| pipeline_share.releaseComputePipeline(pipeline);
        if (self.cull_layout) |layout| pipeline_share.releaseBindGroupLayout(layout);
        if (self.outline) |pipeline| pipeline_share.releaseComputePipeline(pipeline);
        if (self.outline_layout) |layout| pipeline_share.releaseBindGroupLayout(layout);
        if (self.render_layout) |layout| pipeline_share.releaseBindGroupLayout(layout);
        if (self.dummy_vat) |buffer| wgpu.wgpuBufferRelease(buffer);
        if (self.dummy_atlas) |*atlas| atlas.release();
        if (self.sampler) |sampler| wgpu.wgpuSamplerRelease(sampler);
    }

    /// Let go of where every crowd stood on `line`'s frames (`State.motion`).
    pub fn dropPlaces(self: *CrowdDraw, line: u1) void {
        var states = self.states.valueIterator();
        while (states.next()) |state| state.*.dropPlaces(line);
    }

    /// Start a frame: every readback that landed since the last one becomes
    /// its crowd's counts (a non-blocking poll moves them along).
    pub fn beginFrame(self: *CrowdDraw) void {
        self.frame +%= 1;
        if (self.states.count() == 0) return;
        if (comptime builtin.cpu.arch == .wasm32) return;
        _ = wgpu.wgpuDevicePoll(self.device, @intFromBool(false), null);
        var states = self.states.valueIterator();
        while (states.next()) |state| {
            for (&state.*.readbacks) |*readback| {
                const current = readback.state.load(.acquire);
                if (current == .failed) readback.state.store(.idle, .release);
                if (current != .ready) continue;
                state.*.counts = readCounts(readback.buffer, readback.considered) orelse state.*.counts;
                wgpu.wgpuBufferUnmap(readback.buffer);
                readback.state.store(.idle, .release);
            }
        }
    }

    /// **`model`'s vertex animation on the GPU** (`assets/vat.zig`): its
    /// `walk` and `idle` clips (empty walk: the file's first clip; empty idle:
    /// none, the walk plays standing), and its `attack` and `climb` when named,
    /// baked once and uploaded, kept while some crowd draws it this frame.
    /// `reference` and the asset cache's `generation` name the bake: a
    /// reloaded file bakes again. Null when the model has no geometry or is
    /// too big to bake (one log line).
    pub fn vatFor(self: *CrowdDraw, model: *const gltf.Model, reference: []const u8, clips: Clips, generation: u32) !?*const VatGpu {
        var key_buffer: [320]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buffer, "{s}|{s}|{s}|{s}|{s}", .{ reference, clips.walk, clips.idle, clips.attack, clips.climb }) catch return null;
        for (self.vats.items) |entry| {
            if (!std.mem.eql(u8, entry.key, key)) continue;
            if (entry.generation != generation) break;
            entry.seen = self.frame;
            return if (entry.failed) null else &entry.gpu;
        }
        // A bake of an older file of this name goes.
        for (self.vats.items, 0..) |entry, index| {
            if (!std.mem.eql(u8, entry.key, key)) continue;
            entry.release(self.allocator);
            _ = self.vats.swapRemove(index);
            break;
        }
        const entry = try self.allocator.create(VatEntry);
        errdefer self.allocator.destroy(entry);
        entry.* = .{ .key = try self.allocator.dupe(u8, key), .generation = generation, .seen = self.frame };
        errdefer self.allocator.free(entry.key);
        try self.vats.append(self.allocator, entry);
        self.bakeInto(entry, model, clips) catch |err| {
            log.warn("crowd model {s}: no vertex animation ({s}); its units draw the crowd's mesh", .{ reference, @errorName(err) });
            entry.failed = true;
            return null;
        };
        return &entry.gpu;
    }

    fn bakeInto(self: *CrowdDraw, entry: *VatEntry, model: *const gltf.Model, clips: Clips) !void {
        const first_clip: []const u8 = if (model.animations.len > 0) model.animations[0].name else "";
        const walk_name = if (clips.walk.len > 0) clips.walk else first_clip;
        // Every clip named once, the walk first.
        var names: [4][]const u8 = undefined;
        var count: usize = 0;
        for ([_][]const u8{ walk_name, clips.idle, clips.attack, clips.climb }, 0..) |name, index| {
            if (index > 0 and name.len == 0) continue;
            var known = false;
            for (names[0..count]) |other| known = known or std.mem.eql(u8, other, name);
            if (known) continue;
            names[count] = name;
            count += 1;
        }
        var baked = try vat_mod.bake(self.allocator, model, .{ .clips = names[0..count] });
        defer baked.deinit();
        // The frames, then every vertex's look (`look_first`): one buffer, one
        // binding, read by the look only when a crowd wears it.
        const bytes = baked.frameBytes();
        const look_bytes = baked.lookBytes();
        const total = bytes.len + look_bytes.len;
        if (total > max_vat_bytes) return error.TooManyFrames;
        entry.mesh = forward.uploadMeshTo(self.device, &baked);
        entry.has_mesh = true;
        const frames = createBuffer(self.device, "crowd_vat_frames", wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst, total);
        wgpu.wgpuQueueWriteBuffer(self.queue, frames, 0, bytes.ptr, bytes.len);
        wgpu.wgpuQueueWriteBuffer(self.queue, frames, bytes.len, look_bytes.ptr, look_bytes.len);
        // The walk is the first baked clip (the file's first when none of
        // the names was found); the others are found by name or not baked.
        const walk_clip = baked.clip(walk_name) orelse baked.clips[0];
        const idle_clip: ?vat_mod.Clip = if (clips.idle.len > 0 and !std.mem.eql(u8, clips.idle, walk_name)) baked.clip(clips.idle) else null;
        const attack_clip: ?vat_mod.Clip = if (clips.attack.len > 0) baked.clip(clips.attack) else null;
        const climb_clip: ?vat_mod.Clip = if (clips.climb.len > 0) baked.clip(clips.climb) else null;
        // Scaled by what it walks and idles in, culled by everything it plays.
        const scale_names = [_][]const u8{ walk_clip.name, if (idle_clip) |clip| clip.name else walk_clip.name };
        const scale_box = baked.boxOf(&scale_names) orelse vat_mod.Box{ .min = baked.bounds_min, .max = baked.bounds_max };
        entry.gpu = .{
            .mesh = &entry.mesh,
            .frames = frames,
            .frames_bytes = total,
            .vertex_count = baked.vertexCount(),
            .fps = baked.fps,
            .walk_first = walk_clip.first,
            .walk_frames = walk_clip.frames,
            .idle_first = if (idle_clip) |clip| clip.first else walk_clip.first,
            .idle_frames = if (idle_clip) |clip| clip.frames else 0,
            .attack_first = if (attack_clip) |clip| clip.first else 0,
            .attack_frames = if (attack_clip) |clip| clip.frames else 0,
            .climb_first = if (climb_clip) |clip| clip.first else 0,
            .climb_frames = if (climb_clip) |clip| clip.frames else 0,
            .bounds = .{ .min = scale_box.min, .max = scale_box.max },
            .reach = .{ .min = baked.bounds_min, .max = baked.bounds_max },
            .look_first = @intCast(bytes.len / 16),
            .textured = baked.textured_primitives,
            .closed = baked.closed,
            .cache_id = self.nextId(),
        };
        self.vat_bakes += 1;
    }

    fn nextId(self: *CrowdDraw) u64 {
        const id = self.next_id;
        self.next_id +%= 1;
        if (self.next_id == 0) self.next_id = 1;
        return id;
    }

    /// **The lowest a crowd's units can stand** — the lowest cell of its flow
    /// field's ground (a unit stands on its cell's ground plus its climb, a
    /// follower bobs above its unit, a model's feet are on the row), worked
    /// out once per ground: `signature` (the crowd's ground signature) and
    /// the slice name it. Units are receivers too, so the frame's receiver
    /// floor is never above it (`Cull.floor`).
    pub fn groundFloor(self: *CrowdDraw, entity: Entity, ground: []const f32, signature: u64) f32 {
        const slot = self.ground_floors.getOrPut(self.allocator, entity) catch return -unbounded;
        const known = slot.value_ptr;
        if (slot.found_existing and known.ground == ground.ptr and known.cells == ground.len and known.signature == signature) {
            known.seen = self.frame;
            return known.lowest;
        }
        var lowest: f32 = std.math.inf(f32);
        for (ground) |height| {
            if (height < lowest) lowest = height;
        }
        known.* = .{ .ground = ground.ptr, .cells = ground.len, .signature = signature, .lowest = lowest, .seen = self.frame };
        return lowest;
    }

    /// Release the buffers of every crowd not prepared this frame.
    pub fn endFrame(self: *CrowdDraw) void {
        while (true) {
            var stale: ?Entity = null;
            var floors = self.ground_floors.iterator();
            while (floors.next()) |entry| {
                if (entry.value_ptr.seen != self.frame) {
                    stale = entry.key_ptr.*;
                    break;
                }
            }
            _ = self.ground_floors.remove(stale orelse break);
        }
        var index: usize = 0;
        while (index < self.vats.items.len) {
            const entry = self.vats.items[index];
            if (entry.seen == self.frame) {
                index += 1;
                continue;
            }
            entry.release(self.allocator);
            _ = self.vats.swapRemove(index);
        }
        while (true) {
            var stale: ?Entity = null;
            var entries = self.states.iterator();
            while (entries.next()) |entry| {
                if (entry.value_ptr.*.seen != self.frame) {
                    stale = entry.key_ptr.*;
                    break;
                }
            }
            const entity = stale orelse return;
            const removed = self.states.fetchRemove(entity).?;
            removed.value.release(self.device);
            self.allocator.destroy(removed.value);
        }
    }

    /// The last counts read back for `entity`'s crowd, or null.
    pub fn countsOf(self: *const CrowdDraw, entity: Entity) ?Counts {
        const state = self.states.get(entity) orelse return null;
        return state.counts;
    }

    /// Every crowd's counts summed (the frame's stats).
    pub fn totals(self: *const CrowdDraw) Counts {
        var sum = Counts{};
        var states = self.states.valueIterator();
        while (states.next()) |state| {
            const counts = state.*.counts;
            if (!counts.valid) continue;
            sum.valid = true;
            sum.mesh += counts.mesh;
            sum.lod += counts.lod;
            sum.impostor += counts.impostor;
            sum.considered += counts.considered;
            sum.occluded += counts.occluded;
            for (&sum.shadow, counts.shadow) |*total, value| total.* += value;
            for (&sum.lod_shadow, counts.lod_shadow) |*total, value| total.* += value;
            for (&sum.card_shadow, counts.card_shadow) |*total, value| total.* += value;
        }
        return sum;
    }

    /// **The counts of `entity`'s last cull, now** — copies the args back and
    /// waits for the GPU (tests, and anything that must not be a frame late).
    pub fn readCountsNow(self: *CrowdDraw, instance: wgpu.WGPUInstance, entity: Entity) !Counts {
        const state = self.states.get(entity) orelse return error.NoCrowd;
        const buffer = createBuffer(self.device, "crowd_counts_now", wgpu.WGPUBufferUsage_MapRead | wgpu.WGPUBufferUsage_CopyDst, args_bytes);
        defer wgpu.wgpuBufferRelease(buffer);
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .nextInChain = null, .label = label("crowd_counts_now") });
        wgpu.wgpuCommandEncoderCopyBufferToBuffer(encoder, state.args, 0, buffer, 0, args_bytes);
        submit.submitEncoder(self.queue, encoder, "crowd_counts_now");
        _ = compute.mapBufferSync(instance, buffer, args_bytes) orelse return error.ReadbackFailed;
        defer wgpu.wgpuBufferUnmap(buffer);
        const counts = readCounts(buffer, state.considered) orelse return error.ReadbackFailed;
        state.counts = counts;
        return counts;
    }

    /// **One crowd, this frame**: its rows uploaded and its draws made; the
    /// cull passes run later, in `dispatch` (a caller of `prepare` must
    /// dispatch too, or its lists stay empty). `units` are the simulation's rows (read,
    /// never written); `cull` is the frame's view (`cullFor`); `hdr` picks the
    /// pipelines of this frame's target. Answers no draw for an empty crowd.
    pub fn prepare(
        self: *CrowdDraw,
        entity: Entity,
        units: *const units_mod.Units,
        look: Look,
        cull: *const Cull,
        hdr: bool,
        pipeline: *forward.ForwardPipeline,
    ) !Prepared {
        var prepared = Prepared{};
        const rows = units.count;
        if (rows == 0) return prepared;
        // The mid-distance mesh: only under a model, only past a distance,
        // only playing the model's own frames.
        var look_now = look;
        if (look_now.vat == null or look_now.lod_distance <= 0) look_now.lod = null;
        if (look_now.lod) |lod| {
            if (!look_now.vat.?.sameFrames(lod)) {
                if (!self.warned_lod) {
                    log.warn("crowd {d}: the LOD model's clips are not the model's, frame for frame; its units draw the model", .{entity});
                    self.warned_lod = true;
                }
                look_now.lod = null;
            }
        }
        const sections: u32 = if (look_now.lod != null) section_under else sections_without_lod;
        const drawn_cap: u32 = if (look_now.lod != null) max_drawn_lod else max_drawn;
        var followers: u32 = @min(look_now.followers, max_followers);
        const cap_followers = drawn_cap / @max(units.capacity, 1);
        if (cap_followers == 0) return prepared;
        if (followers + 1 > cap_followers) {
            if (!self.warned_followers) {
                log.warn("crowd {d}: {d} followers a unit would pass {d} drawn instances; drawing {d}", .{ entity, followers, drawn_cap, cap_followers - 1 });
                self.warned_followers = true;
            }
            followers = cap_followers - 1;
        }
        self.ensureLayouts();
        // Cards in the main pass past the impostor distance; card shadows
        // for them, and for the mid level past twice its distance.
        const cards = look_now.impostor_distance > 0;
        const card_shadows = cards or look_now.lod != null;
        const toon = look_now.material.style > 0;
        if (toon) pipeline.drew_toon = true;
        const holes = look_now.material.alpha_cutoff > 0;
        if (look_now.model_look) {
            if (look_now.vat) |vat| {
                if (vat.textured > 0 and !self.warned_textured) {
                    log.warn("crowd {d}: the model's look leaves out {d} base-colour texture(s) and keeps their colour factors", .{ entity, vat.textured });
                    self.warned_textured = true;
                }
            }
        }
        // Keep the space while the layer is reserved, even at sunset.
        const full = pipeline.sun_under and cull.cascade_count == max_cascades;
        const extra: u32 = if (!full) 0 else if (look_now.lod != null) 3 else if (cards) 2 else 1;
        const state = try self.stateFor(entity, units.capacity, units.capacity * (followers + 1), sections, extra);
        state.seen = self.frame;
        if (state.crowd != look_now.crowd) for (0..state.motion.len) |line| state.dropPlaces(@intCast(line));
        state.crowd = look_now.crowd;
        state.cuts_shadows = cutsShadows(state.cuts_shadows, @as(u64, rows) * (followers + 1), self.cuts_shadows_to);
        const cut_shadows = card_shadows and state.cuts_shadows;
        // Both kinds where the crowd may grow past the cut, so that nothing is compiled
        // on the frame it does, or on the one it comes back.
        const plain_shadows = card_shadows and (!cut_shadows or !cutsShadows(true, @as(u64, units.capacity) * (followers + 1), self.cuts_shadows_to));
        const main = self.ensurePipelines(pipeline, hdr, toon, holes, look_now.vat != null, look_now.lod != null, cards, card_shadows, plain_shadows);

        // 1. The rows, one copy per field, and the alive bytes.
        const stride_bytes: u64 = @as(u64, state.capacity) * 4;
        inline for (row_fields, 0..) |name, index| {
            const field: []const f32 = @field(units, name);
            wgpu.wgpuQueueWriteBuffer(self.queue, state.rows, stride_bytes * index, field.ptr, @as(usize, rows) * 4);
        }
        wgpu.wgpuQueueWriteBuffer(self.queue, state.rows, stride_bytes * row_id_field, units.id.ptr, @as(usize, rows) * 4);
        const whole_words = rows / 4;
        if (whole_words > 0) wgpu.wgpuQueueWriteBuffer(self.queue, state.rows, stride_bytes * row_state_field, units.state.ptr, @as(usize, whole_words) * 4);
        if (rows % 4 != 0) {
            var tail: [4]u8 = @splat(@backingInt(units_mod.State.dead));
            for (0..rows % 4) |offset| tail[offset] = units.state[whole_words * 4 + offset];
            wgpu.wgpuQueueWriteBuffer(self.queue, state.rows, stride_bytes * row_state_field + @as(u64, whole_words) * 4, &tail, 4);
        }

        // 2. The parameters and the args, instance counts back to zero.
        const params = paramsFor(look_now, cull, rows, followers, state.capacity, state.list_stride);
        wgpu.wgpuQueueWriteBuffer(self.queue, state.params, 0, &params, @sizeOf(Params));
        const mesh_indices: u32 = if (look_now.vat) |vat| vat.mesh.index_count else look_now.mesh.index_count;
        var args: [(section_count + 1) * args_words]u32 = @splat(0);
        for (0..section_count) |section| args[section * args_words] = mesh_indices;
        args[section_impostor * args_words] = 6;
        // A folded quad's strip (`strip_corner`).
        args[section_under_card * args_words] = 6;
        for (0..max_cascades + 1) |list| args[(section_card_cascade + list) * args_words] = 6;
        if (look_now.lod) |lod| {
            args[section_lod * args_words] = lod.mesh.index_count;
            args[section_under_lod * args_words] = lod.mesh.index_count;
            for (0..max_cascades + 1) |list| args[(section_lod_cascade + list) * args_words] = lod.mesh.index_count;
        }
        wgpu.wgpuQueueWriteBuffer(self.queue, state.args, 0, &args, args_bytes);

        // The atlas, baked before the first frame that may draw a card or its shadow.
        if (cards or card_shadows) try self.ensureAtlas(state, look_now, params);
        try self.ensureRenderGroups(state, look_now);

        // 3. The cull pass runs in `dispatch`, once every crowd is prepared
        // and the frame's opaque draws are uploaded (the occluders).
        state.considered = params.counts[3];
        state.pending = true;

        // 4. The draws.
        const mesh = if (look_now.vat) |vat| vat.mesh else look_now.mesh;
        const main_mesh = main.get(if (look_now.vat != null) .vat else .mesh);
        state.mesh_draw = .{
            .main = if (hdr) .{ null, main_mesh } else .{ main_mesh, null },
            .main_group = state.render_groups[section_mesh],
            .args = state.args,
            .main_offset = section_mesh * args_words * 4,
            .indexed = true,
            .shadow = if (look_now.vat) |vat| (if (vat.closed) &self.shadow_vat_closed else &self.shadow_vat) else if (look_now.closed) &self.shadow else &self.shadow_open,
            .seen = if (!pipeline.probes) null else if (look_now.vat != null) self.seen_vat else self.seen,
            .stage = if (look_now.vat != null) .vat else .mesh,
            .has_further = look_now.lod != null or cards,
            .shadow_copies = state.counts.shadow,
        };
        state.shadowLists(&state.mesh_draw, section_cascade, section_under, cull.cascade_count);
        const shown = state.counts;
        prepared.draws[0] = .{
            .vertex_buffer = mesh.vertex_buffer,
            .vertex_count = mesh.vertex_count,
            .index_buffer = mesh.index_buffer,
            .index_count = mesh.index_count,
            .instance_buffer = null,
            .instance_offset = 0,
            .instance_count = shown.mesh,
            .material_bind_group = look_now.material_group,
            .cast_shadows = true,
            .indirect = &state.mesh_draw,
        };
        prepared.count = 1;
        if (look_now.lod) |lod| {
            // The mid-distance mesh: the model's frames and scale, its own
            // vertices, into the camera's list and every shadow list.
            state.lod_draw = .{
                .main = if (hdr) .{ null, main.get(.vat_lod) } else .{ main.get(.vat_lod), null },
                .main_group = state.render_groups[section_lod],
                .args = state.args,
                .main_offset = section_lod * args_words * 4,
                .indexed = true,
                .shadow = if (lod.closed) &self.shadow_vat_lod_closed else &self.shadow_vat_lod,
                .seen = if (pipeline.probes) self.seen_vat_lod else null,
                .stage = .vat_lod,
                .has_further = cards,
                .shadow_copies = state.counts.lod_shadow,
            };
            state.shadowLists(&state.lod_draw, section_lod_cascade, section_under_lod, cull.cascade_count);
            prepared.draws[prepared.count] = .{
                .vertex_buffer = lod.mesh.vertex_buffer,
                .vertex_count = lod.mesh.vertex_count,
                .index_buffer = lod.mesh.index_buffer,
                .index_count = lod.mesh.index_count,
                .instance_buffer = null,
                .instance_offset = 0,
                .instance_count = shown.lod,
                .material_bind_group = look_now.material_group,
                .cast_shadows = true,
                .indirect = &state.lod_draw,
            };
            prepared.count += 1;
        }
        if (card_shadows) {
            state.impostor_draw = .{
                // No cards in the main pass without an impostor distance:
                // only the mid level's shadows.
                .main = if (!cards) .{ null, null } else if (hdr) .{ null, main.get(.impostor) } else .{ main.get(.impostor), null },
                .main_group = state.render_groups[section_impostor],
                .args = state.args,
                .main_offset = section_impostor * args_words * 4,
                .indexed = false,
                .shadow = if (cut_shadows) &self.shadow_card_cut else &self.shadow_card,
                .stage = .card,
                .shadow_copies = state.counts.card_shadow,
            };
            // The same shadow into every map.
            state.shadowLists(&state.impostor_draw, section_card_cascade, section_under_card, cull.cascade_count);
            prepared.draws[prepared.count] = .{
                .vertex_buffer = null,
                .vertex_count = 6,
                .index_buffer = null,
                .index_count = 0,
                .instance_buffer = null,
                .instance_offset = 0,
                .instance_count = shown.impostor,
                .material_bind_group = look_now.material_group,
                .cast_shadows = true,
                .indirect = &state.impostor_draw,
            };
            prepared.count += 1;
        }
        return prepared;
    }

    /// Whether a crowd was prepared this frame and waits for `dispatch`.
    pub fn waiting(self: *const CrowdDraw) bool {
        var states = self.states.valueIterator();
        while (states.next()) |state| if (state.*.pending) return true;
        return false;
    }

    /// **Every crowd prepared this frame, culled** — one encoder, one
    /// submit, before any pass draws a crowd. Every cull pass tests the
    /// camera's instances against `occluders`, this frame's pyramid
    /// (`DepthPyramid.record`; docs/SCALE.md → "Occlusion"), or culls by the
    /// frustums alone with `DepthPyramid.noneGroup`. The counts are copied
    /// back a frame late (never on the browser build).
    pub fn dispatch(self: *CrowdDraw, occluders: wgpu.WGPUBindGroup) void {
        if (!self.waiting()) return;
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .nextInChain = null, .label = label("crowd_cull") });
        const pass = passes.beginCompute(encoder, &.{ .nextInChain = null, .label = label("crowd_cull"), .timestampWrites = null });
        wgpu.wgpuComputePassEncoderSetPipeline(pass, self.cull_pipeline.?);
        wgpu.wgpuComputePassEncoderSetBindGroup(pass, 1, occluders, 0, null);
        var states = self.states.valueIterator();
        while (states.next()) |entry| {
            const state = entry.*;
            if (!state.pending) continue;
            const groups = (state.considered + cull_group_size - 1) / cull_group_size;
            wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, state.cull_group, 0, null);
            if (groups > 0) wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, @min(groups, cull_groups_x), (groups + cull_groups_x - 1) / cull_groups_x, 1);
        }
        wgpu.wgpuComputePassEncoderEnd(pass);
        wgpu.wgpuComputePassEncoderRelease(pass);
        // The counts, back a frame late: a free slot copies the args after
        // the cull, then asks to be mapped.
        var copied: [64]?*Readback = @splat(null);
        var copies: usize = 0;
        states = self.states.valueIterator();
        while (states.next()) |entry| {
            const state = entry.*;
            if (!state.pending) continue;
            state.pending = false;
            if (comptime builtin.cpu.arch == .wasm32) continue;
            if (copies == copied.len) continue;
            for (&state.readbacks) |*readback| {
                if (readback.state.load(.acquire) != .idle) continue;
                wgpu.wgpuCommandEncoderCopyBufferToBuffer(encoder, state.args, 0, readback.buffer, 0, args_bytes);
                readback.considered = state.considered;
                copied[copies] = readback;
                copies += 1;
                break;
            }
        }
        submit.submitEncoder(self.queue, encoder, "crowd_cull");
        for (copied[0..copies]) |slot| {
            const readback = slot.?;
            readback.state.store(.pending, .release);
            _ = wgpu.wgpuBufferMapAsync(readback.buffer, wgpu.WGPUMapMode_Read, 0, args_bytes, .{
                .nextInChain = null,
                .mode = wgpu.WGPUCallbackMode_AllowSpontaneous,
                .callback = &mapped,
                .userdata1 = @ptrCast(readback),
                .userdata2 = null,
            });
        }
    }

    fn mapped(status: wgpu.WGPUMapAsyncStatus, _: wgpu.WGPUStringView, userdata1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
        const readback: *Readback = @ptrCast(@alignCast(userdata1));
        readback.state.store(if (status == wgpu.WGPUMapAsyncStatus_Success) .ready else .failed, .release);
    }

    fn stateFor(self: *CrowdDraw, entity: Entity, capacity: u32, instances: u32, sections: u32, extra: u32) !*State {
        const list_stride = std.mem.alignForward(u32, @max(instances, 1), 64);
        const slot = try self.states.getOrPut(self.allocator, entity);
        if (slot.found_existing) {
            const existing = slot.value_ptr.*;
            if (existing.capacity == capacity and existing.list_stride == list_stride and existing.sections == sections and existing.extra == extra) return existing;
            existing.release(self.device);
            self.allocator.destroy(existing);
        }
        errdefer _ = self.states.remove(entity);
        const state = try self.allocator.create(State);
        errdefer self.allocator.destroy(state);
        const rows_bytes = rowsBytes(capacity);
        const lists_bytes: u64 = @as(u64, list_stride) * 4 * sections;
        // The ordinary lists can fill a 128 MiB storage binding. Give the
        // overflow a separate, disjoint binding, one dummy word when unused.
        const extra_bytes = @max(@as(u64, list_stride) * 4 * extra, 4);
        const placed_bytes = placedBytes(instances);
        state.* = .{
            .capacity = capacity,
            .instance_capacity = instances,
            .list_stride = list_stride,
            .sections = sections,
            .extra = extra,
            .rows = createBuffer(self.device, "crowd_rows", wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst, rows_bytes),
            .placed = createBuffer(self.device, "crowd_placed", wgpu.WGPUBufferUsage_Storage, placed_bytes),
            .params = createBuffer(self.device, "crowd_params", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, @sizeOf(Params)),
            .lists = createBuffer(self.device, "crowd_lists", wgpu.WGPUBufferUsage_Storage, lists_bytes + extra_bytes),
            .args = createBuffer(self.device, "crowd_args", wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_Indirect | wgpu.WGPUBufferUsage_CopyDst | wgpu.WGPUBufferUsage_CopySrc, args_bytes),
            .cull_group = null,
            .readbacks = .{
                .{ .buffer = createBuffer(self.device, "crowd_counts", wgpu.WGPUBufferUsage_MapRead | wgpu.WGPUBufferUsage_CopyDst, args_bytes) },
                .{ .buffer = createBuffer(self.device, "crowd_counts", wgpu.WGPUBufferUsage_MapRead | wgpu.WGPUBufferUsage_CopyDst, args_bytes) },
            },
        };
        const entries = [_]wgpu.WGPUBindGroupEntry{
            bufferEntry(0, state.rows, 0, rows_bytes),
            bufferEntry(1, state.params, 0, @sizeOf(Params)),
            bufferEntry(2, state.lists, 0, lists_bytes),
            bufferEntry(3, state.args, 0, args_bytes),
            bufferEntry(4, state.placed, 0, placed_bytes),
            bufferEntry(5, state.lists, lists_bytes, extra_bytes),
        };
        state.cull_group = wgpu.wgpuDeviceCreateBindGroup(self.device, &.{
            .nextInChain = null,
            .label = label("crowd_cull"),
            .layout = self.cull_layout.?,
            .entryCount = entries.len,
            .entries = &entries,
        });
        slot.value_ptr.* = state;
        return state;
    }

    /// The render groups (one per list section), rebuilt when what they bind
    /// besides the state's own buffers changed.
    fn ensureRenderGroups(self: *CrowdDraw, state: *State, look: Look) !void {
        const vat_buffer = if (look.vat) |vat| vat.frames else self.dummyVat();
        const vat_bytes: u64 = if (look.vat) |vat| vat.frames_bytes else 32;
        const vat_id: u64 = if (look.vat) |vat| (if (vat.cache_id != 0) vat.cache_id else @intFromPtr(vat.frames)) else 0;
        // The mid-distance mesh's sections bind its own frames.
        const lod_buffer: wgpu.WGPUBuffer = if (look.lod) |lod| lod.frames else null;
        const lod_bytes: u64 = if (look.lod) |lod| lod.frames_bytes else 0;
        const lod_id: u64 = if (look.lod) |lod| (if (lod.cache_id != 0) lod.cache_id else @intFromPtr(lod.frames)) else 0;
        const atlas = if (state.atlas) |*own| own else self.dummyAtlas();
        const atlas_view = atlas.view;
        const atlas_id = atlas.id;
        if (state.render_groups[0] != null and state.groups_vat_id == vat_id and state.groups_lod_id == lod_id and state.groups_atlas_id == atlas_id) return;
        state.releaseGroups();
        const section_bytes: u64 = @as(u64, state.list_stride) * 4;
        for (0..state.sections + state.extra) |section| {
            const index = if (section < state.sections) section else section_under + (section - state.sections);
            const group = &state.render_groups[index];
            const lod_section = (index >= section_lod and index < section_under) or index == section_under_lod;
            const entries = [_]wgpu.WGPUBindGroupEntry{
                bufferEntry(0, state.placed, 0, placedBytes(state.instance_capacity)),
                bufferEntry(1, state.params, 0, @sizeOf(Params)),
                bufferEntry(2, state.lists, section_bytes * section, section_bytes),
                if (lod_section) bufferEntry(3, lod_buffer, 0, lod_bytes) else bufferEntry(3, vat_buffer, 0, vat_bytes),
                .{ .nextInChain = null, .binding = 4, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = atlas_view },
                .{ .nextInChain = null, .binding = 5, .buffer = null, .offset = 0, .size = 0, .sampler = self.sampler.?, .textureView = null },
                .{ .nextInChain = null, .binding = 6, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = atlas.albedo_view },
                .{ .nextInChain = null, .binding = 7, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = atlas.glow_view },
                bufferEntry(8, atlas.outlines, 0, outlines_bytes),
            };
            group.* = wgpu.wgpuDeviceCreateBindGroup(self.device, &.{
                .nextInChain = null,
                .label = label("crowd_draw"),
                .layout = self.render_layout.?,
                .entryCount = entries.len,
                .entries = &entries,
            });
        }
        state.groups_vat_id = vat_id;
        state.groups_lod_id = lod_id;
        state.groups_atlas_id = atlas_id;
    }

    fn dummyVat(self: *CrowdDraw) wgpu.WGPUBuffer {
        if (self.dummy_vat == null) self.dummy_vat = createBuffer(self.device, "crowd_vat_none", wgpu.WGPUBufferUsage_Storage, 32);
        return self.dummy_vat.?;
    }

    fn dummyAtlas(self: *CrowdDraw) *const Atlas {
        if (self.dummy_atlas == null) self.dummy_atlas = createAtlas(self.device, 1, 1, 0, 0);
        return &self.dummy_atlas.?;
    }

    /// Bake `state`'s atlas when it has none, or its key moved (another
    /// mesh, size or animation): the unit drawn once per cell.
    fn ensureAtlas(self: *CrowdDraw, state: *State, look: Look, params: Params) !void {
        var hasher: std.hash.Wyhash = .init(0xA71A5);
        hasher.update(std.mem.asBytes(&@intFromPtr(if (look.vat) |vat| vat.mesh else look.mesh)));
        // The drawn size and the cull sphere, not `size[3]`: the impostor
        // distance decides which units are cards, never what a card shows.
        hasher.update(std.mem.asBytes(params.size[0..3]));
        hasher.update(std.mem.asBytes(&params.inverse));
        hasher.update(std.mem.asBytes(&params.atlas));
        if (look.vat) |vat| {
            const id: u64 = if (vat.cache_id != 0) vat.cache_id else @intFromPtr(vat.frames);
            hasher.update(std.mem.asBytes(&id));
        }
        hasher.update(std.mem.asBytes(&params.look));
        const key = hasher.final();
        if (state.atlas) |atlas| {
            if (atlas.key == key) return;
        }
        if (state.atlas) |*atlas| atlas.release();
        state.atlas = null;
        self.ensureBakePipeline();
        const width = atlas_yaw_cells * atlas_cell_texels;
        const height = atlas_pitch_cells * atlas_cell_texels;
        var atlas = createAtlas(self.device, width, height, key, self.nextId());
        errdefer atlas.release();
        const depth = wgpu.wgpuDeviceCreateTexture(self.device, &.{
            .nextInChain = null,
            .label = label("crowd_atlas_depth"),
            .usage = wgpu.WGPUTextureUsage_RenderAttachment,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = width, .height = height, .depthOrArrayLayers = 1 },
            .format = wgpu.WGPUTextureFormat_Depth32Float,
            .mipLevelCount = 1,
            .sampleCount = 1,
            .viewFormatCount = 0,
            .viewFormats = null,
        }) orelse return error.TextureCreate;
        defer wgpu.wgpuTextureRelease(depth);
        const depth_view = wgpu.wgpuTextureCreateView(depth, null);
        defer wgpu.wgpuTextureViewRelease(depth_view);
        // The bake binds the placeholder atlas: the real one is its target.
        const vat_buffer = if (look.vat) |vat| vat.frames else self.dummyVat();
        const vat_bytes: u64 = if (look.vat) |vat| vat.frames_bytes else 32;
        const entries = [_]wgpu.WGPUBindGroupEntry{
            bufferEntry(0, state.placed, 0, placedBytes(state.instance_capacity)),
            bufferEntry(1, state.params, 0, @sizeOf(Params)),
            bufferEntry(2, state.lists, 0, @as(u64, state.list_stride) * 4),
            bufferEntry(3, vat_buffer, 0, vat_bytes),
            .{ .nextInChain = null, .binding = 4, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = self.dummyAtlas().view },
            .{ .nextInChain = null, .binding = 5, .buffer = null, .offset = 0, .size = 0, .sampler = self.sampler.?, .textureView = null },
            .{ .nextInChain = null, .binding = 6, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = self.dummyAtlas().albedo_view },
            .{ .nextInChain = null, .binding = 7, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = self.dummyAtlas().glow_view },
            bufferEntry(8, self.dummyAtlas().outlines, 0, outlines_bytes),
        };
        const group = wgpu.wgpuDeviceCreateBindGroup(self.device, &.{
            .nextInChain = null,
            .label = label("crowd_bake"),
            .layout = self.render_layout.?,
            .entryCount = entries.len,
            .entries = &entries,
        });
        defer wgpu.wgpuBindGroupRelease(group);
        const mesh = if (look.vat) |vat| vat.mesh else look.mesh;
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .nextInChain = null, .label = label("crowd_bake") });
        // The normals clear to "facing the viewer", the look to nothing: it is
        // premultiplied by coverage, so a card divides it back out.
        const colors = [_]wgpu.WGPURenderPassColorAttachment{
            .{ .view = atlas.view, .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED, .resolveTarget = null, .loadOp = wgpu.WGPULoadOp_Clear, .storeOp = wgpu.WGPUStoreOp_Store, .clearValue = .{ .r = 0.5, .g = 0.5, .b = 1.0, .a = 0 } },
            .{ .view = atlas.albedo_view, .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED, .resolveTarget = null, .loadOp = wgpu.WGPULoadOp_Clear, .storeOp = wgpu.WGPUStoreOp_Store, .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 0 } },
            .{ .view = atlas.glow_view, .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED, .resolveTarget = null, .loadOp = wgpu.WGPULoadOp_Clear, .storeOp = wgpu.WGPUStoreOp_Store, .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 0 } },
        };
        const depth_attachment = wgpu.WGPURenderPassDepthStencilAttachment{
            .view = depth_view,
            .depthLoadOp = wgpu.WGPULoadOp_Clear,
            .depthStoreOp = wgpu.WGPUStoreOp_Discard,
            .depthClearValue = 1.0,
            .depthReadOnly = @intFromBool(false),
            .stencilLoadOp = wgpu.WGPULoadOp_Undefined,
            .stencilStoreOp = wgpu.WGPUStoreOp_Undefined,
            .stencilClearValue = 0,
            .stencilReadOnly = @intFromBool(true),
        };
        const pass = passes.beginRender(encoder, &.{
            .nextInChain = null,
            .label = label("crowd_bake"),
            .colorAttachmentCount = colors.len,
            .colorAttachments = &colors,
            .depthStencilAttachment = &depth_attachment,
            .occlusionQuerySet = null,
            .timestampWrites = null,
        });
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.bake.?);
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, group, 0, null);
        wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, mesh.vertex_buffer, 0, @as(u64, mesh.vertex_count) * @sizeOf(Vertex));
        wgpu.wgpuRenderPassEncoderSetIndexBuffer(pass, mesh.index_buffer.?, wgpu.WGPUIndexFormat_Uint32, 0, @as(u64, mesh.index_count) * 4);
        wgpu.wgpuRenderPassEncoderDrawIndexed(pass, mesh.index_count, atlas_yaw_cells * atlas_pitch_cells, 0, 0, 0);
        passes.endRender(pass);
        self.measureOutlines(encoder, atlas);
        // Baked once and kept: one the graphics card refused is baked again by the next frame.
        if (!submit.submitEncoderChecked(self.queue, encoder, "crowd_bake")) return atlas.release();
        state.atlas = atlas;
        self.atlas_bakes += 1;
    }

    /// Record how the outline lies in each cell of an atlas that was just baked.
    fn measureOutlines(self: *CrowdDraw, encoder: wgpu.WGPUCommandEncoder, atlas: Atlas) void {
        const entries = [_]wgpu.WGPUBindGroupEntry{
            .{ .nextInChain = null, .binding = 0, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = atlas.view },
            bufferEntry(1, atlas.outlines, 0, outlines_bytes),
        };
        const group = wgpu.wgpuDeviceCreateBindGroup(self.device, &.{ .nextInChain = null, .label = label("crowd_outline"), .layout = self.outline_layout.?, .entryCount = entries.len, .entries = &entries });
        defer wgpu.wgpuBindGroupRelease(group);
        const pass = passes.beginCompute(encoder, &.{ .nextInChain = null, .label = label("crowd_outline"), .timestampWrites = null });
        wgpu.wgpuComputePassEncoderSetPipeline(pass, self.outline.?);
        wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 0, null);
        wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, atlas_yaw_cells, atlas_pitch_cells, 1);
        wgpu.wgpuComputePassEncoderEnd(pass);
        wgpu.wgpuComputePassEncoderRelease(pass);
    }

    fn ensureLayouts(self: *CrowdDraw) void {
        if (self.cull_layout == null) {
            const entries = [_]wgpu.WGPUBindGroupLayoutEntry{
                bufferLayout(0, wgpu.WGPUShaderStage_Compute, wgpu.WGPUBufferBindingType_ReadOnlyStorage),
                bufferLayout(1, wgpu.WGPUShaderStage_Compute, wgpu.WGPUBufferBindingType_Uniform),
                bufferLayout(2, wgpu.WGPUShaderStage_Compute, wgpu.WGPUBufferBindingType_Storage),
                bufferLayout(3, wgpu.WGPUShaderStage_Compute, wgpu.WGPUBufferBindingType_Storage),
                bufferLayout(4, wgpu.WGPUShaderStage_Compute, wgpu.WGPUBufferBindingType_Storage),
                bufferLayout(5, wgpu.WGPUShaderStage_Compute, wgpu.WGPUBufferBindingType_Storage),
            };
            self.cull_layout = pipeline_share.bindGroupLayout(self.device, &.{ .nextInChain = null, .label = label("crowd_cull"), .entryCount = entries.len, .entries = &entries });
        }
        if (self.render_layout == null) {
            var atlas_entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
            atlas_entry.binding = 4;
            atlas_entry.visibility = wgpu.WGPUShaderStage_Fragment;
            atlas_entry.texture = .{ .nextInChain = null, .sampleType = wgpu.WGPUTextureSampleType_Float, .viewDimension = wgpu.WGPUTextureViewDimension_2D, .multisampled = @intFromBool(false) };
            var sampler_entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
            sampler_entry.binding = 5;
            sampler_entry.visibility = wgpu.WGPUShaderStage_Fragment;
            sampler_entry.sampler = .{ .nextInChain = null, .type = wgpu.WGPUSamplerBindingType_Filtering };
            // The card's look: albedo + metal, glow + roughness.
            var albedo_entry = atlas_entry;
            albedo_entry.binding = 6;
            var glow_entry = atlas_entry;
            glow_entry.binding = 7;
            const entries = [_]wgpu.WGPUBindGroupLayoutEntry{
                bufferLayout(0, wgpu.WGPUShaderStage_Vertex, wgpu.WGPUBufferBindingType_ReadOnlyStorage),
                bufferLayout(1, wgpu.WGPUShaderStage_Vertex | wgpu.WGPUShaderStage_Fragment, wgpu.WGPUBufferBindingType_Uniform),
                bufferLayout(2, wgpu.WGPUShaderStage_Vertex, wgpu.WGPUBufferBindingType_ReadOnlyStorage),
                bufferLayout(3, wgpu.WGPUShaderStage_Vertex, wgpu.WGPUBufferBindingType_ReadOnlyStorage),
                atlas_entry,
                sampler_entry,
                albedo_entry,
                glow_entry,
                bufferLayout(8, wgpu.WGPUShaderStage_Vertex, wgpu.WGPUBufferBindingType_ReadOnlyStorage),
            };
            self.render_layout = pipeline_share.bindGroupLayout(self.device, &.{ .nextInChain = null, .label = label("crowd_draw"), .entryCount = entries.len, .entries = &entries });
        }
        if (self.sampler == null) {
            self.sampler = wgpu.wgpuDeviceCreateSampler(self.device, &.{
                .nextInChain = null,
                .label = label("crowd_atlas"),
                .addressModeU = wgpu.WGPUAddressMode_ClampToEdge,
                .addressModeV = wgpu.WGPUAddressMode_ClampToEdge,
                .addressModeW = wgpu.WGPUAddressMode_ClampToEdge,
                .magFilter = wgpu.WGPUFilterMode_Linear,
                .minFilter = wgpu.WGPUFilterMode_Linear,
                .mipmapFilter = wgpu.WGPUMipmapFilterMode_Nearest,
                .lodMinClamp = 0,
                .lodMaxClamp = 32,
                .compare = wgpu.WGPUCompareFunction_Undefined,
                .maxAnisotropy = 1,
            });
        }
        if (self.cull_pipeline == null) {
            const module = createShaderModule(self.device, "crowd_cull", cull_source);
            defer pipeline_share.releaseShaderModule(module);
            // Group 1: the occluders' pyramid (`depth_pyramid.zig`).
            const occluders = depth_pyramid.testLayoutOf(self.device);
            defer pipeline_share.releaseBindGroupLayout(occluders);
            const layouts = [_]wgpu.WGPUBindGroupLayout{ self.cull_layout.?, occluders };
            const layout = pipeline_share.pipelineLayout(self.device, &.{ .nextInChain = null, .label = label("crowd_cull"), .bindGroupLayoutCount = layouts.len, .bindGroupLayouts = &layouts });
            defer pipeline_share.releasePipelineLayout(layout);
            self.cull_pipeline = pipeline_share.computePipeline(self.device, &.{
                .nextInChain = null,
                .label = label("crowd_cull"),
                .layout = layout,
                .compute = .{ .nextInChain = null, .module = module, .entryPoint = label("cs_cull"), .constantCount = 0, .constants = null },
            });
        }
    }

    /// The main pipelines for this frame's target and animation, and the
    /// shadow one, each built the first frame it is needed — every main one
    /// is a full compile of `pbr.wgsl`. What this gives is drawn with: the scene's
    /// own, or while a person watches those for the other kind of sun
    /// (`ForwardPipeline.eitherOf`).
    fn ensurePipelines(self: *CrowdDraw, pipeline: *forward.ForwardPipeline, hdr: bool, toon: bool, holes: bool, vat: bool, lod: bool, impostors: bool, card_shadows: bool, plain_shadows: bool) MainDrawn {
        const soft_sun = pipeline.soft_sun;
        const suns = &self.main[@backingInt(pipeline.weathered)][@intFromBool(hdr)][@intFromBool(toon)][@intFromBool(holes)][@intFromBool(pipeline.probes)];
        const recipe = Recipe{
            .device = self.device,
            .layouts = .{ pipeline.scene_bind_group_layout, pipeline.material_bind_group_layout, self.render_layout.? },
            .format = if (hdr) pipeline.hdr_format else pipeline.surface_format,
            .hdr = hdr,
            .lit = undefined,
            .suns = if (pipeline.hardSunOnly()) .hard else .both,
            .stage = undefined,
        };
        var parsed: wgpu.WGPUShaderModule = null;
        defer if (parsed != null) pipeline_share.releaseShaderModule(parsed);
        var drawn: MainDrawn = .initFill(null);
        for ([_]MainStage{ if (vat) .vat else .mesh, .vat_lod, .impostor }, [_]bool{ true, lod, impostors }) |stage, needed| {
            if (!needed) continue;
            const own = suns[@intFromBool(soft_sun)].getPtr(stage);
            const other = suns[@intFromBool(!soft_sun)].getPtr(stage);
            var one = recipe;
            one.stage = stage;
            // A card isn't in the picture of the bounced light (`IndirectDraw.seen`).
            one.lit = forward.litConstants(toon, holes) ++ forward.probeConstants(pipeline.probes, stage == .impostor) ++ forward.weatherConstants(pipeline.weathered, false) ++ forward.sunConstants(soft_sun);
            // Parsed once for all that this frame makes; a thread parses its own.
            if (own.pipeline == null and own.order == null and !(pipeline.makesDo() and other.pipeline != null)) {
                if (parsed == null) parsed = recipe.createModule();
                one.module = parsed;
            }
            const there = pipeline.eitherOf(own, other, pipeline.misses(soft_sun), .{ .crowd = one });
            drawn.set(stage, if (there != null) there else null);
        }
        const casters = [throwers.len]bool{ true, true, vat, vat, lod, lod, plain_shadows, card_shadows };
        self.ensureShadows(pipeline, .whole, casters);
        // With a coat in the scene the same for its maps, before it is in view (`warmCoatShadows`).
        if (pipeline.short_shadow_pipelines != null) self.ensureShadows(pipeline, .short, casters);
        if ((pipeline.probes or pipeline.ahead.waits) and ((if (vat) self.seen_vat == null else self.seen == null) or (lod and self.seen_vat_lod == null))) {
            const module = createShaderModule(self.device, "crowd_seen", seen_source);
            defer pipeline_share.releaseShaderModule(module);
            const layouts = [_]wgpu.WGPUBindGroupLayout{ pipeline.shadow_bind_group_layout, self.render_layout.? };
            // As the main pass draws them: not from behind.
            if (!vat and self.seen == null) self.seen = createRenderPipeline(self.device, module, &layouts, "vs_crowd_seen", "fs_crowd_seen", &.{light_depth.faces_format}, true, .back);
            if (vat and self.seen_vat == null) self.seen_vat = createRenderPipeline(self.device, module, &layouts, "vs_crowd_seen_vat", "fs_crowd_seen", &.{light_depth.faces_format}, true, .back);
            if (lod and self.seen_vat_lod == null) self.seen_vat_lod = createRenderPipeline(self.device, module, &layouts, "vs_crowd_seen_vat_lod", "fs_crowd_seen", &.{light_depth.faces_format}, true, .back);
        }
        return drawn;
    }

    /// Have what draws the casters that `wanted` names (`throwers`) into maps of one kind.
    fn ensureShadows(self: *CrowdDraw, pipeline: *const forward.ForwardPipeline, map: forward.MapDepth, wanted: [throwers.len]bool) void {
        var module: wgpu.WGPUShaderModule = null;
        defer if (module != null) pipeline_share.releaseShaderModule(module);
        inline for (throwers, wanted) |thrower, wants| {
            const slot = &@field(self, thrower.slot)[@backingInt(map)];
            if (wants and slot.* == null) {
                if (module == null) module = createShaderModule(self.device, "crowd_shadow", shadow_source);
                const layouts = [_]wgpu.WGPUBindGroupLayout{ pipeline.shadow_bind_group_layout, self.render_layout.? };
                slot.* = createLitPipeline(self.device, module, &.{}, &layouts, thrower.vertex, thrower.fragment, &.{}, thrower.mesh, thrower.cull, map);
            }
        }
    }

    /// The crowds' shadows on hair: the same casters for the maps that a hair asks, once there are any
    /// (`ForwardPipeline.ensureCoatMaps`). After the frame's draws are collected.
    pub fn shadowsOnCoats(self: *CrowdDraw, pipeline: *const forward.ForwardPipeline) void {
        if (pipeline.coat_maps.layers == 0) return;
        var wanted: [throwers.len]bool = undefined;
        inline for (throwers, &wanted) |thrower, *wants| wants.* = @field(self, thrower.slot)[@backingInt(forward.MapDepth.whole)] != null;
        self.ensureShadows(pipeline, .short, wanted);
    }

    fn ensureBakePipeline(self: *CrowdDraw) void {
        if (self.bake != null) return;
        const module = createShaderModule(self.device, "crowd_bake", bake_source);
        defer pipeline_share.releaseShaderModule(module);
        const layouts = [_]wgpu.WGPUBindGroupLayout{self.render_layout.?};
        self.bake = createRenderPipeline(self.device, module, &layouts, "vs_bake", "fs_bake", &.{ atlas_format, atlas_format, atlas_glow_format }, true, .none);

        var atlas_entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
        atlas_entry.binding = 0;
        atlas_entry.visibility = wgpu.WGPUShaderStage_Compute;
        atlas_entry.texture = .{ .nextInChain = null, .sampleType = wgpu.WGPUTextureSampleType_Float, .viewDimension = wgpu.WGPUTextureViewDimension_2D, .multisampled = @intFromBool(false) };
        const entries = [_]wgpu.WGPUBindGroupLayoutEntry{ atlas_entry, bufferLayout(1, wgpu.WGPUShaderStage_Compute, wgpu.WGPUBufferBindingType_Storage) };
        self.outline_layout = pipeline_share.bindGroupLayout(self.device, &.{ .nextInChain = null, .label = label("crowd_outline"), .entryCount = entries.len, .entries = &entries });
        const outline_module = createShaderModule(self.device, "crowd_outline", outline_source);
        defer pipeline_share.releaseShaderModule(outline_module);
        const layout = pipeline_share.pipelineLayout(self.device, &.{ .nextInChain = null, .label = label("crowd_outline"), .bindGroupLayoutCount = 1, .bindGroupLayouts = &[_]wgpu.WGPUBindGroupLayout{self.outline_layout.?} });
        defer pipeline_share.releasePipelineLayout(layout);
        self.outline = pipeline_share.computePipeline(self.device, &.{
            .nextInChain = null,
            .label = label("crowd_outline"),
            .layout = layout,
            .compute = .{ .nextInChain = null, .module = outline_module, .entryPoint = label("cs_outline"), .constantCount = 0, .constants = null },
        });
    }
};

const common_source = @embedFile("../shaders/crowd_common.wgsl");
const placed_source = @embedFile("../shaders/crowd_placed.wgsl");
const cull_source = common_source ++ @embedFile("../shaders/crowd_rows.wgsl") ++ depth_pyramid.hidden_source ++ @embedFile("../shaders/crowd_cull.wgsl");
/// What draws one kind of caster, for each kind of map.
const ShadowPair = [forward.MapDepth.count]?wgpu.WGPURenderPipeline;

/// The kinds of caster: the field that holds each one's pipelines, and how it is drawn.
const throwers = [_]struct { slot: []const u8, vertex: []const u8, fragment: ?[]const u8 = null, mesh: bool = true, cull: FaceCull }{
    .{ .slot = "shadow", .vertex = "vs_crowd_shadow", .cull = .back },
    .{ .slot = "shadow_open", .vertex = "vs_crowd_shadow", .cull = .none },
    .{ .slot = "shadow_vat", .vertex = "vs_crowd_shadow_vat", .cull = .none },
    .{ .slot = "shadow_vat_closed", .vertex = "vs_crowd_shadow_vat", .cull = .back },
    .{ .slot = "shadow_vat_lod", .vertex = "vs_crowd_shadow_vat_lod", .cull = .none },
    .{ .slot = "shadow_vat_lod_closed", .vertex = "vs_crowd_shadow_vat_lod", .cull = .back },
    .{ .slot = "shadow_card", .vertex = "vs_card_shadow", .mesh = false, .cull = .none },
    .{ .slot = "shadow_card_cut", .vertex = "vs_card_shadow_cut", .fragment = "fs_card_shadow_cut", .mesh = false, .cull = .none },
};

const shadow_source = common_source ++ placed_source ++ @embedFile("../shaders/crowd_shadow.wgsl");
const seen_source = shadow_source ++ @embedFile("../shaders/light_faces.wgsl") ++ @embedFile("../shaders/crowd_seen.wgsl");
const bake_source = common_source ++ placed_source ++ @embedFile("../shaders/crowd_bake.wgsl");
const outline_source = @embedFile("../shaders/crowd_outline.wgsl");
/// The crowd's main stages spliced into the forward pipeline's module, as a
/// custom material is (`custom_module.zig`).
pub const main_source = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/environment.wgsl") ++ @embedFile("../shaders/light_probes.wgsl") ++ @embedFile("../shaders/vertex_io.wgsl") ++
    common_source ++ placed_source ++ @embedFile("../shaders/crowd_vs.wgsl") ++ @embedFile("../shaders/tonemap.wgsl") ++ @embedFile("../shaders/sun_meets.wgsl") ++ @embedFile("../shaders/pbr.wgsl") ++ sun_asks.own;

/// The atlas: normals in RGB, coverage in alpha (and the look's albedo +
/// metal, premultiplied by coverage).
const atlas_format = wgpu.WGPUTextureFormat_RGBA8Unorm;
/// The look's glow + roughness, premultiplied by coverage: a glow is
/// radiance past 1.
const atlas_glow_format = wgpu.WGPUTextureFormat_RGBA16Float;

/// The parameters of one crowd for one frame: `rows` live rows of a crowd
/// of `capacity`, `followers` each, lists of `list_stride` words.
pub fn paramsFor(look: Look, cull: *const Cull, rows: u32, followers: u32, capacity: u32, list_stride: u32) Params {
    var params = Params{};
    const per_unit = followers + 1;
    params.counts = .{ rows, followers, capacity, rows * per_unit };
    params.lists = .{ list_stride, cull.cascade_count, cull.sphere_count, @intFromBool(cull.enabled) };
    const wide = @max(look.wide, 0.01);
    const tall = @max(look.tall, 0.01);
    // Where the unit's box is, in its own frame, feet at 0.
    var scale_x = wide;
    var scale_y = tall;
    var lift = tall * 0.5;
    var box = look.bounds;
    // What the unit is culled by: every pose it may show.
    var reach = look.bounds;
    if (look.vat) |vat| {
        box = vat.bounds;
        reach = vat.reach orelse vat.bounds;
        const model_height = @max(box.max[1] - box.min[1], 0.001);
        scale_x = tall / model_height;
        scale_y = scale_x;
        lift = -box.min[1] * scale_x;
        params.vat = .{ vat.vertex_count, vat.walk_first, vat.walk_frames, vat.idle_first };
        // A unit idles below a tenth of a metre a second.
        params.vat_more = .{ @floatFromInt(vat.idle_frames), vat.fps, 0, 0.1 };
        if (look.model_look) params.look = .{ 1, vat.look_first, 0, 0 };
        // Attack and climb (docs/SCALE.md -> "Attack and climb"): the cull
        // pass decides which a unit shows; a clip not baked shows neither.
        params.clips = .{ vat.attack_first, vat.attack_frames, vat.climb_first, vat.climb_frames };
        if (vat.attack_frames > 0 and look.attack_range > 0) {
            params.act[0] = encodeAttackables(&params, look.attackables, cull.camera);
            params.act_more[0] = look.attack_range;
        }
        if (vat.climb_frames > 0) params.act_more[1] = @max(look.climb_threshold, 0);
        // The mid-distance mesh, at this scale and these frames.
        if (look.lod) |lod| {
            if (look.lod_distance > 0) {
                params.act[1] = lod.vertex_count;
                params.act[2] = lod.look_first;
                params.act[3] = 1;
                params.act_more[2] = look.lod_distance;
                params.act_more[3] = look.lod_distance * lod_mesh_shadow_reach;
            }
        }
    }
    params.size = .{ scale_x, scale_y, 0, look.impostor_distance };
    params.inverse = .{ 1.0 / scale_x, 1.0 / scale_y, 0, lift };
    const half = [3]f32{
        (box.max[0] - box.min[0]) * 0.5 * scale_x,
        (box.max[1] - box.min[1]) * 0.5 * scale_y,
        (box.max[2] - box.min[2]) * 0.5 * scale_x,
    };
    const centre = [3]f32{
        (box.max[0] + box.min[0]) * 0.5 * scale_x,
        (box.max[1] + box.min[1]) * 0.5 * scale_y + lift,
        (box.max[2] + box.min[2]) * 0.5 * scale_x,
    };
    const body = @sqrt(half[0] * half[0] + half[1] * half[1] + half[2] * half[2]) + @sqrt(centre[0] * centre[0] + centre[2] * centre[2]);
    // The cull sphere is around every pose (an attack rears up past the
    // walk); the card and its atlas keep the walk and idle's box.
    const reach_half = [3]f32{
        (reach.max[0] - reach.min[0]) * 0.5 * scale_x,
        (reach.max[1] - reach.min[1]) * 0.5 * scale_y,
        (reach.max[2] - reach.min[2]) * 0.5 * scale_x,
    };
    const reach_centre = [3]f32{
        (reach.max[0] + reach.min[0]) * 0.5 * scale_x,
        (reach.max[1] + reach.min[1]) * 0.5 * scale_y + lift,
        (reach.max[2] + reach.min[2]) * 0.5 * scale_x,
    };
    const reach_body = @sqrt(reach_half[0] * reach_half[0] + reach_half[1] * reach_half[1] + reach_half[2] * reach_half[2]) + @sqrt(reach_centre[0] * reach_centre[0] + reach_centre[2] * reach_centre[2]);
    // Followers: a loose file a little wider than the unit, bobbing a tenth
    // of its height — a primitive's only motion. A vertex-animated unit's
    // walk is its motion, and a bob lifted its feet off the ground.
    const bob = if (followers > 0 and look.vat == null) tall * 0.1 else 0;
    params.follow = .{ wide * 1.1, wide * 2.5, bob, @bitCast(look.seed) };
    params.size[2] = reach_body + bob;
    params.inverse[2] = reach_centre[1];
    params.camera = .{ cull.camera[0], cull.camera[1], cull.camera[2], cull.time };
    params.eye = cull.eye;
    params.planes = cull.planes;
    for (0..max_cascades) |cascade| {
        for (0..6) |plane| params.cascade_planes[cascade * 6 + plane] = cull.cascade_planes[cascade][plane];
    }
    params.spheres = cull.spheres;
    params.under = cull.under;
    const lit = cull.light[0] != 0 or cull.light[1] != 0 or cull.light[2] != 0;
    params.slices = .{ cull.forward[0], cull.forward[1], cull.forward[2], if (cull.slices and lit) 1 else 0 };
    params.sun = .{ cull.light[0], cull.light[1], cull.light[2], std.math.clamp(cull.floor, -unbounded, unbounded) };
    params.cascade_slabs = cull.cascade_slabs;
    const material = look.material;
    params.albedo = .{ material.albedo[0], material.albedo[1], material.albedo[2], material.alpha };
    params.pbr = .{ material.metallic, material.roughness, material.occlusion, 1 };
    params.emissive = .{ material.emissive[0], material.emissive[1], material.emissive[2], material.normal_scale };
    params.flags = .{ if (material.unlit) 1 else 0, material.alpha_cutoff, @floatFromInt(material.style), @floatFromInt(@as(u32, material.turned_away) << 4) };
    params.atlas = .{ @floatFromInt(atlas_yaw_cells), @floatFromInt(atlas_pitch_cells), body, centre[1] };
    // About the card's centre, which stands on the feet: a model whose box is
    // off its origin sideways widens it by the offset.
    params.box = .{ half[0] + @abs(centre[0]), half[1], half[2] + @abs(centre[2]), 0 };
    return params;
}

/// **What the units attack, for the cull pass** (`attackables` in
/// `Params`): the `max_attackables` nearest the camera (by the distance from
/// it to each footprint's edge, ties in the list's order), each as its centre,
/// half extents (a disc's half z below 0) and the turn into its own frame —
/// the arithmetic `Footprint.distanceTo` does, so a unit shows its attack
/// where the simulation counts it. Answers how many were written.
pub fn encodeAttackables(params: *Params, attackables: []const Attackable, camera: [3]f32) u32 {
    var chosen: [max_attackables]u32 = undefined;
    var distances: [max_attackables]f32 = undefined;
    var count: u32 = 0;
    for (attackables, 0..) |target, index| {
        const distance = target.shape.distanceTo(camera[0], camera[2]);
        if (count == max_attackables and !(distance < distances[count - 1])) continue;
        // Insert in order: farther ones move one down, the last falls off.
        var slot: u32 = if (count < max_attackables) count else count - 1;
        while (slot > 0 and distances[slot - 1] > distance) : (slot -= 1) {
            distances[slot] = distances[slot - 1];
            chosen[slot] = chosen[slot - 1];
        }
        distances[slot] = distance;
        chosen[slot] = @intCast(index);
        if (count < max_attackables) count += 1;
    }
    for (chosen[0..count], 0..) |index, slot| {
        const shape = attackables[index].shape;
        const across = math.rotate(shape.inverse, math.vec3(1, 0, 0));
        const along = math.rotate(shape.inverse, math.vec3(0, 0, 1));
        params.attackables[slot * 2] = .{ shape.centre_x, shape.centre_z, shape.half_x, if (shape.round) -1 else shape.half_z };
        params.attackables[slot * 2 + 1] = .{ across[0], along[0], across[2], along[2] };
    }
    return count;
}

/// The cull pass's footprint test, mirrored (`attack_distance` in
/// `shaders/crowd_cull.wgsl`): metres from the ground point `(x, z)` to the
/// edge of encoded attackable `slot`, 0 inside.
pub fn encodedDistance(params: *const Params, slot: u32, x: f32, z: f32) f32 {
    const shape = params.attackables[slot * 2];
    const turn = params.attackables[slot * 2 + 1];
    const dx = x - shape[0];
    const dz = z - shape[1];
    if (shape[3] < 0) return @max(@sqrt(dx * dx + dz * dz) - shape[2], 0);
    const out_x = @max(@abs(turn[0] * dx + turn[1] * dz) - shape[2], 0);
    const out_z = @max(@abs(turn[2] * dx + turn[3] * dz) - shape[3], 0);
    return @sqrt(out_x * out_x + out_z * out_z);
}

/// lowbias32 (Chris Wellons), `crowd_hash` in `shaders/crowd_common.wgsl`.
pub fn crowdHash(value: u32) u32 {
    var bits = value;
    bits ^= bits >> 16;
    bits *%= 0x7feb352d;
    bits ^= bits >> 15;
    bits *%= 0x846ca68b;
    bits ^= bits >> 16;
    return bits;
}

/// `unit_float` in `shaders/crowd_common.wgsl`: [0, 1) from a hash.
pub fn unitFloat(bits: u32) f32 {
    return @as(f32, @floatFromInt(bits >> 8)) * (1.0 / 16777216.0);
}

/// The salt of a unit's own walk offset (`crowd_rows.wgsl`).
pub const leader_phase_salt: u32 = 0x5BD1E995;

/// **How far out of step a vertex-animated unit walks** (`crowd_rows.wgsl`):
/// its row's walk phase plus this, from its stable id and the crowd's seed,
/// so a wave spawned on one phase — every unit at 0 — ripples instead of
/// marching in step. Draw-only, constant per unit: the walk still advances
/// one cycle per 1.2 m, so a planted foot stays planted.
pub fn leaderPhaseOffset(id: u32, seed: u32) f32 {
    return unitFloat(crowdHash(id ^ leader_phase_salt ^ seed));
}

/// Bytes of a crowd's rows: a word a field, then the alive bytes.
pub fn rowsBytes(capacity: u32) u64 {
    return @as(u64, capacity) * 4 * row_state_field + std.mem.alignForward(u64, capacity, 4);
}

/// Bytes of the placed records for `instances` (two vec4 each).
pub fn placedBytes(instances: u32) u64 {
    return @as(u64, @max(instances, 1)) * 32;
}

/// The counts in a mapped args buffer.
fn readCounts(buffer: wgpu.WGPUBuffer, considered: u32) ?Counts {
    const bytes = wgpu.wgpuBufferGetConstMappedRange(buffer, 0, args_bytes) orelse return null;
    const words: [*]const u32 = @ptrCast(@alignCast(bytes));
    var counts = Counts{ .valid = true, .considered = considered };
    counts.mesh = words[section_mesh * args_words + 1];
    counts.lod = words[section_lod * args_words + 1];
    counts.impostor = words[section_impostor * args_words + 1];
    for (0..forward.under_list) |list| {
        counts.shadow[list] = words[(section_cascade + list) * args_words + 1];
        counts.lod_shadow[list] = words[(section_lod_cascade + list) * args_words + 1];
        counts.card_shadow[list] = words[(section_card_cascade + list) * args_words + 1];
    }
    counts.shadow[forward.under_list] = words[section_under * args_words + 1];
    counts.lod_shadow[forward.under_list] = words[section_under_lod * args_words + 1];
    counts.card_shadow[forward.under_list] = words[section_under_card * args_words + 1];
    counts.occluded = words[occluded_slot * args_words + 1];
    return counts;
}

fn label(text: []const u8) wgpu.WGPUStringView {
    return .{ .data = text.ptr, .length = text.len };
}

fn createBuffer(device: wgpu.WGPUDevice, name: []const u8, usage: u64, size: u64) wgpu.WGPUBuffer {
    return wgpu.wgpuDeviceCreateBuffer(device, &.{
        .nextInChain = null,
        .label = label(name),
        .usage = usage,
        .size = size,
        .mappedAtCreation = @intFromBool(false),
    });
}

fn createAtlas(device: wgpu.WGPUDevice, width: u32, height: u32, key: u64, id: u64) Atlas {
    const texture = createAtlasTexture(device, "crowd_atlas", width, height, atlas_format);
    const albedo = createAtlasTexture(device, "crowd_atlas_albedo", width, height, atlas_format);
    const glow = createAtlasTexture(device, "crowd_atlas_glow", width, height, atlas_glow_format);
    return .{
        .texture = texture,
        .view = wgpu.wgpuTextureCreateView(texture, null),
        .albedo_texture = albedo,
        .albedo_view = wgpu.wgpuTextureCreateView(albedo, null),
        .glow_texture = glow,
        .glow_view = wgpu.wgpuTextureCreateView(glow, null),
        .outlines = createBuffer(device, "crowd_outlines", wgpu.WGPUBufferUsage_Storage, outlines_bytes),
        .key = key,
        .id = id,
    };
}

fn createAtlasTexture(device: wgpu.WGPUDevice, name: []const u8, width: u32, height: u32, format: wgpu.WGPUTextureFormat) wgpu.WGPUTexture {
    return wgpu.wgpuDeviceCreateTexture(device, &.{
        .nextInChain = null,
        .label = label(name),
        .usage = wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_TextureBinding,
        .dimension = wgpu.WGPUTextureDimension_2D,
        .size = .{ .width = width, .height = height, .depthOrArrayLayers = 1 },
        .format = format,
        .mipLevelCount = 1,
        .sampleCount = 1,
        .viewFormatCount = 0,
        .viewFormats = null,
    });
}

/// A buffer in a bind group.
pub fn bufferEntry(binding: u32, buffer: wgpu.WGPUBuffer, offset: u64, size: u64) wgpu.WGPUBindGroupEntry {
    return .{ .nextInChain = null, .binding = binding, .buffer = buffer, .offset = offset, .size = size, .sampler = null, .textureView = null };
}

/// A buffer in a bind group's layout.
pub fn bufferLayout(binding: u32, visibility: u64, kind: wgpu.WGPUBufferBindingType) wgpu.WGPUBindGroupLayoutEntry {
    var entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
    entry.binding = binding;
    entry.visibility = visibility;
    entry.buffer = .{ .nextInChain = null, .type = kind, .hasDynamicOffset = @intFromBool(false), .minBindingSize = 0 };
    return entry;
}

/// A WGSL module, shared by its source (`pipeline_share.zig`).
pub fn createShaderModule(device: wgpu.WGPUDevice, name: []const u8, source: []const u8) wgpu.WGPUShaderModule {
    var wgsl = wgpu.WGPUShaderSourceWGSL{
        .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
        .code = label(source),
    };
    return pipeline_share.shaderModule(device, &.{ .nextInChain = @ptrCast(&wgsl), .label = label(name) });
}

/// Which faces a crowd pipeline culls.
const FaceCull = enum { back, none };

/// A crowd render pipeline: `fragment` null is depth-only (a shadow pass);
/// `formats` its colour targets (none for a depth-only stage); `mesh` false
/// pulls no vertex buffer (a card).
fn createRenderPipeline(
    device: wgpu.WGPUDevice,
    module: wgpu.WGPUShaderModule,
    layouts: []const wgpu.WGPUBindGroupLayout,
    vertex_entry: []const u8,
    fragment_entry: ?[]const u8,
    formats: []const wgpu.WGPUTextureFormat,
    mesh: bool,
    cull_mode: FaceCull,
) wgpu.WGPURenderPipeline {
    return createLitPipeline(device, module, &.{}, layouts, vertex_entry, fragment_entry, formats, mesh, cull_mode, .whole);
}

/// `createRenderPipeline` with the fragment stage's `override`s set
/// (`forward_pipeline.litConstants`).
fn createLitPipeline(
    device: wgpu.WGPUDevice,
    module: wgpu.WGPUShaderModule,
    overrides: []const wgpu.WGPUConstantEntry,
    layouts: []const wgpu.WGPUBindGroupLayout,
    vertex_entry: []const u8,
    fragment_entry: ?[]const u8,
    formats: []const wgpu.WGPUTextureFormat,
    mesh: bool,
    cull_mode: FaceCull,
    map: forward.MapDepth,
) wgpu.WGPURenderPipeline {
    const layout = pipeline_share.pipelineLayout(device, &.{ .nextInChain = null, .label = label(vertex_entry), .bindGroupLayoutCount = layouts.len, .bindGroupLayouts = layouts.ptr });
    defer pipeline_share.releasePipelineLayout(layout);
    const attributes = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 0, .shaderLocation = 0 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 12, .shaderLocation = 1 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x2, .offset = 24, .shaderLocation = 2 },
    };
    // A depth-only stage reads the position alone.
    const attribute_count: usize = if (fragment_entry == null) 1 else attributes.len;
    const buffers = [_]wgpu.WGPUVertexBufferLayout{
        .{ .arrayStride = @sizeOf(Vertex), .stepMode = wgpu.WGPUVertexStepMode_Vertex, .attributeCount = attribute_count, .attributes = &attributes },
    };
    const blend = wgpu.WGPUBlendState{
        .color = .{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = wgpu.WGPUBlendFactor_Zero, .operation = wgpu.WGPUBlendOperation_Add },
        .alpha = .{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = wgpu.WGPUBlendFactor_Zero, .operation = wgpu.WGPUBlendOperation_Add },
    };
    var targets: [3]wgpu.WGPUColorTargetState = undefined;
    std.debug.assert(formats.len <= targets.len);
    for (formats, targets[0..formats.len]) |format, *target| {
        // Whole numbers don't blend.
        target.* = .{ .nextInChain = null, .format = format, .blend = if (format == light_depth.faces_format) null else &blend, .writeMask = wgpu.WGPUColorWriteMask_All };
    }
    const keep = wgpu.WGPUStencilFaceState{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep };
    const depth = wgpu.WGPUDepthStencilState{
        .nextInChain = null,
        .format = map.format(),
        .depthWriteEnabled = @intFromBool(true),
        .depthCompare = wgpu.WGPUCompareFunction_Less,
        .stencilFront = keep,
        .stencilBack = keep,
        .stencilReadMask = 0xFF,
        .stencilWriteMask = 0xFF,
        .depthBias = 0,
        .depthBiasSlopeScale = 0,
        .depthBiasClamp = 0,
    };
    const fragment_state: ?wgpu.WGPUFragmentState = if (fragment_entry) |entry| .{
        .nextInChain = null,
        .module = module,
        .entryPoint = label(entry),
        .constantCount = overrides.len,
        .constants = overrides.ptr,
        // A shadow's fragment stage (an alpha test) writes no colour.
        .targetCount = formats.len,
        .targets = if (formats.len == 0) null else &targets,
    } else null;
    return pipeline_share.renderPipeline(device, &.{
        .nextInChain = null,
        .label = label(vertex_entry),
        .layout = layout,
        .vertex = .{
            .nextInChain = null,
            .module = module,
            .entryPoint = label(vertex_entry),
            .constantCount = 0,
            .constants = null,
            .bufferCount = if (mesh) buffers.len else 0,
            .buffers = if (mesh) &buffers else null,
        },
        .primitive = .{
            .nextInChain = null,
            // A card's shadow is a strip (`strip_corner` in crowd_shadow.wgsl).
            .topology = if (!mesh and formats.len == 0) wgpu.WGPUPrimitiveTopology_TriangleStrip else wgpu.WGPUPrimitiveTopology_TriangleList,
            .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined,
            .frontFace = wgpu.WGPUFrontFace_CCW,
            .cullMode = if (cull_mode == .back) wgpu.WGPUCullMode_Back else wgpu.WGPUCullMode_None,
            .unclippedDepth = @intFromBool(false),
        },
        .depthStencil = &depth,
        .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
        .fragment = if (fragment_state) |*state| state else null,
    });
}

test {
    _ = @import("crowd_draw_tests.zig");
}
