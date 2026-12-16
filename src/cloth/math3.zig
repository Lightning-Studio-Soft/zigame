//! Deterministic 3D vector and computational-geometry helpers for the cloth
//! solver: point-to-triangle distance with exact Voronoi feature classification
//! (needed for angle-weighted pseudonormals) and segment-to-segment closest
//! points (needed for edge-edge self-collision). Pure Zig, zero C/GPU deps.
const std = @import("std");

/// Three-component world or local vector.
pub const Vec3 = [3]f32;

/// Zero vector.
pub const zero: Vec3 = .{ 0, 0, 0 };

/// Componentwise addition.
pub inline fn add(left: Vec3, right: Vec3) Vec3 {
    return .{ left[0] + right[0], left[1] + right[1], left[2] + right[2] };
}

/// Componentwise subtraction.
pub inline fn sub(left: Vec3, right: Vec3) Vec3 {
    return .{ left[0] - right[0], left[1] - right[1], left[2] - right[2] };
}

/// Scalar multiplication.
pub inline fn scale(vec: Vec3, factor: f32) Vec3 {
    return .{ vec[0] * factor, vec[1] * factor, vec[2] * factor };
}

/// Multiply-accumulate: `base + dir * factor`.
pub inline fn addScaled(base: Vec3, dir: Vec3, factor: f32) Vec3 {
    return .{
        base[0] + dir[0] * factor,
        base[1] + dir[1] * factor,
        base[2] + dir[2] * factor,
    };
}

/// Linear interpolation from `start` to `end` by `alpha`.
pub inline fn lerp(start: Vec3, end: Vec3, alpha: f32) Vec3 {
    return .{
        start[0] + (end[0] - start[0]) * alpha,
        start[1] + (end[1] - start[1]) * alpha,
        start[2] + (end[2] - start[2]) * alpha,
    };
}

/// Dot product.
pub inline fn dot(left: Vec3, right: Vec3) f32 {
    return left[0] * right[0] + left[1] * right[1] + left[2] * right[2];
}

/// Cross product (`left x right`).
pub inline fn cross(left: Vec3, right: Vec3) Vec3 {
    return .{
        left[1] * right[2] - left[2] * right[1],
        left[2] * right[0] - left[0] * right[2],
        left[0] * right[1] - left[1] * right[0],
    };
}

/// Squared Euclidean length.
pub inline fn lenSq(vec: Vec3) f32 {
    return dot(vec, vec);
}

/// Euclidean length.
pub inline fn len(vec: Vec3) f32 {
    return @sqrt(lenSq(vec));
}

/// Squared distance between two points.
pub inline fn distSq(left: Vec3, right: Vec3) f32 {
    return lenSq(sub(left, right));
}

/// Distance between two points.
pub inline fn dist(left: Vec3, right: Vec3) f32 {
    return @sqrt(distSq(left, right));
}

/// Normalise `vec`, returning `fallback` when its length is below `1e-8`.
pub inline fn normalizeOr(vec: Vec3, fallback: Vec3) Vec3 {
    const sq = lenSq(vec);
    if (!(sq > 1e-16)) return fallback;
    return scale(vec, 1.0 / @sqrt(sq));
}

/// True when all three lanes are finite numbers.
pub inline fn isFinite(vec: Vec3) bool {
    return std.math.isFinite(vec[0]) and std.math.isFinite(vec[1]) and std.math.isFinite(vec[2]);
}

/// Integer cell of a vertex-welding grid (keys of the weld hash maps).
pub const WeldCell = [3]i64;

/// Cell index past which coordinates share the grid's edge cell: far inside
/// `i64`, so a neighbour step (`± 1`) never overflows.
const weld_cell_limit: f32 = 4.0e18;

/// The weld-grid cell of `pos` at `inv_cell` cells per metre, or null when a
/// coordinate (or its product with `inv_cell`) is not finite. A glTF garment's
/// floats and a body's world vertices are a stranger's numbers: a body 500 km
/// out overflowed an `i32` cell, and NaN has no cell at all.
pub fn weldCell(pos: Vec3, inv_cell: f32) ?WeldCell {
    var cell: WeldCell = undefined;
    inline for (0..3) |axis| {
        const scaled = pos[axis] * inv_cell;
        if (!std.math.isFinite(scaled)) return null;
        cell[axis] = @intFromFloat(@floor(std.math.clamp(scaled, -weld_cell_limit, weld_cell_limit)));
    }
    return cell;
}

/// Rotate `vec` by a unit quaternion `(qx, qy, qz, qw)`.
pub inline fn rotateByQuat(quat: [4]f32, vec: Vec3) Vec3 {
    const qv: Vec3 = .{ quat[0], quat[1], quat[2] };
    const qw: f32 = quat[3];
    const uv = cross(qv, vec);
    const uuv = cross(qv, uv);
    return add(vec, scale(add(scale(uv, qw), uuv), 2.0));
}

