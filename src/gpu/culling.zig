//! **Frustum culling** (docs/RENDERING.md → "Culling"): which draws a camera
//! can see, and which of the ones it cannot still throw a shadow into what it
//! can. The renderer (`gpu/world_renderer.zig`) asks `classify` once per mesh
//! instance, and `intersects` once per sprite and per particle, before
//! anything reaches a GPU buffer.
//!
//! **Conservative, so it is exact.** A draw is dropped only when its whole
//! world-space box is outside one plane of the camera's frustum — the planes
//! `tilemap_chunks.Frustum` already takes from the very view-projection the
//! frame draws with — so everything that could put a pixel on screen is still
//! drawn, with the same bytes and in the same order among what is left: a
//! culled frame is pixel-equal to the same frame drawn whole
//! (`culling_render_tests.zig`).
//!
//! **Shadows are not the camera's.** A crate behind the camera can still
//! throw its shadow in front of it, so a caster outside the view is kept for
//! the shadow passes alone (`Visibility.shadow_only`) when a shadow map of the
//! frame can hold it (one of the sun's, a spot's, a lamp's cube) and what it
//! throws there can come into the view (`ShadowReach`). Anything outside every
//! map was clipped by every shadow pass anyway, and a shadow only goes further
//! the way its light goes: a tree behind the camera, with the sun ahead of it,
//! darkens nothing in the picture.
//!
//! Core tier: boxes, spheres and planes over the row-vector matrices the
//! renderer already has — no GPU, so it runs in the fast `zig build test`.
const std = @import("std");
const math = @import("../math/vec.zig");
const tilemap_chunks = @import("../assets/tilemap_chunks.zig");

/// An axis-aligned box in world space (shared with the tile map streamer).
pub const Box = tilemap_chunks.Box;
/// A view volume as six inward planes (shared with the tile map streamer).
pub const Frustum = tilemap_chunks.Frustum;

const Mat = math.Mat;
const Vec = math.Vec;

/// A sphere in world space: a point light's reach.
pub const Sphere = struct {
    center: [3]f32,
    radius: f32,
};

/// Where one draw goes this frame.
pub const Visibility = enum {
    /// In view: the main pass draws it (and the shadow passes, when it casts).
    drawn,
    /// Out of view, but its shadow can land in view: the shadow passes only.
    shadow_only,
    /// Neither: nothing draws it this frame.
    culled,
};

/// A convex volume: what lies on the inner side of every one of its planes.
/// With none it is everywhere.
pub const Volume = struct {
    /// Six planes and a light have no more: what stays of the six, and one
    /// through each edge of their outline (`castersInto`).
    planes: [10][4]f32 = undefined,
    count: usize = 0,

    /// `Frustum.intersects`, the same sums.
    pub fn intersects(self: *const Volume, box: Box) bool {
        for (self.planes[0..self.count]) |plane| {
            var distance = plane[3];
            for (0..3) |axis| distance += plane[axis] * (if (plane[axis] >= 0) box.max[axis] else box.min[axis]);
            if (distance < 0) return false;
        }
        return true;
    }

    /// One more plane, moved `margin` metres outwards.
    fn add(self: *Volume, plane: [4]f64, margin: f64) void {
        if (self.count == self.planes.len) return;
        const size = @sqrt(plane[0] * plane[0] + plane[1] * plane[1] + plane[2] * plane[2]);
        const slot = &self.planes[self.count];
        for (0..3) |axis| slot[axis] = @floatCast(plane[axis]);
        slot[3] = @floatCast(plane[3] + margin * size);
        self.count += 1;
    }
};

