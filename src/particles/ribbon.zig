//! Ribbons and trails as geometry (docs/RENDERING.md → "Particles" →
//! "Ribbons and trails"): a line of points turned into a camera-facing strip
//! of triangles. Pure Zig — the renderer uploads what this builds, the tests
//! read it as numbers.
//!
//! - **`render: ribbon`** — one strip through every live particle of the
//!   emitter, oldest first (`ribbonPoints`): a moving world-space emitter
//!   with no speed leaves a continuous ribbon behind it — a sword's swoosh, a
//!   missile's smoke.
//! - **`render: trail`** — every particle drags its own streak along the path
//!   it came by, `trail_seconds` long (`trailPoints`), tapering to nothing at
//!   the tail. The path is reconstructed from the particle's position,
//!   velocity and the emitter's gravity (exact for a ballistic particle with
//!   no drag), not stored, so a trail costs no memory per particle.
const std = @import("std");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const pool_mod = @import("pool.zig");
const system = @import("system.zig");

const Vec = math.Vec;
const Mat = math.Mat;
const Particle = pool_mod.Particle;
const ParticleEmitter = components.ParticleEmitter;

/// One corner of a strip, as the GPU reads it (48 bytes, plain `f32`).
pub const Vertex = extern struct {
    position: [3]f32,
    /// Texture coordinate along the strip: 0 at the head, 1 at the tail (0.5
    /// throughout for the default soft dot, whose middle column is its
    /// soft-edged profile).
    u: f32,
    /// Straight RGBA, 0..1.
    color: [4]f32,
    /// Texture coordinate across the strip: 0 on one edge, 1 on the other.
    v: f32,
    _pad: [3]f32 = .{ 0, 0, 0 },
};

comptime {
    std.debug.assert(@sizeOf(Vertex) == 48);
}

/// A point of a strip: where, how wide (metres) and what colour.
pub const Point = struct {
    position: Vec,
    width: f32,
    color: Vec,
};

/// How many points one particle's trail is made of.
pub const trail_points: usize = 8;

/// Append the triangles of one strip through `points` (head first), facing
/// `camera` — two triangles per segment, six vertices, so any number of
/// strips share one draw. Fewer than two points add nothing. `along_u`
/// false writes u = 0.5 everywhere (the default dot's soft profile).
pub fn appendStrip(allocator: std.mem.Allocator, out: *std.ArrayList(Vertex), points: []const Point, camera: Vec, along_u: bool) !void {
    if (points.len < 2) return;
    var previous_left: Vertex = undefined;
    var previous_right: Vertex = undefined;
    for (points, 0..) |point, index| {
        const before = points[if (index == 0) 0 else index - 1].position;
        const after = points[@min(index + 1, points.len - 1)].position;
        var tangent = after - before;
        if (math.length3(tangent)[0] < 1e-6) tangent = math.vec3(1, 0, 0);
        var to_camera = camera - point.position;
        if (math.length3(to_camera)[0] < 1e-6) to_camera = math.vec3(0, 0, 1);
        var side = math.cross3(tangent, to_camera);
        if (math.length3(side)[0] < 1e-6) side = math.cross3(tangent, math.vec3(0, 1, 0));
        if (math.length3(side)[0] < 1e-6) side = math.vec3(0, 0, 1);
        side = math.normalize3(side) * math.splat3(point.width * 0.5);
        const u: f32 = if (along_u) @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(points.len - 1)) else 0.5;
        const left = vertex(point.position + side, u, point.color, 0);
        const right = vertex(point.position - side, u, point.color, 1);
        if (index > 0) {
            try out.appendSlice(allocator, &.{ previous_left, previous_right, left, left, previous_right, right });
        }
        previous_left = left;
        previous_right = right;
    }
}

fn vertex(position: Vec, u: f32, color: Vec, v: f32) Vertex {
    return .{
        .position = .{ position[0], position[1], position[2] },
        .u = u,
        .color = .{ color[0], color[1], color[2], color[3] },
        .v = v,
    };
}

/// The particle's colour and width at its age, from the emitter's curves.
fn look(emitter: *const ParticleEmitter, particle: Particle) struct { width: f32, color: Vec } {
    const life_t = std.math.clamp(particle.age / particle.lifetime, 0.0, 1.0);
    return .{
        .width = math.lerpf(emitter.size_start, emitter.size_end, life_t),
        .color = math.lerp(emitter.color_start, emitter.color_end, life_t),
    };
}

/// The points of a `render: ribbon` strip: every live particle of the pool,
/// **youngest first** (the head is where the emitter is now), each at its
/// width and colour. Returns how many were written into `out` (the pool's
/// cap at most).
pub fn ribbonPoints(emitter: *const ParticleEmitter, pool: *const pool_mod.Pool, model: Mat, out: []Point) usize {
    const cap = @min(emitter.max_particles, pool_mod.max_capacity);
    var count: usize = 0;
    for (pool.slots[0..cap]) |particle| {
        if (!particle.isAlive() or count >= out.len) continue;
        const style = look(emitter, particle);
        out[count] = .{
            .position = system.worldPositionIn(particle, model, emitter.local_space),
            .width = style.width,
            .color = style.color,
        };
        // Keep the age beside the point for the sort below (in the unused
        // w lane of the position).
        out[count].position[3] = particle.age;
        count += 1;
    }
    std.mem.sort(Point, out[0..count], {}, youngestFirst);
    for (out[0..count]) |*point| point.position[3] = 0;
    return count;
}

fn youngestFirst(_: void, left: Point, right: Point) bool {
    return left.position[3] < right.position[3];
}

/// The points of one particle's `render: trail` streak, head first:
/// `trail_points` points back along its path over `trail_seconds` (never
/// further back than its birth), the width tapering to 0 and the alpha fading
/// to 0 at the tail. The path is `p - v·s + ½·g·s²` — the ballistic path
/// run backwards, exact without drag and a close approximation with it.
pub fn trailPoints(emitter: *const ParticleEmitter, particle: Particle, model: Mat, out: *[trail_points]Point) []const Point {
    const style = look(emitter, particle);
    const reach = @max(0, @min(emitter.trail_seconds, particle.age));
    for (out, 0..) |*point, index| {
        const along = @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(trail_points - 1));
        const back = reach * along;
        var past = particle;
        past.position = particle.position - particle.velocity * math.splat3(back) + emitter.gravity * math.splat3(0.5 * back * back);
        const fade = 1 - along;
        point.* = .{
            .position = system.worldPositionIn(past, model, emitter.local_space),
            .width = style.width * fade,
            .color = math.vec4(style.color[0], style.color[1], style.color[2], style.color[3] * fade),
        };
    }
    if (!(reach > 0)) return out[0..1];
    return out;
}

test {
    _ = @import("ribbon_tests.zig");
}
