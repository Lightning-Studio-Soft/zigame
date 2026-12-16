//! Body colliders for zero-interpenetration cloth simulation:
//!
//! 1. **Analytical primitives (`AnalyticalCollider`)**: `sphere`, `capsule`,
//!    **`tapered_capsule`** (smooth $C^1$ round-cone SDF — ideal for thighs,
//!    calves, arms, and torsos), oriented `box` (OBB), and `plane`. Every
//!    primitive stores its previous and current frame pose so each XPBD substep
//!    interpolates smoothly across the frame (`alpha = (s + 1) / substeps`),
//!    eliminating fast-motion tunnelling and giving exact surface velocity for
//!    Coulomb friction.
//! 2. **Deformed/skinned triangle-mesh BVH (`MeshCollider`)**: wraps any static
//!    or live-skinned character body mesh in a flat swept-AABB BVH with
//!    **angle-weighted face/edge/vertex pseudonormals** (Bærentzen & Aanæs 2005).
//!    Pseudonormals resolve inside/outside sign unambiguously even inside deep
//!    concave folds such as the back of a bent knee or hip crease.
const std = @import("std");
const math3 = @import("math3.zig");

const Allocator = std.mem.Allocator;
const Vec3 = math3.Vec3;
const Aabb = math3.Aabb;

/// Contact result from querying a point against a collider at substep `alpha`.
pub const Contact = struct {
    /// Target surface point already offset outward by `margin`.
    target: Vec3,
    /// Unit outward surface normal at the contact.
    normal: Vec3,
    /// Penetration depth inside the expanded (`+ margin`) surface (`> 0` means colliding).
    penetration: f32,
    /// Signed distance to the RAW collider surface (without cloth `margin`):
    /// `< 0` means strictly inside the body geometry.
    raw_signed_dist: f32,
    /// World-space surface velocity of the collider at the contact point (m/s).
    surface_velocity: Vec3,
    /// Combined friction coefficient.
    friction: f32,
};

/// Shape kind for analytical body colliders.
pub const AnalyticalKind = enum(u8) {
    sphere,
    capsule,
    tapered_capsule,
    box,
    plane,
};

