//! **The water both engines float bodies in** (docs/PHYSICS.md → "Buoyancy").
//!
//! `gather` reads every enabled `Buoyancy` component into a flat list once per
//! `sync` — world-space boxes with their surface height, or the waves of the
//! `Water` it follows — so the step that applies the forces never touches the ECS. The 3D engine hands each overlap to
//! Jolt's own `ApplyBuoyancyImpulse`; the 2D engine has no such call, so the
//! submerged part of a body's polygon or circle, and the same impulse formula
//! Jolt uses (Game Programming Gems 6, 2.5, with Jolt's quadratic drag), are
//! computed here in plain arithmetic.
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const Transform = @import("../math/transform.zig").Transform;
const surface_mod = @import("../water/surface.zig");

const World = world_mod.World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const Buoyancy = components.Buoyancy;

/// One pool, in world space.
pub const Water = struct {
    entity: Entity,
    min: [3]f32,
    max: [3]f32,
    buoyancy: f32,
    linear_drag: f32,
    angular_drag: f32,
    flow: [3]f32,
    /// The waves it has in the place of a flat top (`Buoyancy.follow_water`); the
    /// box is then what holds all of them.
    waves: ?surface_mod.Surface = null,

    /// What a body in the box `lo`..`hi` floats on: the box's top face, or the
    /// waves under it. Null for one beside the water.
    pub fn bed(self: *const Water, lo: [3]f32, hi: [3]f32) ?surface_mod.Bed {
        const waves = &(self.waves orelse return .{
            .point = .{ 0.5 * (lo[0] + hi[0]), self.max[1], 0.5 * (lo[2] + hi[2]) },
            .normal = .{ 0, 1, 0 },
            .flow = self.flow,
        });
        var out = waves.under(lo, hi) orelse return null;
        for (&out.flow, self.flow) |*lane, flow| lane.* += flow;
        return out;
    }

    /// Whether a box `lo`..`hi` reaches into this water at all.
    pub fn touches(self: Water, lo: [3]f32, hi: [3]f32, dimensions: usize) bool {
        for (0..dimensions) |lane| {
            if (hi[lane] < self.min[lane] or lo[lane] > self.max[lane]) return false;
        }
        return true;
    }
};

/// Every enabled `Buoyancy` in entity order, rebuilt into `out`, its waves as they
/// are at `time` of the scene's clock. A pool whose entity has no `Transform` has no
/// place in the world and is skipped, and so is one that follows a water that is not
/// there.
pub fn gather(world: *World, allocator: std.mem.Allocator, out: *std.ArrayList(Water), time: f32) void {
    out.clearRetainingCapacity();
    for (world.entitiesWith(Buoyancy)) |entity| {
        const pool = (world.getComponent(entity, Buoyancy) orelse continue).*;
        if (!pool.enabled) continue;
        if (world.getComponent(entity, Transform) == null) continue;
        const centre = world_matrices.transformOf(world, entity).position + pool.offset;
        const half: [4]f32 = pool.size;
        const middle: [4]f32 = centre;
        var water = Water{
            .entity = entity,
            .min = undefined,
            .max = undefined,
            .buoyancy = pool.buoyancy,
            .linear_drag = pool.linear_drag,
            .angular_drag = pool.angular_drag,
            .flow = .{ pool.flow[0], pool.flow[1], pool.flow[2] },
        };
        if (pool.follow_water) {
            const waves = surface_mod.Surface.of(world, entity, time) orelse continue;
            water.min, water.max = waves.box();
            water.waves = waves;
        } else for (0..3) |lane| {
            water.min[lane] = middle[lane] - @abs(half[lane]);
            water.max[lane] = middle[lane] + @abs(half[lane]);
        }
        out.append(allocator, water) catch return;
    }
}

// ─── 2D: what is under the surface ─────────────────────────────────────────

/// An area and where its centre is, in the plane.
pub const Area = struct {
    area: f32,
    centroid: [2]f32,
};

/// Most vertices a clipped polygon can have: Box2D's eight plus one per cut.
pub const max_vertices: usize = 10;

