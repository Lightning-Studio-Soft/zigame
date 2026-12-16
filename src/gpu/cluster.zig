/// Clustered Forward light culling — assigns lights to frustum clusters.
///
/// Divides the view frustum into a 3D grid of clusters (X × Y × Z slices).
/// Z slices use logarithmic distribution for near-plane precision.
/// Each cluster stores which lights affect it, so the fragment shader
/// only evaluates relevant lights — enabling thousands of lights at high FPS.
///
/// GPU buffers produced:
/// - `light_indices`: flat array of u32 light indices
/// - `cluster_offsets`: per-cluster vec2<u32> (offset into indices, count)
const std = @import("std");
const math = @import("../math/vec.zig");
const zm = @import("zmath");
const light_mod = @import("../scene/light/light.zig");
const constants = @import("constants.zig");

const GpuLight = light_mod.GpuLight;
const Vec = math.Vec;
const Mat = math.Mat;

pub const CLUSTER_X = constants.CLUSTER_X;
pub const CLUSTER_Y = constants.CLUSTER_Y;
pub const CLUSTER_Z = constants.CLUSTER_Z;
pub const TOTAL_CLUSTERS = constants.TOTAL_CLUSTERS;
const NEAR_OFFSET = constants.NEAR_OFFSET;

/// Per-cluster offset and count into the flat light index array.
/// Matches WGSL: `struct ClusterOffset { offset: u32, count: u32 }`
pub const ClusterOffset = extern struct {
    offset: u32 = 0,
    count: u32 = 0,
};

/// Parameters for cluster Z-slicing (logarithmic).
///
/// Formula: slice = log2(z * B + O) * S
/// where B = (1 - O) / N, O = (F - N * 2^(GridSizeZ/S)) / (F - N)
/// N = near + near_offset, S = distribution_scale.
///
/// We use the equivalent: slice = CLUSTER_Z * log(depth / effective_near) / log(effective_far / effective_near)
/// with effective_near = z_near + near_offset to avoid wasting slices at the near plane.
/// The last slice covers [slice_far, z_far] as a catch-all.
pub const ClusterParams = struct {
    z_near: f32,
    z_far: f32,
    /// Effective near for slicing (z_near + near_offset).
    effective_near: f32,
    /// Precomputed: log(z_far / effective_near)
    log_ratio: f32,
    screen_width: f32,
    screen_height: f32,
};

/// Result of cluster light assignment — ready for GPU upload.
pub const ClusterData = struct {
    /// Flat array of light indices across all clusters.
    light_indices: []u32,
    /// Per-cluster offset+count. Length = TOTAL_CLUSTERS.
    offsets: []ClusterOffset,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *ClusterData) void {
        self.allocator.free(self.light_indices);
        self.allocator.free(self.offsets);
    }

    /// Get light_indices as raw bytes for GPU upload.
    pub fn indicesBytes(self: *const ClusterData) []const u8 {
        if (self.light_indices.len == 0) return &.{};
        const byte_ptr: [*]const u8 = @ptrCast(self.light_indices.ptr);
        return byte_ptr[0 .. self.light_indices.len * @sizeOf(u32)];
    }

    /// Get offsets as raw bytes for GPU upload.
    pub fn offsetsBytes(self: *const ClusterData) []const u8 {
        const byte_ptr: [*]const u8 = @ptrCast(self.offsets.ptr);
        return byte_ptr[0 .. TOTAL_CLUSTERS * @sizeOf(ClusterOffset)];
    }
};

/// AABB in view space for a cluster.
const ClusterAABB = struct {
    min: Vec,
    max: Vec,
};

/// What a projection matrix says about depth: where its near and far planes
/// are, and whether it is flat (orthographic).
pub const ClipPlanes = struct {
    near: f32,
    far: f32,
    orthographic: bool,
};