/// A view and its corners: what `castersInto` is asked about.
pub const Sight = struct {
    /// Left, right, bottom, top, near, far, each inwards.
    planes: [6][4]f64,
    /// Bit 0 of the index is right, bit 1 top and bit 2 far. Null when the view
    /// has no such eight (no far side, a broken matrix).
    corners: ?[8][3]f64,

    /// The view of a row-vector view-projection with depth in [0, 1].
    pub fn of(view_proj: Mat) Sight {
        // Arrays, not the SIMD rows: a vector cannot be indexed by a runtime lane.
        const rows = [4][4]f32{ view_proj[0], view_proj[1], view_proj[2], view_proj[3] };
        var out: Sight = undefined;
        for (0..4) |row| {
            const clip: [4]f64 = .{ rows[row][0], rows[row][1], rows[row][2], rows[row][3] };
            out.planes[0][row] = clip[3] + clip[0];
            out.planes[1][row] = clip[3] - clip[0];
            out.planes[2][row] = clip[3] + clip[1];
            out.planes[3][row] = clip[3] - clip[1];
            out.planes[4][row] = clip[2];
            out.planes[5][row] = clip[3] - clip[2];
        }
        var corners: [8][3]f64 = undefined;
        for (&corners, 0..) |*corner, index| corner.* = meeting(out.planes[index & 1], out.planes[2 + (index >> 1 & 1)], out.planes[4 + (index >> 2)]);
        out.corners = corners;
        for (corners) |corner| for (corner) |value| {
            if (!std.math.isFinite(value)) out.corners = null;
        };
        return out;
    }

    /// Where three planes meet; not finite when they do not.
    fn meeting(first: [4]f64, second: [4]f64, third: [4]f64) [3]f64 {
        const across = cross(second[0..3].*, third[0..3].*);
        const beside = cross(third[0..3].*, first[0..3].*);
        const beyond = cross(first[0..3].*, second[0..3].*);
        const volume = dot(first[0..3].*, across);
        var out: [3]f64 = undefined;
        for (&out, across, beside, beyond) |*value, one, two, three| value.* = -(first[3] * one + second[3] * two + third[3] * three) / volume;
        return out;
    }
};

/// All that can throw a shadow into a view: the view, drawn out towards the
/// light. A shadow only goes further the way its light goes, so what is outside
/// this darkens nothing in the picture. `light` is a lamp's place and 1, or for a
/// sun the way to it and 0; `margin` how far from a point, in metres, its shadow
/// is looked up at most.
///
/// Two kinds of plane bound it: those of the view with the light on their inner
/// side, and one through the light and each edge between such a plane and
/// another. Any plane with the light and every corner of the view inside is a
/// right one, so one that is off only leaves the volume too large.
pub fn castersInto(sight: *const Sight, light: [4]f32, margin: f32) Volume {
    var out = Volume{};
    const source = [4]f64{ light[0], light[1], light[2], light[3] };
    var slack: f64 = margin;
    if (sight.corners) |corners| for (corners) |corner| for (corner) |value| {
        // What the numbers of a frame lose so far from the origin.
        slack = @max(slack, margin + 1e-6 * @abs(value));
    };
    var kept: [6]bool = undefined;
    for (sight.planes, &kept) |plane, *keeps| {
        keeps.* = dot(plane[0..3].*, source[0..3].*) + plane[3] * source[3] >= 0;
        if (keeps.*) out.add(plane, slack);
    }
    const corners = if (sight.corners) |*all| all else return out;
    for (0..3) |axis| {
        // The four edges along an axis lie between a side of each of the others.
        const sides = [2]usize{ (axis + 1) % 3, (axis + 2) % 3 };
        for (0..4) |which| {
            const at = [2]usize{ which & 1, which >> 1 };
            if (kept[sides[0] * 2 + at[0]] == kept[sides[1] * 2 + at[1]]) continue;
            const start = at[0] << @intCast(sides[0]) | at[1] << @intCast(sides[1]);
            if (planeThrough(corners, start, start | @as(usize, 1) << @intCast(axis), source)) |plane| out.add(plane, slack);
        }
    }
    return out;
}