/// One analytical collider with `prev` and `curr` frame poses for swept substep
/// interpolation and exact moving-surface velocity.
pub const AnalyticalCollider = struct {
    kind: AnalyticalKind,
    /// Previous frame endpoint A / center / plane point.
    prev_a: Vec3,
    /// Previous frame endpoint B (capsule/tapered_capsule) or plane normal.
    prev_b: Vec3,
    /// Current frame endpoint A / center / plane point.
    curr_a: Vec3,
    /// Current frame endpoint B (capsule/tapered_capsule) or plane normal.
    curr_b: Vec3,
    /// Previous frame orientation quaternion `(qx, qy, qz, qw)` (box only).
    prev_rot: [4]f32 = .{ 0, 0, 0, 1 },
    /// Current frame orientation quaternion `(qx, qy, qz, qw)` (box only).
    curr_rot: [4]f32 = .{ 0, 0, 0, 1 },
    /// Radius at A (sphere/capsule/tapered_capsule) or half-extents X (box).
    radius_a: f32 = 0.1,
    /// Radius at B (tapered_capsule) or half-extents Y (box).
    radius_b: f32 = 0.1,
    /// Half-extents Z (box) or plane offset.
    extent_z: f32 = 0.1,
    /// Extra skin clearance added on top of cloth half-thickness (metres).
    margin: f32 = 0.0,
    /// Surface friction coefficient (`0` frictionless .. `1` sticky).
    friction: f32 = 0.45,
    /// Swept broadphase AABB covering both `prev` and `curr` poses (computed by `finalize`).
    swept_aabb: Aabb = Aabb.empty,

    /// Precompute the swept AABB covering both `prev` and `curr` poses.
    pub fn finalize(self: *AnalyticalCollider) void {
        var box = Aabb.empty;
        switch (self.kind) {
            .sphere => {
                const rad = @max(self.radius_a, 0.0) + self.margin;
                box.include(self.prev_a);
                box.include(self.curr_a);
                box = box.expanded(rad);
            },
            .capsule, .tapered_capsule => {
                const rad = @max(@max(self.radius_a, self.radius_b), 0.0) + self.margin;
                box.include(self.prev_a);
                box.include(self.prev_b);
                box.include(self.curr_a);
                box.include(self.curr_b);
                box = box.expanded(rad);
            },
            .box => {
                const diag = @sqrt(self.radius_a * self.radius_a + self.radius_b * self.radius_b + self.extent_z * self.extent_z) + self.margin;
                box.include(self.prev_a);
                box.include(self.curr_a);
                box = box.expanded(diag);
            },
            .plane => {
                box = .{
                    .min = .{ -1e9, -1e9, -1e9 },
                    .max = .{ 1e9, 1e9, 1e9 },
                };
            },
        }
        self.swept_aabb = box;
    }

    /// Evaluate closest surface contact for `point` at substep fraction `alpha` in `[0, 1]`,
    /// returning a `Contact` whenever `point` is within `cloth_margin + self.margin` of the surface.
    pub fn query(
        self: *const AnalyticalCollider,
        point: Vec3,
        alpha: f32,
        inv_frame_dt: f32,
        cloth_margin: f32,
    ) ?Contact {
        const total_margin = @max(cloth_margin + self.margin, 0.0);
        if (self.kind != .plane and !self.swept_aabb.containsPadded(point, cloth_margin + 0.002)) {
            return null;
        }
        return switch (self.kind) {
            .sphere => self.querySphere(point, alpha, inv_frame_dt, total_margin),
            .capsule => self.queryTaperedCapsule(point, alpha, inv_frame_dt, total_margin, self.radius_a, self.radius_a),
            .tapered_capsule => self.queryTaperedCapsule(point, alpha, inv_frame_dt, total_margin, self.radius_a, self.radius_b),
            .box => self.queryBox(point, alpha, inv_frame_dt, total_margin),
            .plane => self.queryPlane(point, alpha, inv_frame_dt, total_margin),
        };
    }

    /// Signed distance from `point` to the raw surface at `alpha = 1.0` (`< 0` means strictly inside).
    pub fn signedDistanceAtEnd(self: *const AnalyticalCollider, point: Vec3) f32 {
        return switch (self.kind) {
            .sphere => math3.dist(point, self.curr_a) - self.radius_a,
            .capsule => taperedCapsuleSdf(point, self.curr_a, self.curr_b, self.radius_a, self.radius_a).signed_dist,
            .tapered_capsule => taperedCapsuleSdf(point, self.curr_a, self.curr_b, self.radius_a, self.radius_b).signed_dist,
            .box => boxSdf(point, self.curr_a, self.curr_rot, .{ self.radius_a, self.radius_b, self.extent_z }).signed_dist,
            .plane => blk: {
                const normal = math3.normalizeOr(self.curr_b, .{ 0, 1, 0 });
                break :blk math3.dot(math3.sub(point, self.curr_a), normal);
            },
        };
    }

    fn querySphere(self: *const AnalyticalCollider, point: Vec3, alpha: f32, inv_frame_dt: f32, total_margin: f32) ?Contact {
        const center = math3.lerp(self.prev_a, self.curr_a, alpha);
        const offset = math3.sub(point, center);
        const dist_sq = math3.lenSq(offset);
        const limit = self.radius_a + total_margin;
        if (dist_sq >= limit * limit) return null;
        const dist = @sqrt(dist_sq);
        const normal = if (dist > 1e-7) math3.scale(offset, 1.0 / dist) else Vec3{ 0, 1, 0 };
        const vel = math3.scale(math3.sub(self.curr_a, self.prev_a), inv_frame_dt);
        return .{
            .target = math3.addScaled(center, normal, limit),
            .normal = normal,
            .penetration = limit - dist,
            .raw_signed_dist = dist - self.radius_a,
            .surface_velocity = vel,
            .friction = self.friction,
        };
    }

    fn queryTaperedCapsule(
        self: *const AnalyticalCollider,
        point: Vec3,
        alpha: f32,
        inv_frame_dt: f32,
        total_margin: f32,
        rad_a: f32,
        rad_b: f32,
    ) ?Contact {
        const pt_a = math3.lerp(self.prev_a, self.curr_a, alpha);
        const pt_b = math3.lerp(self.prev_b, self.curr_b, alpha);
        const sdf = taperedCapsuleSdf(point, pt_a, pt_b, rad_a, rad_b);
        if (sdf.signed_dist >= total_margin) return null;
        const vel_a = math3.scale(math3.sub(self.curr_a, self.prev_a), inv_frame_dt);
        const vel_b = math3.scale(math3.sub(self.curr_b, self.prev_b), inv_frame_dt);
        const surf_vel = math3.lerp(vel_a, vel_b, sdf.axis_t);
        const pen = total_margin - sdf.signed_dist;
        return .{
            .target = math3.addScaled(point, sdf.normal, pen),
            .normal = sdf.normal,
            .penetration = pen,
            .raw_signed_dist = sdf.signed_dist,
            .surface_velocity = surf_vel,
            .friction = self.friction,
        };
    }

    fn queryBox(self: *const AnalyticalCollider, point: Vec3, alpha: f32, inv_frame_dt: f32, total_margin: f32) ?Contact {
        const center = math3.lerp(self.prev_a, self.curr_a, alpha);
        const rot = nlerpQuat(self.prev_rot, self.curr_rot, alpha);
        const half_ext: Vec3 = .{ self.radius_a, self.radius_b, self.extent_z };
        const sdf = boxSdf(point, center, rot, half_ext);
        if (sdf.signed_dist >= total_margin) return null;
        const vel = math3.scale(math3.sub(self.curr_a, self.prev_a), inv_frame_dt);
        const pen = total_margin - sdf.signed_dist;
        return .{
            .target = math3.addScaled(point, sdf.normal, pen),
            .normal = sdf.normal,
            .penetration = pen,
            .raw_signed_dist = sdf.signed_dist,
            .surface_velocity = vel,
            .friction = self.friction,
        };
    }

    fn queryPlane(self: *const AnalyticalCollider, point: Vec3, alpha: f32, inv_frame_dt: f32, total_margin: f32) ?Contact {
        const origin = math3.lerp(self.prev_a, self.curr_a, alpha);
        const normal = math3.normalizeOr(math3.lerp(self.prev_b, self.curr_b, alpha), .{ 0, 1, 0 });
        const signed_dist = math3.dot(math3.sub(point, origin), normal);
        if (signed_dist >= total_margin) return null;
        const vel = math3.scale(math3.sub(self.curr_a, self.prev_a), inv_frame_dt);
        const pen = total_margin - signed_dist;
        return .{
            .target = math3.addScaled(point, normal, pen),
            .normal = normal,
            .penetration = pen,
            .raw_signed_dist = signed_dist,
            .surface_velocity = vel,
            .friction = self.friction,
        };
    }
};