/// The clip planes of `proj` (right-handed, depth 0 to 1), read out of the
/// matrix itself.
///
/// **The frame's own matrix is the only place to take these from.** The shader
/// turns a pixel's depth back into metres with them to find its slice, so they
/// have to be the planes that depth was written with. They were a pair every
/// host passed beside the camera, and the engine's passed 0.1 and 100 whatever
/// the scene's `Camera` said: with its far plane at 1000, a pixel 20 m away was
/// looked up as if it were 17 m away, two slices short of the lights sorted for
/// it, and a lamp's pool of light ended in a straight cut.
pub fn clipPlanes(proj: Mat) ClipPlanes {
    const scale = proj[2][2];
    const offset = proj[3][2];
    const near = offset / scale;
    if (proj[2][3] == 0) return .{ .near = near, .far = (offset - 1) / scale, .orthographic = true };
    // A far plane too distant for an f32 to tell from infinity.
    const slope = scale + 1;
    const far = if (slope < 0) @min(offset / slope, furthest) else furthest;
    return .{ .near = near, .far = far, .orthographic = false };
}

/// The farthest a far plane counts for slicing, in metres.
const furthest: f32 = 1e6;

/// Compute cluster params from camera near/far planes (with near offset).
pub fn clusterParams(z_near: f32, z_far: f32, screen_width: f32, screen_height: f32) ClusterParams {
    // An orthographic camera's near plane may be behind it.
    const effective_near = @max(z_near, 0) + NEAR_OFFSET;
    return .{
        .z_near = z_near,
        .z_far = z_far,
        .effective_near = effective_near,
        // A far plane nearer than the first slice's end (a thumbnail's camera)
        // leaves one slice in use; the ratio only has to stay above zero.
        .log_ratio = @log(@max(z_far / effective_near, 1.01)),
        .screen_width = screen_width,
        .screen_height = screen_height,
    };
}

/// Determine which Z slice a view-space depth falls into.
/// Uses logarithmic distribution with near offset.
/// Depth values below effective_near map to slice 0 (catch-near).
pub fn depthToSlice(depth: f32, params: ClusterParams) u32 {
    if (depth <= params.effective_near) return 0;
    if (depth >= params.z_far) return CLUSTER_Z - 1;
    const slice_f = @as(f32, @floatFromInt(CLUSTER_Z)) * @log(depth / params.effective_near) / params.log_ratio;
    const slice: u32 = @intFromFloat(@max(0.0, @min(slice_f, @as(f32, @floatFromInt(CLUSTER_Z - 1)))));
    return slice;
}

/// Compute the near/far depth of a Z slice.
///
/// ⚠ **Slice 0 starts at the camera's near plane, not at `effective_near`.**
/// `depthToSlice` (and `get_cluster_index` in pbr.wgsl, which clamps with
/// `max(linear_depth, effective_near)`) puts EVERY fragment closer than
/// `effective_near` — the first 9.6 m of the view, which is most of a scene —
/// into slice 0. This function decides the volume a light is culled against, so
/// when it started slice 0 at `effective_near` too, the near region was in no
/// cluster's box at all: a point light 1 m in front of the camera with a range
/// of 8 was assigned to ZERO clusters and lit nothing, while the same light with
/// a range of 12 (reaching past 9.6) worked. Found 2026-09-06 by a render test
/// asserting that a point light makes a pixel red; the two halves of the near
/// catch-all have to agree.
pub fn sliceDepthRange(z: u32, params: ClusterParams) [2]f32 {
    const z_f: f32 = @floatFromInt(z);
    const z_count: f32 = @floatFromInt(CLUSTER_Z);
    const near = if (z == 0)
        params.z_near
    else
        params.effective_near * @exp(z_f * params.log_ratio / z_count);
    const far = params.effective_near * @exp((z_f + 1.0) * params.log_ratio / z_count);
    return .{ near, far };
}