/// The plane through two corners and the light, with every corner on its inner
/// side; null when they are in line.
fn planeThrough(corners: *const [8][3]f64, start: usize, end: usize, light: [4]f64) ?[4]f64 {
    var edge: [3]f64 = undefined;
    var way: [3]f64 = undefined;
    for (0..3) |axis| {
        edge[axis] = corners[end][axis] - corners[start][axis];
        way[axis] = light[axis] - light[3] * corners[start][axis];
    }
    var normal = cross(edge, way);
    const size = @sqrt(dot(normal, normal));
    if (!(size > 1e-6 * @sqrt(dot(edge, edge) * dot(way, way)))) return null;
    for (&normal) |*value| value.* /= size;
    const here = dot(normal, corners[start]);
    var least = here;
    var most = here;
    for (corners) |corner| {
        least = @min(least, dot(normal, corner));
        most = @max(most, dot(normal, corner));
    }
    if (most - here < here - least) {
        for (&normal) |*value| value.* = -value.*;
        least = -most;
    }
    return .{ normal[0], normal[1], normal[2], -least };
}

fn cross(left: [3]f64, right: [3]f64) [3]f64 {
    return .{ left[1] * right[2] - left[2] * right[1], left[2] * right[0] - left[0] * right[2], left[0] * right[1] - left[1] * right[0] };
}

fn dot(left: [3]f64, right: [3]f64) f64 {
    return left[0] * right[0] + left[1] * right[1] + left[2] * right[2];
}

/// The shadow maps of one light this frame.
pub const ShadowLight = struct {
    /// Whose shadow can be seen (`castersInto`). A map that is kept for another
    /// frame has to hold the others too: another view sees theirs.
    seen: Volume = .{},
    /// What its maps hold: nothing outside is drawn into one.
    holds: union(enum) {
        /// The sun's cascades, or a spot light's one map.
        boxes: []const Frustum,
        /// A point light's cube map, as far as it reaches.
        ball: Sphere,
    },
    /// The way the sun shines, for the sun: the same to the last bit whichever way the camera looks.
    sun: ?[3]f32 = null,
    /// The rain's map, looked into from above: here only in a frame that draws it.
    above: bool = false,

    /// Whether the shadow of a caster inside `box` can be seen this frame.
    fn reaches(self: *const ShadowLight, box: Box) bool {
        if (!self.seen.intersects(box)) return false;
        switch (self.holds) {
            .boxes => |volumes| for (volumes) |volume| {
                if (volume.intersects(box)) return true;
            },
            .ball => |sphere| return sphereIntersectsBox(sphere, box),
        }
        return false;
    }
};

/// What can receive a shadow this frame. Empty (the default) means no shadow
/// pass runs at all, and a caster out of view is simply culled.
pub const ShadowReach = struct {
    lights: []const ShadowLight = &.{},

    /// Whether the shadow of a caster inside `box` can be seen this frame.
    pub fn reaches(self: ShadowReach, box: Box) bool {
        for (self.lights) |*light| {
            if (light.reaches(box)) return true;
        }
        return false;
    }
};

/// How one draw is treated: drawn when its box meets `view`; else kept for
/// the shadow passes when it `casts` and its box reaches a shadow; else culled.
pub fn classify(box: Box, view: Frustum, casts: bool, reach: ShadowReach) Visibility {
    if (view.intersects(box)) return .drawn;
    if (casts and reach.reaches(box)) return .shadow_only;
    return .culled;
}

/// The world box around `local` after the row-vector matrix `model`
/// (`world = [x y z 1] · model`, zmath's convention): the transformed centre,
/// and an extent that sums each axis's absolute contribution (Arvo's method)
/// — exact for a box, and never smaller than the true box of its eight
/// corners. A NaN anywhere makes a NaN box, which `Frustum.intersects` never
/// rejects, so a broken transform is drawn (the old behaviour), never culled.
pub fn transformBox(local: Box, model: Mat) Box {
    const center = local.center();
    const half = [3]f32{
        (local.max[0] - local.min[0]) * 0.5,
        (local.max[1] - local.min[1]) * 0.5,
        (local.max[2] - local.min[2]) * 0.5,
    };
    // Arrays, not the SIMD rows: a vector cannot be indexed by a runtime lane.
    const rows = [4][4]f32{ model[0], model[1], model[2], model[3] };
    var out: Box = undefined;
    for (0..3) |column| {
        const middle = center[0] * rows[0][column] + center[1] * rows[1][column] + center[2] * rows[2][column] + rows[3][column];
        const reach = half[0] * @abs(rows[0][column]) + half[1] * @abs(rows[1][column]) + half[2] * @abs(rows[2][column]);
        out.min[column] = middle - reach;
        out.max[column] = middle + reach;
    }
    return out;
}