const SdfSample = struct {
    signed_dist: f32,
    normal: Vec3,
    axis_t: f32,
};

/// Exact $C^1$-smooth signed distance and outward normal for a tapered capsule
/// (sphere `rad_a` at `pt_a` smoothly hulled to sphere `rad_b` at `pt_b`).
pub fn taperedCapsuleSdf(point: Vec3, pt_a: Vec3, pt_b: Vec3, rad_a: f32, rad_b: f32) SdfSample {
    const axis = math3.sub(pt_b, pt_a);
    const axis_len = math3.len(axis);
    const diff_r = rad_a - rad_b;

    // Degenerate case: one sphere completely contains the other or zero axis length.
    if (axis_len <= 1e-6 or @abs(diff_r) >= axis_len - 1e-6) {
        if (rad_a >= rad_b) {
            const off = math3.sub(point, pt_a);
            const dist = math3.len(off);
            const normal = if (dist > 1e-7) math3.scale(off, 1.0 / dist) else Vec3{ 0, 1, 0 };
            return .{ .signed_dist = dist - rad_a, .normal = normal, .axis_t = 0.0 };
        } else {
            const off = math3.sub(point, pt_b);
            const dist = math3.len(off);
            const normal = if (dist > 1e-7) math3.scale(off, 1.0 / dist) else Vec3{ 0, 1, 0 };
            return .{ .signed_dist = dist - rad_b, .normal = normal, .axis_t = 1.0 };
        }
    }

    const dir = math3.scale(axis, 1.0 / axis_len);
    const rel = math3.sub(point, pt_a);
    const height = math3.dot(rel, dir);
    const radial_vec = math3.sub(rel, math3.scale(dir, height));
    const radial_len = math3.len(radial_vec);

    // Conical flank tilt angle: `sin_a = (rad_a - rad_b) / axis_len`.
    const sin_a = diff_r / axis_len;
    const cos_a = @sqrt(@max(1.0 - sin_a * sin_a, 0.0));
    const side_len = axis_len * cos_a;
    // Parameter along the conical flank's meridian segment `[0, side_len]`.
    const flank_u = height * cos_a - radial_len * sin_a;

    if (flank_u <= 0.0) {
        // Sphere A cap.
        const dist = math3.len(rel);
        const normal = if (dist > 1e-7) math3.scale(rel, 1.0 / dist) else math3.scale(dir, -1.0);
        return .{ .signed_dist = dist - rad_a, .normal = normal, .axis_t = 0.0 };
    }
    if (flank_u >= side_len) {
        // Sphere B cap.
        const rel_b = math3.sub(point, pt_b);
        const dist = math3.len(rel_b);
        const normal = if (dist > 1e-7) math3.scale(rel_b, 1.0 / dist) else dir;
        return .{ .signed_dist = dist - rad_b, .normal = normal, .axis_t = 1.0 };
    }

    // Conical flank: exact signed distance and $C^1$ outward normal.
    const radial_dir = if (radial_len > 1e-7)
        math3.scale(radial_vec, 1.0 / radial_len)
    else
        arbitraryPerp(dir);
    const normal = math3.normalizeOr(
        math3.add(math3.scale(radial_dir, cos_a), math3.scale(dir, sin_a)),
        radial_dir,
    );
    const signed_dist = radial_len * cos_a + height * sin_a - rad_a;
    const axis_t = std.math.clamp(flank_u / side_len, 0.0, 1.0);
    return .{ .signed_dist = signed_dist, .normal = normal, .axis_t = axis_t };
}

fn boxSdf(point: Vec3, center: Vec3, rot: [4]f32, half_ext: Vec3) SdfSample {
    const local = math3.invRotateByQuat(rot, math3.sub(point, center));
    const clamped: Vec3 = .{
        std.math.clamp(local[0], -half_ext[0], half_ext[0]),
        std.math.clamp(local[1], -half_ext[1], half_ext[1]),
        std.math.clamp(local[2], -half_ext[2], half_ext[2]),
    };
    const delta = math3.sub(local, clamped);
    const out_sq = math3.lenSq(delta);
    if (out_sq > 1e-14) {
        const dist = @sqrt(out_sq);
        const local_norm = math3.scale(delta, 1.0 / dist);
        return .{
            .signed_dist = dist,
            .normal = math3.normalizeOr(math3.rotateByQuat(rot, local_norm), .{ 0, 1, 0 }),
            .axis_t = 0.5,
        };
    }

    // Strictly inside: push out through the nearest face.
    const dx = half_ext[0] - @abs(local[0]);
    const dy = half_ext[1] - @abs(local[1]);
    const dz = half_ext[2] - @abs(local[2]);
    var local_norm: Vec3 = .{ 0, 1, 0 };
    var pen: f32 = dy;
    if (dx <= dy and dx <= dz) {
        pen = dx;
        local_norm = .{ if (local[0] >= 0.0) 1.0 else -1.0, 0.0, 0.0 };
    } else if (dy <= dz) {
        pen = dy;
        local_norm = .{ 0.0, if (local[1] >= 0.0) 1.0 else -1.0, 0.0 };
    } else {
        pen = dz;
        local_norm = .{ 0.0, 0.0, if (local[2] >= 0.0) 1.0 else -1.0 };
    }
    return .{
        .signed_dist = -pen,
        .normal = math3.normalizeOr(math3.rotateByQuat(rot, local_norm), .{ 0, 1, 0 }),
        .axis_t = 0.5,
    };
}