/// The part of the convex polygon `points` (world space, any winding) below
/// `surface`, by clipping against the line y = surface and the shoelace
/// formula. Zero area when it is all above.
pub fn submergedPolygon(points: []const [2]f32, surface: f32) Area {
    var clipped: [max_vertices + 2][2]f32 = undefined;
    var count: usize = 0;
    for (points, 0..) |current, index| {
        const next = points[(index + 1) % points.len];
        const current_in = current[1] <= surface;
        const next_in = next[1] <= surface;
        if (current_in) {
            clipped[count] = current;
            count += 1;
        }
        if (current_in != next_in) {
            const t = (surface - current[1]) / (next[1] - current[1]);
            clipped[count] = .{ current[0] + (next[0] - current[0]) * t, surface };
            count += 1;
        }
    }
    return polygonArea(clipped[0..count]);
}

/// Area and centroid of a simple polygon (shoelace), always a positive area.
pub fn polygonArea(points: []const [2]f32) Area {
    if (points.len < 3) return .{ .area = 0, .centroid = .{ 0, 0 } };
    var twice: f32 = 0;
    var cx: f32 = 0;
    var cy: f32 = 0;
    for (points, 0..) |current, index| {
        const next = points[(index + 1) % points.len];
        const cross = current[0] * next[1] - next[0] * current[1];
        twice += cross;
        cx += (current[0] + next[0]) * cross;
        cy += (current[1] + next[1]) * cross;
    }
    if (@abs(twice) < 1.0e-12) return .{ .area = 0, .centroid = points[0] };
    return .{ .area = @abs(twice) * 0.5, .centroid = .{ cx / (3 * twice), cy / (3 * twice) } };
}

/// The part of a circle below `surface`: A = r² acos(-c/r) + c √(r² - c²),
/// centroid y = -(2/3)(r² - c²)^(3/2) / A relative to the centre, with c the
/// surface's height over the centre (docs/PHYSICS.md → "Buoyancy" → "In 2D").
pub fn submergedCircle(centre: [2]f32, radius: f32, surface: f32) Area {
    if (radius <= 0) return .{ .area = 0, .centroid = centre };
    const c = std.math.clamp(surface - centre[1], -radius, radius);
    if (c <= -radius) return .{ .area = 0, .centroid = centre };
    const chord = @sqrt(@max(radius * radius - c * c, 0));
    const area = radius * radius * std.math.acos(-c / radius) + c * chord;
    if (area <= 1.0e-12) return .{ .area = 0, .centroid = centre };
    const moment = (2.0 / 3.0) * chord * chord * chord;
    return .{ .area = area, .centroid = .{ centre[0], centre[1] - moment / area } };
}

/// What `applyImpulse2d` needs to know about one body.
pub const Body2d = struct {
    mass: f32,
    inertia: f32,
    gravity_scale: f32,
    /// World centre of mass.
    centre: [2]f32,
    velocity: [2]f32,
    angular_velocity: f32,
    /// World-space box size, for the area the flow meets.
    size: [2]f32,
    total_area: f32,
    submerged: Area,
};

/// The impulses one step of water gives one 2D body: a linear impulse applied
/// at `point` and an angular impulse about the centre of mass. Jolt's
/// `Body::ApplyBuoyancyImpulse` term for term, in the plane: the water's density
/// is `buoyancy` times the body's, the lift is that density times the
/// submerged area times gravity, the drag is quadratic in the velocity of the
/// centre of buoyancy relative to the flow (and never more than stops it).
pub const Impulse2d = struct {
    linear: [2]f32,
    point: [2]f32,
    angular: f32,
};