/// Rotate `vec` by the conjugate (inverse) of a unit quaternion `(qx, qy, qz, qw)`.
pub inline fn invRotateByQuat(quat: [4]f32, vec: Vec3) Vec3 {
    return rotateByQuat(.{ -quat[0], -quat[1], -quat[2], quat[3] }, vec);
}

/// Transform a point by a row-major 4x4 matrix `[4]@Vector(4, f32)` (matching `math.Mat`).
pub inline fn transformPoint(mat: [4]@Vector(4, f32), point: Vec3) Vec3 {
    return .{
        point[0] * mat[0][0] + point[1] * mat[1][0] + point[2] * mat[2][0] + mat[3][0],
        point[0] * mat[0][1] + point[1] * mat[1][1] + point[2] * mat[2][1] + mat[3][1],
        point[0] * mat[0][2] + point[1] * mat[1][2] + point[2] * mat[2][2] + mat[3][2],
    };
}

/// Axis-aligned bounding box.
pub const Aabb = struct {
    min: Vec3 = .{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32) },
    max: Vec3 = .{ -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) },

    /// Empty box that expands cleanly on first `include`.
    pub const empty: Aabb = .{};

    /// Expand this box to contain `point`.
    pub inline fn include(self: *Aabb, point: Vec3) void {
        self.min[0] = @min(self.min[0], point[0]);
        self.min[1] = @min(self.min[1], point[1]);
        self.min[2] = @min(self.min[2], point[2]);
        self.max[0] = @max(self.max[0], point[0]);
        self.max[1] = @max(self.max[1], point[1]);
        self.max[2] = @max(self.max[2], point[2]);
    }

    /// Expand this box to contain `other`.
    pub inline fn includeBox(self: *Aabb, other: Aabb) void {
        self.include(other.min);
        self.include(other.max);
    }

    /// Return a box expanded symmetrically by `pad` on every axis.
    pub inline fn expanded(self: Aabb, pad: f32) Aabb {
        return .{
            .min = .{ self.min[0] - pad, self.min[1] - pad, self.min[2] - pad },
            .max = .{ self.max[0] + pad, self.max[1] + pad, self.max[2] + pad },
        };
    }

    /// True if `self` overlaps `other`.
    pub inline fn overlaps(self: Aabb, other: Aabb) bool {
        return self.min[0] <= other.max[0] and self.max[0] >= other.min[0] and
            self.min[1] <= other.max[1] and self.max[1] >= other.min[1] and
            self.min[2] <= other.max[2] and self.max[2] >= other.min[2];
    }

    /// True if `point` lies within `self` expanded by `pad`.
    pub inline fn containsPadded(self: Aabb, point: Vec3, pad: f32) bool {
        return point[0] >= self.min[0] - pad and point[0] <= self.max[0] + pad and
            point[1] >= self.min[1] - pad and point[1] <= self.max[1] + pad and
            point[2] >= self.min[2] - pad and point[2] <= self.max[2] + pad;
    }

    /// Squared distance from `point` to this AABB (0 when inside).
    pub inline fn distSqToPoint(self: Aabb, point: Vec3) f32 {
        var sq: f32 = 0;
        inline for (0..3) |axis| {
            if (point[axis] < self.min[axis]) {
                const delta = self.min[axis] - point[axis];
                sq += delta * delta;
            } else if (point[axis] > self.max[axis]) {
                const delta = point[axis] - self.max[axis];
                sq += delta * delta;
            }
        }
        return sq;
    }
};

/// Which Voronoi feature of triangle `(va, vb, vc)` realised the closest point.
/// Used by `MeshCollider` to pick the exact angle-weighted pseudonormal
/// (Bærentzen & Aanæs 2005) so signed distance is unambiguous even in sharp
/// concave creases like the back of a bent knee.
pub const TriangleFeature = enum(u8) {
    vertex_a,
    vertex_b,
    vertex_c,
    edge_ab,
    edge_bc,
    edge_ca,
    face,
};

/// Result of `closestPointOnTriangle`.
pub const TriangleClosest = struct {
    point: Vec3,
    bary: Vec3,
    dist_sq: f32,
    feature: TriangleFeature,
};