fn arbitraryPerp(unit_dir: Vec3) Vec3 {
    const axis: Vec3 = if (@abs(unit_dir[1]) < 0.9) .{ 0, 1, 0 } else .{ 1, 0, 0 };
    return math3.normalizeOr(math3.cross(unit_dir, axis), .{ 1, 0, 0 });
}

fn nlerpQuat(left: [4]f32, right: [4]f32, alpha: f32) [4]f32 {
    const dot_val = left[0] * right[0] + left[1] * right[1] + left[2] * right[2] + left[3] * right[3];
    const sign: f32 = if (dot_val < 0.0) -1.0 else 1.0;
    const res: [4]f32 = .{
        left[0] + (right[0] * sign - left[0]) * alpha,
        left[1] + (right[1] * sign - left[1]) * alpha,
        left[2] + (right[2] * sign - left[2]) * alpha,
        left[3] + (right[3] * sign - left[3]) * alpha,
    };
    const sq = res[0] * res[0] + res[1] * res[1] + res[2] * res[2] + res[3] * res[3];
    if (!(sq > 1e-12)) return .{ 0, 0, 0, 1 };
    const inv = 1.0 / @sqrt(sq);
    return .{ res[0] * inv, res[1] * inv, res[2] * inv, res[3] * inv };
}

// ─── Deformed / Skinned Triangle-Mesh BVH Collider ──────────────────────────

const BvhNode = struct {
    bounds: Aabb,
    /// When `tri_count > 0`, leaf covering `tri_order[left_or_first .. left_or_first + tri_count]`.
    /// Otherwise interior node with children `left_or_first` and `right`.
    left_or_first: u32,
    right: u32,
    tri_count: u32,
};

const EdgeKey = packed struct(u64) {
    lo: u32,
    hi: u32,

    fn make(first: u32, second: u32) EdgeKey {
        return if (first < second) .{ .lo = first, .hi = second } else .{ .lo = second, .hi = first };
    }
};

