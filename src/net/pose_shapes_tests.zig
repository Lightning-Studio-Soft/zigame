//! The geometry a past pose is tested with answers what the physics engine
//! answers for the same shape in the same place: a hit where a player saw their
//! target is judged by the rule of a hit where the target is.
const std = @import("std");
const lag_comp = @import("lag_comp.zig");
const pose_shapes = @import("pose_shapes.zig");
const components = @import("../components/mod.zig");
const physics = @import("../physics/physics.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;

const Pose = lag_comp.Pose;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

fn pose(centre: [3]f32, shape: lag_comp.Shape) Pose {
    return .{ .entity = 1, .slot = 2, .centre = centre, .rotation = .{ 0, 0, 0, 1 }, .shape = shape, .trigger = false };
}

test "the distance to a pose is to its surface, and less than nothing inside" {
    const ball = pose(.{ 0, 0, 0 }, .{ .sphere = 1 });
    try expectApproxEqAbs(@as(f32, 2), pose_shapes.distanceTo(ball, .{ 3, 0, 0 }), 1e-5);
    try expectApproxEqAbs(@as(f32, -1), pose_shapes.distanceTo(ball, .{ 0, 0, 0 }), 1e-5);
    const pill = pose(.{ 0, 1, 0 }, .{ .capsule = .{ .radius = 0.5, .half = 1 } });
    try expectApproxEqAbs(@as(f32, 1.5), pose_shapes.distanceTo(pill, .{ 2, 1.7, 0 }), 1e-5);
    try expectApproxEqAbs(@as(f32, 1), pose_shapes.distanceTo(pill, .{ 0, 3.5, 0 }), 1e-5);
    const crate = pose(.{ 0, 0, 0 }, .{ .box = .{ 1, 2, 3 } });
    try expectApproxEqAbs(@as(f32, 5), pose_shapes.distanceTo(crate, .{ 4, 6, 0 }), 1e-5);
    try expectApproxEqAbs(@as(f32, -0.25), pose_shapes.distanceTo(crate, .{ 0.75, 0, 0 }), 1e-5);
}

test "a line's nearest point is found at its ends too" {
    const ball = pose(.{ 0, 0, 0 }, .{ .sphere = 1 });
    const passing = pose_shapes.nearest(ball, .{ -4, 3, 0 }, .{ 4, 3, 0 });
    try expectApproxEqAbs(@as(f32, 2), passing.distance, 1e-3);
    try expectApproxEqAbs(@as(f32, 0.5), passing.along, 1e-2);
    try std.testing.expectEqual(@as(f32, 1), pose_shapes.nearest(ball, .{ -8, 0, 0 }, .{ -4, 0, 0 }).along);
    try std.testing.expectEqual(@as(f32, 0), pose_shapes.nearest(ball, .{ 4, 0, 0 }, .{ 9, 0, 0 }).along);
}

test "a past pose answers rays, moving spheres, spheres and boxes as the engine does for the same body, with depth and without" {
    var generator = std.Random.DefaultPrng.init(0x5eed);
    const random = generator.random();
    const rounds = 60;
    const asked = 24;
    for ([_]physics.Engine{ .three_d, .two_d }) |engine| {
        const flat = engine == .two_d;
        var met: [4]usize = @splat(0);
        for (0..rounds) |round| {
            var world = World.init(allocator);
            defer world.deinit();
            const simulation = try physics.PhysicsWorld.createWith(allocator, engine);
            defer simulation.destroy();
            const entity = try world.createNamedEntity("Target");
            const place = somewhere(random, 1, flat);
            try world.setComponent(entity, Transform, .{ .position = place, .rotation = someTurn(random, flat) });
            try world.setComponent(entity, components.RigidBody, .{ .motion = .static });
            const collider = components.Collider{
                .shape = ([_]components.ColliderShape{ .box, .sphere, .capsule })[round % 3],
                .size = math.vec3(0.3 + random.float(f32), 0.3 + random.float(f32), 0.3 + random.float(f32)),
                .radius = 0.2 + random.float(f32) * 0.5,
                .height = 1.5 + random.float(f32),
            };
            try world.setComponent(entity, components.Collider, collider);
            // Whoever stands under a slot is written down with its shape.
            try world.setComponent(entity, components.PlayerSlot, .{ .slot = 2 });
            simulation.sync(&world);
            var poses: std.ArrayList(Pose) = .empty;
            defer poses.deinit(allocator);
            try lag_comp.collect(allocator, &world, &poses);
            var target = poses.items[0];
            // Where depth is no distance a box has no end in it.
            if (flat and target.shape == .box) target.shape.box[2] = endless;

            for (0..asked) |_| {
                const from = somewhere(random, 5, flat);
                const unit = math.normalize3(place + somewhere(random, 1.5, flat) - from);
                const start = lanes(from);
                const way = lanes(unit);

                const ray = simulation.raycastFiltered(from, unit, 20, .{});
                const past_ray = pose_shapes.ray(target, start, way, 20);
                if (!grazes(target, start, way, 0, 2e-2)) try expectAlike(ray, past_ray, 1e-2, &met[0]);

                const radius = 0.05 + random.float(f32) * 0.6;
                const cast = simulation.sphereCast(from, radius, unit, 20, .{});
                const past_cast = pose_shapes.sweep(target, start, way, 20, radius, flat);
                if (!grazes(target, start, way, radius, rounded)) try expectAlike(cast, past_cast, 2 * rounded, &met[1]);

                var found: [2]u32 = undefined;
                const beside = place + somewhere(random, 2, flat);
                const gap = pose_shapes.distanceTo(target, lanes(beside)) - radius;
                if (@abs(gap) > rounded) {
                    const touches = simulation.overlapSphere(beside, radius, .{}, &found) == 1;
                    errdefer std.debug.print("a sphere of {d} at {any}, {d} from {any} in {t}\n", .{ radius, beside, gap, target, engine });
                    try std.testing.expectEqual(touches, lag_comp.sphereOverlaps(target, lanes(beside), radius));
                    met[2] += @intFromBool(touches);
                }

                const half = math.vec3(0.1 + random.float(f32) * 0.8, 0.1 + random.float(f32) * 0.8, 0.1 + random.float(f32) * 0.8);
                const box_turn = someTurn(random, flat);
                const inside = pose_shapes.boxTouches(target, lanes(beside), boxHalf(half - math.splat(rounded), flat), box_turn);
                const outside = pose_shapes.boxTouches(target, lanes(beside), boxHalf(half + math.splat(rounded), flat), box_turn);
                // Not where the rounding decides.
                if (inside == outside) {
                    const touches = simulation.overlapBox(beside, half, box_turn, .{}, &found) == 1;
                    errdefer std.debug.print("a box of {any} turned {any} at {any} against {any} in {t}\n", .{ half, box_turn, beside, target, engine });
                    try std.testing.expectEqual(touches, inside);
                    met[3] += @intFromBool(touches);
                }
            }
        }
        for (met) |count| try expect(count > 100);
    }
}

/// Both met it, as far away, or neither did.
fn expectAlike(engine: ?physics.RaycastHit, past: ?lag_comp.Hit, near: f32, met: *usize) !void {
    errdefer std.debug.print("the engine: {any}\nthe past: {any}\n", .{ engine, past });
    try std.testing.expectEqual(engine != null, past != null);
    if (engine) |hit| {
        met.* += 1;
        try expectApproxEqAbs(hit.distance, past.?.distance, near);
    }
}

/// Half the depth of a box in a world without depth, metres.
const endless: f32 = 1e6;
/// How far in from the corner of a box the engine's rounded one ends, metres.
const rounded: f32 = 0.04;

fn boxHalf(half: math.Vec, flat: bool) [3]f32 {
    var extent = lanes(half);
    if (flat) extent[2] = endless;
    return extent;
}

/// Within `reach` of the middle on every axis there is.
fn somewhere(random: std.Random, reach: f32, flat: bool) math.Vec {
    const across = reach * (random.float(f32) * 2 - 1);
    const up = reach * (random.float(f32) * 2 - 1);
    return math.vec3(across, up, if (flat) 0 else reach * (random.float(f32) * 2 - 1));
}

test "a box that lies along a body's edge touches it only when it does" {
    // Two bars crossed like an X, one above the other: no face tells them apart.
    const bar = pose(.{ 0, 0, 0 }, .{ .box = .{ 3, 0.1, 0.1 } });
    const across = [4]f32{ 0, @sin(@as(f32, std.math.pi) / 4), 0, @cos(@as(f32, std.math.pi) / 4) };
    try expect(pose_shapes.boxTouches(bar, .{ 0, 0.19, 0 }, .{ 3, 0.1, 0.1 }, across));
    try expect(!pose_shapes.boxTouches(bar, .{ 0, 0.21, 0 }, .{ 3, 0.1, 0.1 }, across));
}

/// Whether the line only just touches or just misses, where a rounding decides.
fn grazes(target: Pose, start: [3]f32, way: [3]f32, radius: f32, near: f32) bool {
    const end = lag_comp.add(start, lag_comp.scaled(way, 20));
    return @abs(pose_shapes.nearest(target, start, end).distance - radius) < near;
}

/// A turn about any axis, or in a flat world about the one there is.
fn someTurn(random: std.Random, flat: bool) math.Quat {
    if (flat) {
        const half_angle = random.float(f32) * std.math.pi;
        return .{ 0, 0, @sin(half_angle), @cos(half_angle) };
    }
    const raw: [4]f32 = .{ random.float(f32) - 0.5, random.float(f32) - 0.5, random.float(f32) - 0.5, random.float(f32) - 0.5 };
    var squared: f32 = 0;
    for (raw) |lane| squared += lane * lane;
    return @as(math.Quat, raw) / math.splat(@max(@sqrt(squared), 1e-3));
}

fn lanes(vector: math.Vec) [3]f32 {
    const all: [4]f32 = vector;
    return all[0..3].*;
}