/// Exact closest point on triangle `(va, vb, vc)` to `query` (Ericson,
/// *Real-Time Collision Detection*, §5.1.5), returning barycentric weights and
/// the exact Voronoi feature.
pub fn closestPointOnTriangle(query: Vec3, va: Vec3, vb: Vec3, vc: Vec3) TriangleClosest {
    const ab = sub(vb, va);
    const ac = sub(vc, va);
    const ap = sub(query, va);

    const d1 = dot(ab, ap);
    const d2 = dot(ac, ap);
    if (d1 <= 0.0 and d2 <= 0.0) {
        return .{ .point = va, .bary = .{ 1, 0, 0 }, .dist_sq = distSq(query, va), .feature = .vertex_a };
    }

    const bp = sub(query, vb);
    const d3 = dot(ab, bp);
    const d4 = dot(ac, bp);
    if (d3 >= 0.0 and d4 <= d3) {
        return .{ .point = vb, .bary = .{ 0, 1, 0 }, .dist_sq = distSq(query, vb), .feature = .vertex_b };
    }

    const vc_region = d1 * d4 - d3 * d2;
    if (vc_region <= 0.0 and d1 >= 0.0 and d3 <= 0.0) {
        const denom = d1 - d3;
        const param = if (denom > 1e-12) d1 / denom else 0.0;
        const closest = addScaled(va, ab, param);
        return .{
            .point = closest,
            .bary = .{ 1.0 - param, param, 0.0 },
            .dist_sq = distSq(query, closest),
            .feature = .edge_ab,
        };
    }

    const cp = sub(query, vc);
    const d5 = dot(ab, cp);
    const d6 = dot(ac, cp);
    if (d6 >= 0.0 and d5 <= d6) {
        return .{ .point = vc, .bary = .{ 0, 0, 1 }, .dist_sq = distSq(query, vc), .feature = .vertex_c };
    }

    const vb_region = d5 * d2 - d1 * d6;
    if (vb_region <= 0.0 and d2 >= 0.0 and d6 <= 0.0) {
        const denom = d2 - d6;
        const param = if (denom > 1e-12) d2 / denom else 0.0;
        const closest = addScaled(va, ac, param);
        return .{
            .point = closest,
            .bary = .{ 1.0 - param, 0.0, param },
            .dist_sq = distSq(query, closest),
            .feature = .edge_ca,
        };
    }

    const va_region = d3 * d6 - d5 * d4;
    if (va_region <= 0.0 and (d4 - d3) >= 0.0 and (d5 - d6) >= 0.0) {
        const num = d4 - d3;
        const denom = num + (d5 - d6);
        const param = if (denom > 1e-12) num / denom else 0.0;
        const bc = sub(vc, vb);
        const closest = addScaled(vb, bc, param);
        return .{
            .point = closest,
            .bary = .{ 0.0, 1.0 - param, param },
            .dist_sq = distSq(query, closest),
            .feature = .edge_bc,
        };
    }

    const total = va_region + vb_region + vc_region;
    if (!(total > 1e-18)) {
        return .{ .point = va, .bary = .{ 1, 0, 0 }, .dist_sq = distSq(query, va), .feature = .vertex_a };
    }
    const inv_total = 1.0 / total;
    const bary_b = vb_region * inv_total;
    const bary_c = vc_region * inv_total;
    const bary_a = 1.0 - bary_b - bary_c;
    const closest = add(add(scale(va, bary_a), scale(vb, bary_b)), scale(vc, bary_c));
    return .{
        .point = closest,
        .bary = .{ bary_a, bary_b, bary_c },
        .dist_sq = distSq(query, closest),
        .feature = .face,
    };
}

/// Result of `closestPointsOnSegments`.
pub const SegmentClosest = struct {
    param_first: f32,
    param_second: f32,
    point_first: Vec3,
    point_second: Vec3,
    dist_sq: f32,
};

/// Exact closest points between segments `(p1, q1)` and `(p2, q2)` (Ericson,
/// *Real-Time Collision Detection*, §5.1.9).
pub fn closestPointsOnSegments(p1: Vec3, q1: Vec3, p2: Vec3, q2: Vec3) SegmentClosest {
    const dir1 = sub(q1, p1);
    const dir2 = sub(q2, p2);
    const diff = sub(p1, p2);
    const len_sq1 = dot(dir1, dir1);
    const len_sq2 = dot(dir2, dir2);
    const proj2 = dot(dir2, diff);

    var param1: f32 = 0.0;
    var param2: f32 = 0.0;

    if (len_sq1 <= 1e-12 and len_sq2 <= 1e-12) {
        return .{ .param_first = 0, .param_second = 0, .point_first = p1, .point_second = p2, .dist_sq = distSq(p1, p2) };
    }
    if (len_sq1 <= 1e-12) {
        param2 = std.math.clamp(proj2 / len_sq2, 0.0, 1.0);
    } else {
        const proj1 = dot(dir1, diff);
        if (len_sq2 <= 1e-12) {
            param1 = std.math.clamp(-proj1 / len_sq1, 0.0, 1.0);
        } else {
            const cross_dot = dot(dir1, dir2);
            const denom = len_sq1 * len_sq2 - cross_dot * cross_dot;
            if (denom > 1e-12) {
                param1 = std.math.clamp((cross_dot * proj2 - proj1 * len_sq2) / denom, 0.0, 1.0);
            } else {
                param1 = 0.0;
            }
            param2 = (cross_dot * param1 + proj2) / len_sq2;
            if (param2 < 0.0) {
                param2 = 0.0;
                param1 = std.math.clamp(-proj1 / len_sq1, 0.0, 1.0);
            } else if (param2 > 1.0) {
                param2 = 1.0;
                param1 = std.math.clamp((cross_dot - proj1) / len_sq1, 0.0, 1.0);
            }
        }
    }

    const point1 = addScaled(p1, dir1, param1);
    const point2 = addScaled(p2, dir2, param2);
    return .{
        .param_first = param1,
        .param_second = param2,
        .point_first = point1,
        .point_second = point2,
        .dist_sq = distSq(point1, point2),
    };
}