/// A static or dynamically deformed (skinned) triangle mesh collider with a
/// swept-AABB flat BVH and exact **angle-weighted pseudonormals** (face, edge,
/// and vertex) computed over UV-seam-welded topology.
///
/// Designed for zero-allocation-per-frame updates on live skinned body meshes:
/// call `updateVertices` once per frame (recomputes swept AABBs and refits the
/// BVH in place), then call `prepareSubstep(alpha)` once per substep (lerps
/// vertices and refreshes angle-weighted pseudonormals).
pub const MeshCollider = struct {
    allocator: Allocator,
    /// Triangle indices referencing `prev_verts`/`curr_verts` (raw mesh vertex indices).
    triangles: [][3]u32,
    /// Triangle indices in welded vertex space (so UV seams and sphere poles share a single vertex).
    welded_triangles: [][3]u32,
    /// Number of unique welded vertices.
    welded_count: u32,
    /// Previous frame world-space vertex positions.
    prev_verts: []Vec3,
    /// Current frame world-space vertex positions.
    curr_verts: []Vec3,
    /// Substep-interpolated world-space vertex positions (`lerp(prev, curr, alpha)`).
    substep_verts: []Vec3,
    /// Substep angle-weighted vertex pseudonormals (indexed by welded vertex index).
    vert_pseudonormals: []Vec3,
    /// Substep triangle face unit normals (`zero` for degenerate triangles).
    face_normals: []Vec3,
    /// True when triangle `i` has non-zero area at the prepared substep.
    face_valid: []bool,
    /// Per-triangle neighbor triangle index across edge AB, BC, CA (`maxInt(u32)` if boundary).
    tri_neighbors: [][3]u32,
    /// Flat BVH node array (root at index 0).
    nodes: []BvhNode,
    /// Permutation of triangle indices ordered by BVH leaves.
    tri_order: []u32,
    /// Extra skin clearance in metres.
    margin: f32 = 0.0,
    /// Surface friction coefficient.
    friction: f32 = 0.45,
    /// True once at least one frame has populated `prev_verts`.
    has_prev: bool = false,

    /// Build a `MeshCollider` from initial world-space vertices and triangle indices:
    /// `error.InvalidMesh` when a vertex is not finite, `error.EmptyMesh` when no
    /// triangle is left.
    pub fn init(
        allocator: Allocator,
        initial_verts: []const Vec3,
        indices: []const u32,
        margin: f32,
        friction: f32,
    ) !MeshCollider {
        const raw_tri_count = indices.len / 3;
        if (initial_verts.len < 3 or raw_tri_count == 0) return error.EmptyMesh;

        // 1. Weld coincident initial vertex positions so UV seams and sphere poles
        //    accumulate complete 360° angle-weighted vertex & edge pseudonormals.
        const raw_to_welded = try allocator.alloc(u32, initial_verts.len);
        defer allocator.free(raw_to_welded);
        var welded_positions: std.ArrayList(Vec3) = .empty;
        defer welded_positions.deinit(allocator);

        var weld_map: std.AutoHashMapUnmanaged(math3.WeldCell, std.ArrayListUnmanaged(u32)) = .empty;
        defer {
            var it = weld_map.valueIterator();
            while (it.next()) |bucket| bucket.deinit(allocator);
            weld_map.deinit(allocator);
        }
        const weld_eps: f32 = 1e-4;
        const weld_eps_sq = weld_eps * weld_eps;
        const inv_cell = 1.0 / (weld_eps * 2.0);

        for (initial_verts, 0..) |pos, idx| {
            // A world vertex that is not finite (parents' scales multiplied past f32)
            // has no weld cell: the caller skips this body rather than panic on a cast.
            const base = math3.weldCell(pos, inv_cell) orelse return error.InvalidMesh;
            var found: ?u32 = null;
            var dz: i64 = -1;
            outer: while (dz <= 1) : (dz += 1) {
                var dy: i64 = -1;
                while (dy <= 1) : (dy += 1) {
                    var dx: i64 = -1;
                    while (dx <= 1) : (dx += 1) {
                        if (weld_map.getPtr(.{ base[0] + dx, base[1] + dy, base[2] + dz })) |bucket| {
                            for (bucket.items) |wid| {
                                if (math3.distSq(welded_positions.items[wid], pos) <= weld_eps_sq) {
                                    found = wid;
                                    break :outer;
                                }
                            }
                        }
                    }
                }
            }
            if (found) |wid| {
                raw_to_welded[idx] = wid;
            } else {
                const wid: u32 = @intCast(welded_positions.items.len);
                try welded_positions.append(allocator, pos);
                const entry = try weld_map.getOrPut(allocator, base);
                if (!entry.found_existing) entry.value_ptr.* = .empty;
                try entry.value_ptr.append(allocator, wid);
                raw_to_welded[idx] = wid;
            }
        }
        const welded_count: u32 = @intCast(welded_positions.items.len);

        // 2. Keep only non-degenerate triangles (skips collapsed UV-sphere pole fans cleanly).
        var tri_list: std.ArrayList([3]u32) = .empty;
        defer tri_list.deinit(allocator);
        var welded_tri_list: std.ArrayList([3]u32) = .empty;
        defer welded_tri_list.deinit(allocator);

        const max_v: u32 = @intCast(initial_verts.len - 1);
        for (0..raw_tri_count) |idx| {
            const r0 = @min(indices[idx * 3 + 0], max_v);
            const r1 = @min(indices[idx * 3 + 1], max_v);
            const r2 = @min(indices[idx * 3 + 2], max_v);
            const w0 = raw_to_welded[r0];
            const w1 = raw_to_welded[r1];
            const w2 = raw_to_welded[r2];
            if (w0 == w1 or w1 == w2 or w2 == w0) continue;
            try tri_list.append(allocator, .{ r0, r1, r2 });
            try welded_tri_list.append(allocator, .{ w0, w1, w2 });
        }
        if (tri_list.items.len == 0) return error.EmptyMesh;

        const triangles = try tri_list.toOwnedSlice(allocator);
        errdefer allocator.free(triangles);
        const welded_triangles = try welded_tri_list.toOwnedSlice(allocator);
        errdefer allocator.free(welded_triangles);
        const tri_count = triangles.len;

        const prev_verts = try allocator.dupe(Vec3, initial_verts);
        errdefer allocator.free(prev_verts);
        const curr_verts = try allocator.dupe(Vec3, initial_verts);
        errdefer allocator.free(curr_verts);
        const substep_verts = try allocator.dupe(Vec3, initial_verts);
        errdefer allocator.free(substep_verts);
        const vert_pseudonormals = try allocator.alloc(Vec3, welded_count);
        errdefer allocator.free(vert_pseudonormals);
        const face_normals = try allocator.alloc(Vec3, tri_count);
        errdefer allocator.free(face_normals);
        const face_valid = try allocator.alloc(bool, tri_count);
        errdefer allocator.free(face_valid);
        const tri_neighbors = try allocator.alloc([3]u32, tri_count);
        errdefer allocator.free(tri_neighbors);
        @memset(tri_neighbors, .{ std.math.maxInt(u32), std.math.maxInt(u32), std.math.maxInt(u32) });

        // Build edge-to-triangle adjacency in welded space so UV seams share edge pseudonormals.
        var edge_owner: std.AutoHashMapUnmanaged(EdgeKey, struct { tri: u32, slot: u8 }) = .empty;
        defer edge_owner.deinit(allocator);
        for (welded_triangles, 0..) |wtri, tri_idx| {
            const edges = [3][2]u32{
                .{ wtri[0], wtri[1] },
                .{ wtri[1], wtri[2] },
                .{ wtri[2], wtri[0] },
            };
            for (edges, 0..) |edge, slot| {
                const key = EdgeKey.make(edge[0], edge[1]);
                const entry = try edge_owner.getOrPut(allocator, key);
                if (!entry.found_existing) {
                    entry.value_ptr.* = .{ .tri = @intCast(tri_idx), .slot = @intCast(slot) };
                } else {
                    const other = entry.value_ptr.*;
                    tri_neighbors[tri_idx][slot] = other.tri;
                    tri_neighbors[other.tri][other.slot] = @intCast(tri_idx);
                }
            }
        }

        const tri_order = try allocator.alloc(u32, tri_count);
        errdefer allocator.free(tri_order);
        for (0..tri_count) |idx| tri_order[idx] = @intCast(idx);

        var nodes_list: std.ArrayList(BvhNode) = .empty;
        defer nodes_list.deinit(allocator);
        try buildBvhRecursive(allocator, &nodes_list, triangles, curr_verts, curr_verts, tri_order, 0, @intCast(tri_count));
        const nodes = try nodes_list.toOwnedSlice(allocator);
        errdefer allocator.free(nodes);

        var collider = MeshCollider{
            .allocator = allocator,
            .triangles = triangles,
            .welded_triangles = welded_triangles,
            .welded_count = welded_count,
            .prev_verts = prev_verts,
            .curr_verts = curr_verts,
            .substep_verts = substep_verts,
            .vert_pseudonormals = vert_pseudonormals,
            .face_normals = face_normals,
            .face_valid = face_valid,
            .tri_neighbors = tri_neighbors,
            .nodes = nodes,
            .tri_order = tri_order,
            .margin = margin,
            .friction = friction,
            .has_prev = true,
        };
        collider.prepareSubstep(1.0);
        return collider;
    }

    /// Release all memory owned by this collider.
    pub fn deinit(self: *MeshCollider) void {
        self.allocator.free(self.triangles);
        self.allocator.free(self.welded_triangles);
        self.allocator.free(self.prev_verts);
        self.allocator.free(self.curr_verts);
        self.allocator.free(self.substep_verts);
        self.allocator.free(self.vert_pseudonormals);
        self.allocator.free(self.face_normals);
        self.allocator.free(self.face_valid);
        self.allocator.free(self.tri_neighbors);
        self.allocator.free(self.nodes);
        self.allocator.free(self.tri_order);
        self.* = undefined;
    }

    /// Move every vertex by `offset` (a floating-origin shift) and refit the
    /// BVH, so the next frame's sweep starts where the body now is.
    pub fn shiftOrigin(self: *MeshCollider, offset: Vec3) void {
        for (self.prev_verts) |*vert| vert.* = math3.add(vert.*, offset);
        for (self.curr_verts) |*vert| vert.* = math3.add(vert.*, offset);
        for (self.substep_verts) |*vert| vert.* = math3.add(vert.*, offset);
        self.refitBvh(0);
    }

    /// Supply this frame's deformed world-space vertices (same vertex count as at init),
    /// rolling `curr_verts -> prev_verts` and refitting the swept BVH in place.
    pub fn updateVertices(self: *MeshCollider, new_world_verts: []const Vec3, snap_prev: bool) void {
        std.debug.assert(new_world_verts.len == self.curr_verts.len);
        if (snap_prev or !self.has_prev) {
            @memcpy(self.prev_verts, new_world_verts);
            self.has_prev = true;
        } else {
            @memcpy(self.prev_verts, self.curr_verts);
        }
        @memcpy(self.curr_verts, new_world_verts);
        self.refitBvh(0);
    }

    /// Interpolate vertex positions to substep fraction `alpha` in `[0, 1]` and
    /// recompute welded angle-weighted vertex/face pseudonormals.
    pub fn prepareSubstep(self: *MeshCollider, alpha: f32) void {
        for (0..self.substep_verts.len) |idx| {
            self.substep_verts[idx] = math3.lerp(self.prev_verts[idx], self.curr_verts[idx], alpha);
        }
        @memset(self.vert_pseudonormals, math3.zero);
        for (self.triangles, self.welded_triangles, 0..) |tri, wtri, tri_idx| {
            const va = self.substep_verts[tri[0]];
            const vb = self.substep_verts[tri[1]];
            const vc = self.substep_verts[tri[2]];
            const ab = math3.sub(vb, va);
            const ac = math3.sub(vc, va);
            const bc = math3.sub(vc, vb);
            const cross_vec = math3.cross(ab, ac);
            const cross_sq = math3.lenSq(cross_vec);
            if (!(cross_sq > 1e-14)) {
                self.face_normals[tri_idx] = math3.zero;
                self.face_valid[tri_idx] = false;
                continue;
            }
            const face_norm = math3.scale(cross_vec, 1.0 / @sqrt(cross_sq));
            self.face_normals[tri_idx] = face_norm;
            self.face_valid[tri_idx] = true;

            // Angle weights at each welded corner (Bærentzen & Aanæs 2005).
            const ang_a = cornerAngle(ab, ac);
            const ang_b = cornerAngle(math3.scale(ab, -1.0), bc);
            const ang_c = cornerAngle(math3.scale(ac, -1.0), math3.scale(bc, -1.0));
            self.vert_pseudonormals[wtri[0]] = math3.addScaled(self.vert_pseudonormals[wtri[0]], face_norm, ang_a);
            self.vert_pseudonormals[wtri[1]] = math3.addScaled(self.vert_pseudonormals[wtri[1]], face_norm, ang_b);
            self.vert_pseudonormals[wtri[2]] = math3.addScaled(self.vert_pseudonormals[wtri[2]], face_norm, ang_c);
        }
        for (self.vert_pseudonormals) |*norm| {
            norm.* = math3.normalizeOr(norm.*, .{ 0, 1, 0 });
        }
    }

    /// Query closest point on the triangle mesh to `point` within `search_radius`.
    /// Returns a `Contact` if `point` is inside the mesh or closer than `cloth_margin + self.margin`.
    pub fn query(
        self: *const MeshCollider,
        point: Vec3,
        inv_frame_dt: f32,
        cloth_margin: f32,
        max_inside_search: f32,
    ) ?Contact {
        if (self.nodes.len == 0) return null;
        const total_margin = @max(cloth_margin + self.margin, 0.0);
        // Only query triangles if point is within the mesh's swept AABB expanded by `total_margin`.
        if (!self.nodes[0].bounds.containsPadded(point, total_margin + 0.002)) return null;

        const search_limit = @max(max_inside_search, total_margin * 4.0);
        const best = self.closestTriangle(point, search_limit * search_limit) orelse return null;
        const tri = self.triangles[best.tri_idx];
        const pseudo = self.pseudonormalFor(best.tri_idx, best.closest.feature);

        const diff = math3.sub(point, best.closest.point);
        const unsigned_dist = @sqrt(best.closest.dist_sq);
        const dot_pseudo = math3.dot(diff, pseudo);
        const is_inside = dot_pseudo < 0.0;
        const signed_dist = if (is_inside) -unsigned_dist else unsigned_dist;
        if (signed_dist >= total_margin) return null;

        const push_normal = if (is_inside or unsigned_dist < 1e-6)
            pseudo
        else
            math3.scale(diff, 1.0 / unsigned_dist);

        // Barycentric body surface velocity from `prev_verts -> curr_verts`.
        const vel0 = math3.scale(math3.sub(self.curr_verts[tri[0]], self.prev_verts[tri[0]]), inv_frame_dt);
        const vel1 = math3.scale(math3.sub(self.curr_verts[tri[1]], self.prev_verts[tri[1]]), inv_frame_dt);
        const vel2 = math3.scale(math3.sub(self.curr_verts[tri[2]], self.prev_verts[tri[2]]), inv_frame_dt);
        const surf_vel = math3.add(
            math3.add(math3.scale(vel0, best.closest.bary[0]), math3.scale(vel1, best.closest.bary[1])),
            math3.scale(vel2, best.closest.bary[2]),
        );

        const pen = total_margin - signed_dist;
        return .{
            .target = math3.addScaled(best.closest.point, push_normal, total_margin),
            .normal = push_normal,
            .penetration = pen,
            .raw_signed_dist = signed_dist,
            .surface_velocity = surf_vel,
            .friction = self.friction,
        };
    }

    /// Exact signed distance to the raw mesh surface at the currently prepared substep
    /// (`< 0` means strictly inside the body mesh). Returns `+inf` if outside the AABB.
    pub fn signedDistancePrepared(self: *const MeshCollider, point: Vec3, max_search: f32) f32 {
        if (self.nodes.len == 0) return std.math.inf(f32);
        if (!self.nodes[0].bounds.containsPadded(point, max_search)) return std.math.inf(f32);
        const best = self.closestTriangle(point, max_search * max_search) orelse return std.math.inf(f32);
        const pseudo = self.pseudonormalFor(best.tri_idx, best.closest.feature);
        const diff = math3.sub(point, best.closest.point);
        const unsigned_dist = @sqrt(best.closest.dist_sq);
        return if (math3.dot(diff, pseudo) < 0.0) -unsigned_dist else unsigned_dist;
    }

    const BestHit = struct {
        tri_idx: u32,
        closest: math3.TriangleClosest,
    };

    fn closestTriangle(self: *const MeshCollider, point: Vec3, initial_best_sq: f32) ?BestHit {
        var best_sq = initial_best_sq;
        var best_hit: ?BestHit = null;

        var stack: [64]u32 = undefined;
        var sp: usize = 0;
        stack[0] = 0;
        sp = 1;

        while (sp > 0) {
            sp -= 1;
            const node = &self.nodes[stack[sp]];
            if (node.bounds.distSqToPoint(point) >= best_sq) continue;

            if (node.tri_count > 0) {
                const start = node.left_or_first;
                const end = start + node.tri_count;
                for (self.tri_order[start..end]) |tri_idx| {
                    if (!self.face_valid[tri_idx]) continue;
                    const tri = self.triangles[tri_idx];
                    const closest = math3.closestPointOnTriangle(
                        point,
                        self.substep_verts[tri[0]],
                        self.substep_verts[tri[1]],
                        self.substep_verts[tri[2]],
                    );
                    if (closest.dist_sq < best_sq) {
                        best_sq = closest.dist_sq;
                        best_hit = .{ .tri_idx = tri_idx, .closest = closest };
                    }
                }
            } else {
                const left_idx = node.left_or_first;
                const right_idx = node.right;
                const left_dist = self.nodes[left_idx].bounds.distSqToPoint(point);
                const right_dist = self.nodes[right_idx].bounds.distSqToPoint(point);
                // Visit nearer child first to shrink `best_sq` aggressively.
                if (left_dist < right_dist) {
                    if (right_dist < best_sq and sp < stack.len) {
                        stack[sp] = right_idx;
                        sp += 1;
                    }
                    if (left_dist < best_sq and sp < stack.len) {
                        stack[sp] = left_idx;
                        sp += 1;
                    }
                } else {
                    if (left_dist < best_sq and sp < stack.len) {
                        stack[sp] = left_idx;
                        sp += 1;
                    }
                    if (right_dist < best_sq and sp < stack.len) {
                        stack[sp] = right_idx;
                        sp += 1;
                    }
                }
            }
        }
        return best_hit;
    }

    fn pseudonormalFor(self: *const MeshCollider, tri_idx: u32, feature: math3.TriangleFeature) Vec3 {
        const wtri = self.welded_triangles[tri_idx];
        return switch (feature) {
            .face => self.face_normals[tri_idx],
            .vertex_a => self.vert_pseudonormals[wtri[0]],
            .vertex_b => self.vert_pseudonormals[wtri[1]],
            .vertex_c => self.vert_pseudonormals[wtri[2]],
            .edge_ab => self.edgePseudonormal(tri_idx, 0),
            .edge_bc => self.edgePseudonormal(tri_idx, 1),
            .edge_ca => self.edgePseudonormal(tri_idx, 2),
        };
    }

    fn edgePseudonormal(self: *const MeshCollider, tri_idx: u32, slot: u8) Vec3 {
        const base = self.face_normals[tri_idx];
        const neighbor = self.tri_neighbors[tri_idx][slot];
        if (neighbor == std.math.maxInt(u32) or !self.face_valid[neighbor]) return base;
        return math3.normalizeOr(math3.add(base, self.face_normals[neighbor]), base);
    }

    fn refitBvh(self: *MeshCollider, node_idx: u32) void {
        var node = &self.nodes[node_idx];
        if (node.tri_count > 0) {
            var box = Aabb.empty;
            const start = node.left_or_first;
            const end = start + node.tri_count;
            for (self.tri_order[start..end]) |tri_idx| {
                const tri = self.triangles[tri_idx];
                inline for (0..3) |corner| {
                    box.include(self.prev_verts[tri[corner]]);
                    box.include(self.curr_verts[tri[corner]]);
                }
            }
            node.bounds = box;
            return;
        }
        const left_idx = node.left_or_first;
        const right_idx = node.right;
        self.refitBvh(left_idx);
        self.refitBvh(right_idx);
        var box = self.nodes[left_idx].bounds;
        box.includeBox(self.nodes[right_idx].bounds);
        self.nodes[node_idx].bounds = box;
    }
};