pub fn impulse2d(body: Body2d, water: Water, flow: [2]f32, gravity: [2]f32, dt: f32) ?Impulse2d {
    if (body.submerged.area <= 0 or body.total_area <= 0 or body.mass <= 0) return null;
    const fluid_density = water.buoyancy * body.mass / body.total_area;
    const lift = -fluid_density * body.submerged.area * body.gravity_scale * dt;
    var linear = [2]f32{ lift * gravity[0], lift * gravity[1] };

    const arm = [2]f32{ body.submerged.centroid[0] - body.centre[0], body.submerged.centroid[1] - body.centre[1] };
    const point_velocity = [2]f32{
        body.velocity[0] - body.angular_velocity * arm[1],
        body.velocity[1] + body.angular_velocity * arm[0],
    };
    const relative = [2]f32{ flow[0] - point_velocity[0], flow[1] - point_velocity[1] };
    const speed_squared = relative[0] * relative[0] + relative[1] * relative[1];
    if (speed_squared > 1.0e-12) {
        const speed = @sqrt(speed_squared);
        // The width the flow meets, per unit depth of the plane.
        const facing = (@abs(relative[0]) * body.size[1] + @abs(relative[1]) * body.size[0]) / speed;
        const scale = 0.5 * fluid_density * water.linear_drag * facing * dt * speed;
        var drag = [2]f32{ scale * relative[0], scale * relative[1] };
        const change_squared = (drag[0] * drag[0] + drag[1] * drag[1]) / (body.mass * body.mass);
        if (change_squared > speed_squared) {
            const shrink = @sqrt(speed_squared / change_squared);
            drag = .{ drag[0] * shrink, drag[1] * shrink };
        }
        linear = .{ linear[0] + drag[0], linear[1] + drag[1] };
    }

    const width = (body.size[0] + body.size[1]) * 0.5;
    var angular = -water.angular_drag * body.submerged.area / body.total_area * dt * width * width * body.mass * body.angular_velocity;
    if (body.inertia > 0 and @abs(angular / body.inertia) > @abs(body.angular_velocity)) {
        angular = -body.angular_velocity * body.inertia;
    }
    return .{ .linear = linear, .point = body.submerged.centroid, .angular = angular };
}

test "half a unit box under the surface is half its area, centred a quarter down" {
    const square = [_][2]f32{ .{ -0.5, -0.5 }, .{ 0.5, -0.5 }, .{ 0.5, 0.5 }, .{ -0.5, 0.5 } };
    const half = submergedPolygon(&square, 0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), half.area, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, -0.25), half.centroid[1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), half.centroid[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), submergedPolygon(&square, 3).area, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), submergedPolygon(&square, -3).area, 1e-6);
}

test "a circle's submerged area runs from nothing through half to all of it" {
    const radius: f32 = 0.5;
    const whole = std.math.pi * radius * radius;
    try std.testing.expectApproxEqAbs(@as(f32, 0), submergedCircle(.{ 0, 0 }, radius, -1).area, 1e-6);
    const half = submergedCircle(.{ 0, 0 }, radius, 0);
    try std.testing.expectApproxEqAbs(whole * 0.5, half.area, 1e-5);
    // The centroid of a half disc is 4r / 3π below the diameter.
    try std.testing.expectApproxEqAbs(-4 * radius / (3 * std.math.pi), half.centroid[1], 1e-5);
    try std.testing.expectApproxEqAbs(whole, submergedCircle(.{ 0, 0 }, radius, 2).area, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0), submergedCircle(.{ 0, 0 }, radius, 2).centroid[1], 1e-5);
}

test "neutral buoyancy cancels gravity exactly for a body fully under water" {
    const water = Water{ .entity = 0, .min = .{ -5, -5, -5 }, .max = .{ 5, 5, 5 }, .buoyancy = 1, .linear_drag = 0, .angular_drag = 0, .flow = .{ 0, 0, 0 } };
    const body = Body2d{
        .mass = 3,
        .inertia = 1,
        .gravity_scale = 1,
        .centre = .{ 0, 0 },
        .velocity = .{ 0, 0 },
        .angular_velocity = 0,
        .size = .{ 1, 1 },
        .total_area = 1,
        .submerged = .{ .area = 1, .centroid = .{ 0, 0 } },
    };
    const push = impulse2d(body, water, .{ 0, 0 }, .{ 0, -9.81 }, 0.5).?;
    // m g dt upward: exactly what gravity takes away in the same step.
    try std.testing.expectApproxEqAbs(@as(f32, 3 * 9.81 * 0.5), push.linear[1], 1e-4);
}