/// Compute the view-space AABB of a cluster tile.
fn clusterAABB(x: u32, y: u32, z: u32, params: ClusterParams, inv_proj: Mat) ClusterAABB {
    const tile_w = params.screen_width / @as(f32, @floatFromInt(CLUSTER_X));
    const tile_h = params.screen_height / @as(f32, @floatFromInt(CLUSTER_Y));
    const depth_range = sliceDepthRange(z, params);

    // Screen-space corners of this tile (NDC: -1..1)
    const x_f: f32 = @floatFromInt(x);
    const y_f: f32 = @floatFromInt(y);
    const ndc_x_min = (x_f * tile_w) / params.screen_width * 2.0 - 1.0;
    const ndc_x_max = ((x_f + 1.0) * tile_w) / params.screen_width * 2.0 - 1.0;
    const ndc_y_min = 1.0 - ((y_f + 1.0) * tile_h) / params.screen_height * 2.0;
    const ndc_y_max = 1.0 - (y_f * tile_h) / params.screen_height * 2.0;

    // An orthographic view's rays are parallel: a tile is as wide at every depth.
    const orthographic = inv_proj[2][3] == 0;

    // Unproject 8 corners of the cluster volume into view space
    var min_v = math.vec3(std.math.floatMax(f32), std.math.floatMax(f32), std.math.floatMax(f32));
    var max_v = math.vec3(-std.math.floatMax(f32), -std.math.floatMax(f32), -std.math.floatMax(f32));

    const corners_x = [_]f32{ ndc_x_min, ndc_x_max };
    const corners_y = [_]f32{ ndc_y_min, ndc_y_max };
    const corners_z = [_]f32{ depth_range[0], depth_range[1] };

    for (corners_x) |cx| {
        for (corners_y) |cy| {
            for (corners_z) |cz| {
                // Construct clip-space point and unproject to view-space ray,
                // then scale ray to hit the near/far depth plane.
                const clip = math.vec4(cx, cy, 0.0, 1.0);
                const view_h = zm.mul(clip, inv_proj);
                // Perspective divide
                const w = view_h[3];
                if (@abs(w) < 1e-8) continue;
                var view_pt = math.vec3(view_h[0] / w, view_h[1] / w, view_h[2] / w);
                if (orthographic) {
                    view_pt[2] = -cz;
                } else {
                    // Scale ray to hit near/far depth planes (view space Z is negative for RH)
                    const ray_z = view_pt[2];
                    if (@abs(ray_z) < 1e-8) continue;
                    const scale_near = -cz / ray_z;
                    view_pt = math.vec3(view_pt[0] * scale_near, view_pt[1] * scale_near, -cz);
                }

                min_v = @min(min_v, view_pt);
                max_v = @max(max_v, view_pt);
            }
        }
    }

    return .{ .min = min_v, .max = max_v };
}

/// Test if a sphere intersects an AABB.
fn sphereIntersectsAABB(center: Vec, radius: f32, aabb: ClusterAABB) bool {
    // Find closest point on AABB to sphere center
    const closest = @max(aabb.min, @min(center, aabb.max));
    const diff = center - closest;
    const dist_sq = diff[0] * diff[0] + diff[1] * diff[1] + diff[2] * diff[2];
    return dist_sq <= radius * radius;
}