fn cornerAngle(edge1: Vec3, edge2: Vec3) f32 {
    const dir1 = math3.normalizeOr(edge1, .{ 1, 0, 0 });
    const dir2 = math3.normalizeOr(edge2, .{ 0, 1, 0 });
    return std.math.acos(std.math.clamp(math3.dot(dir1, dir2), -1.0, 1.0));
}

fn buildBvhRecursive(
    allocator: Allocator,
    nodes: *std.ArrayList(BvhNode),
    triangles: []const [3]u32,
    prev_verts: []const Vec3,
    curr_verts: []const Vec3,
    tri_order: []u32,
    start: u32,
    count: u32,
) !void {
    const node_idx: u32 = @intCast(nodes.items.len);
    var box = Aabb.empty;
    var centroid_box = Aabb.empty;
    for (tri_order[start .. start + count]) |tri_idx| {
        const tri = triangles[tri_idx];
        var centroid: Vec3 = math3.zero;
        inline for (0..3) |corner| {
            const p_prev = prev_verts[tri[corner]];
            const p_curr = curr_verts[tri[corner]];
            box.include(p_prev);
            box.include(p_curr);
            centroid = math3.add(centroid, p_curr);
        }
        centroid_box.include(math3.scale(centroid, 1.0 / 3.0));
    }

    try nodes.append(allocator, .{
        .bounds = box,
        .left_or_first = start,
        .right = 0,
        .tri_count = count,
    });

    if (count <= 4) return;

    const extent = math3.sub(centroid_box.max, centroid_box.min);
    var axis: usize = 0;
    if (extent[1] > extent[axis]) axis = 1;
    if (extent[2] > extent[axis]) axis = 2;
    if (!(extent[axis] > 1e-6)) return;

    const mid_val = 0.5 * (centroid_box.min[axis] + centroid_box.max[axis]);
    var left_cursor: u32 = start;
    var right_cursor: u32 = start + count;
    while (left_cursor < right_cursor) {
        const tri = triangles[tri_order[left_cursor]];
        const c_val = (curr_verts[tri[0]][axis] + curr_verts[tri[1]][axis] + curr_verts[tri[2]][axis]) * (1.0 / 3.0);
        if (c_val < mid_val) {
            left_cursor += 1;
        } else {
            right_cursor -= 1;
            std.mem.swap(u32, &tri_order[left_cursor], &tri_order[right_cursor]);
        }
    }

    var left_count = left_cursor - start;
    if (left_count == 0 or left_count == count) {
        left_count = count / 2;
    }

    const left_node: u32 = @intCast(nodes.items.len);
    try buildBvhRecursive(allocator, nodes, triangles, prev_verts, curr_verts, tri_order, start, left_count);
    const right_node: u32 = @intCast(nodes.items.len);
    try buildBvhRecursive(allocator, nodes, triangles, prev_verts, curr_verts, tri_order, start + left_count, count - left_count);

    nodes.items[node_idx].left_or_first = left_node;
    nodes.items[node_idx].right = right_node;
    nodes.items[node_idx].tri_count = 0;
}
