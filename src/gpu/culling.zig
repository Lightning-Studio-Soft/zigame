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
//! the shadow passes alone (`Visibility.shadow_only`) when its box reaches
//! something that receives a shadow this frame: the sun's cascade volume, or
//! the sphere of a point light that owns a cube map (`ShadowReach`).
//! Anything past both was clipped by every shadow pass anyway.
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

/// What can receive a shadow this frame. Empty (the default) means no shadow
/// pass runs at all, and a caster out of view is simply culled.
pub const ShadowReach = struct {
    /// The sun's cascade as a frustum (its light-space view-projection); null
    /// when no directional light casts this frame.
    sun: ?Frustum = null,
    /// The point lights that own a cube map this frame, each as far as it reaches.
    points: []const Sphere = &.{},

    /// Whether a caster inside `box` can draw into any shadow map this frame.
    pub fn reaches(self: ShadowReach, box: Box) bool {
        if (self.sun) |sun| {
            if (sun.intersects(box)) return true;
        }
        for (self.points) |sphere| {
            if (sphereIntersectsBox(sphere, box)) return true;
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