/// The box around a flat quad centred at `center` with half-extent vectors
/// `right` and `up` (a sprite's `SpriteInstance` basis).
pub fn quadBox(center: Vec, right: Vec, up: Vec) Box {
    const middle: [4]f32 = center;
    const across: [4]f32 = right;
    const along: [4]f32 = up;
    var out: Box = undefined;
    for (0..3) |axis| {
        const reach = @abs(across[axis]) + @abs(along[axis]);
        out.min[axis] = middle[axis] - reach;
        out.max[axis] = middle[axis] + reach;
    }
    return out;
}

/// The box around a camera-facing quad of half-extents `half_width` x
/// `half_height`, whatever way it turns: a ball of the quad's half diagonal.
pub fn billboardBox(center: Vec, half_width: f32, half_height: f32) Box {
    const radius = @sqrt(half_width * half_width + half_height * half_height);
    return .{
        .min = .{ center[0] - radius, center[1] - radius, center[2] - radius },
        .max = .{ center[0] + radius, center[1] + radius, center[2] + radius },
    };
}

/// The box around a mesh's vertices (anything with `px`/`py`/`pz`), or null
/// for a mesh with none — which is never culled, because nothing says where it is.
pub fn boxOfVertices(vertices: anytype) ?Box {
    if (vertices.len == 0) return null;
    var out = Box{ .min = @splat(std.math.inf(f32)), .max = @splat(-std.math.inf(f32)) };
    for (vertices) |vertex| {
        const point = [3]f32{ vertex.px, vertex.py, vertex.pz };
        for (0..3) |axis| {
            out.min[axis] = @min(out.min[axis], point[axis]);
            out.max[axis] = @max(out.max[axis], point[axis]);
        }
    }
    return out;
}

/// Whether `sphere` and `box` share a point (the closest point of the box to
/// the centre is within the radius).
pub fn sphereIntersectsBox(sphere: Sphere, box: Box) bool {
    var distance_squared: f32 = 0;
    for (0..3) |axis| {
        const closest = std.math.clamp(sphere.center[axis], box.min[axis], box.max[axis]);
        const delta = sphere.center[axis] - closest;
        distance_squared += delta * delta;
    }
    // `!(a > b)` rather than `a <= b`: a NaN keeps the draw.
    return !(distance_squared > sphere.radius * sphere.radius);
}

/// What culling did to one frame, for `WorldRenderer.frameStats` (the perf
/// overlay's and `bench`'s counts) and the tests.
pub const Stats = struct {
    /// Mesh instances the main pass skipped (their box was out of view).
    meshes: u32 = 0,
    /// Of those, how many the shadow passes still drew.
    shadow_only: u32 = 0,
    /// Sprites skipped.
    sprites: u32 = 0,
    /// Particles skipped.
    particles: u32 = 0,
    /// Decals whose box is out of view (docs/RENDERING.md → "Decals").
    decals: u32 = 0,
    /// Entities a `Lod` hid because the camera is past its `cull_distance`
    /// (docs/RENDERING.md → "Level of detail").
    distance: u32 = 0,
    /// Of the skipped meshes, sprites, particles and decals, those that were
    /// in the frustum but behind an `Occluder` (docs/RENDERING.md →
    /// "Occlusion culling").
    occluded: u32 = 0,

    /// Everything skipped by the main pass, shadow-only casters and
    /// distance-hidden entities included.
    pub fn total(self: Stats) u64 {
        return @as(u64, self.meshes) + self.sprites + self.particles + self.decals + self.distance;
    }
};

test {
    _ = @import("culling_tests.zig");
}