/// Assign lights to clusters. Returns ClusterData ready for GPU upload.
///
/// Algorithm:
/// 1. Transform each light into view space
/// 2. For each light, determine which clusters it can affect (AABB-sphere test)
/// 3. Build flat index list + per-cluster offset/count table
pub fn assignLights(
    allocator: std.mem.Allocator,
    gpu_lights: []const GpuLight,
    view_matrix: Mat,
    inv_proj: Mat,
    params: ClusterParams,
) !ClusterData {
    const light_count = gpu_lights.len;

    // Phase 1: Count lights per cluster
    var cluster_counts = try allocator.alloc(u32, TOTAL_CLUSTERS);
    defer allocator.free(cluster_counts);
    @memset(cluster_counts, 0);

    // Temporary: store which clusters each light touches
    // Use a flat list approach: collect (cluster_idx, light_idx) pairs
    const max_pairs = light_count * 64; // heuristic: avg 64 clusters per light
    var pairs = try std.ArrayList([2]u32).initCapacity(allocator, max_pairs);
    defer pairs.deinit(allocator);

    for (gpu_lights, 0..) |gpu_light, light_idx| {
        const kind: u32 = @intFromFloat(gpu_light.dir_w);

        if (kind == 0) {
            // Directional light — affects ALL clusters
            for (0..TOTAL_CLUSTERS) |cluster_idx| {
                try pairs.append(allocator, .{ @intCast(cluster_idx), @intCast(light_idx) });
                cluster_counts[cluster_idx] += 1;
            }
            continue;
        }

        // Point or Spot light — transform position to view space, use range as radius
        const world_pos = math.vec4(gpu_light.pos_x, gpu_light.pos_y, gpu_light.pos_z, 1.0);
        const view_pos_h = zm.mul(math.vec4(world_pos[0], world_pos[1], world_pos[2], 1.0), view_matrix);
        const view_pos = math.vec3(view_pos_h[0], view_pos_h[1], view_pos_h[2]);
        const radius = gpu_light.pos_w; // range

        // Quick Z-range check: which slices does the sphere span?
        const z_min = @max(params.z_near, -view_pos[2] - radius);
        const z_max = @min(params.z_far, -view_pos[2] + radius);
        if (z_min > params.z_far or z_max < params.z_near) continue;

        const slice_min = depthToSlice(z_min, params);
        const slice_max = depthToSlice(z_max, params);

        // For each potentially affected cluster, do AABB-sphere test
        for (slice_min..slice_max + 1) |z| {
            for (0..CLUSTER_Y) |y| {
                for (0..CLUSTER_X) |x| {
                    const aabb = clusterAABB(@intCast(x), @intCast(y), @intCast(z), params, inv_proj);
                    if (sphereIntersectsAABB(view_pos, radius, aabb)) {
                        const cluster_idx = @as(u32, @intCast(x)) + @as(u32, @intCast(y)) * CLUSTER_X + @as(u32, @intCast(z)) * CLUSTER_X * CLUSTER_Y;
                        try pairs.append(allocator, .{ cluster_idx, @intCast(light_idx) });
                        cluster_counts[cluster_idx] += 1;
                    }
                }
            }
        }
    }

    // Phase 2: Build offset table
    var offsets = try allocator.alloc(ClusterOffset, TOTAL_CLUSTERS);
    var running_offset: u32 = 0;
    for (0..TOTAL_CLUSTERS) |i| {
        offsets[i] = .{ .offset = running_offset, .count = cluster_counts[i] };
        running_offset += cluster_counts[i];
    }

    // Phase 3: Build flat index array (sorted by cluster)
    const total_indices = running_offset;
    // Ensure at least 1 entry so GPU buffer isn't zero-sized
    var light_indices = try allocator.alloc(u32, @max(1, total_indices));
    if (total_indices == 0) {
        light_indices[0] = 0;
    }

    // Use a write cursor per cluster
    var write_cursors = try allocator.alloc(u32, TOTAL_CLUSTERS);
    defer allocator.free(write_cursors);
    for (0..TOTAL_CLUSTERS) |i| {
        write_cursors[i] = offsets[i].offset;
    }

    for (pairs.items) |pair| {
        const cluster_idx = pair[0];
        const li = pair[1];
        light_indices[write_cursors[cluster_idx]] = li;
        write_cursors[cluster_idx] += 1;
    }

    return ClusterData{
        .light_indices = light_indices,
        .offsets = offsets,
        .allocator = allocator,
    };
}

comptime {
    std.debug.assert(@sizeOf(ClusterOffset) == 8);
}

test {
    _ = @import("cluster_tests.zig");
}
