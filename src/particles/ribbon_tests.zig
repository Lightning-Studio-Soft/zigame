//! Ribbon and trail geometry, as numbers (docs/RENDERING.md → "Particles" →
//! "Ribbons and trails").
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const ribbon = @import("ribbon.zig");
const system = @import("system.zig");
const pool_mod = @import("pool.zig");

const testing = std.testing;
const World = world_mod.World;

fn point(x: f32, width: f32) ribbon.Point {
    return .{ .position = math.vec3(x, 0, 0), .width = width, .color = math.vec4(1, 1, 1, 1) };
}

test "a strip of three points is two segments: twelve vertices, facing the camera, as wide as asked" {
    var out: std.ArrayList(ribbon.Vertex) = .empty;
    defer out.deinit(testing.allocator);
    const points = [_]ribbon.Point{ point(0, 0.2), point(1, 0.2), point(2, 0.4) };
    // Camera straight in front (+Z): the strip lies across Y.
    try ribbon.appendStrip(testing.allocator, &out, &points, math.vec3(1, 0, 10), true);
    try testing.expectEqual(@as(usize, 12), out.items.len);
    // First segment's corners: ±0.1 in Y at x 0 and x 1.
    try testing.expectApproxEqAbs(@as(f32, 0.1), @abs(out.items[0].position[1]), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0), out.items[0].position[2], 1e-5);
    try testing.expectApproxEqAbs(-out.items[0].position[1], out.items[1].position[1], 1e-5);
    // The last point is twice as wide.
    try testing.expectApproxEqAbs(@as(f32, 0.2), @abs(out.items[11].position[1]), 1e-5);
    // u runs 0 → 1 along, v 0 / 1 across.
    try testing.expectEqual(@as(f32, 0), out.items[0].u);
    try testing.expectEqual(@as(f32, 1), out.items[11].u);
    try testing.expectEqual(@as(f32, 0), out.items[0].v);
    try testing.expectEqual(@as(f32, 1), out.items[1].v);
}

test "one point is no strip; the default dot's strip keeps u at its middle column" {
    var out: std.ArrayList(ribbon.Vertex) = .empty;
    defer out.deinit(testing.allocator);
    try ribbon.appendStrip(testing.allocator, &out, &.{point(0, 1)}, math.vec3(0, 0, 5), false);
    try testing.expectEqual(@as(usize, 0), out.items.len);
    try ribbon.appendStrip(testing.allocator, &out, &.{ point(0, 1), point(1, 1) }, math.vec3(0, 0, 5), false);
    for (out.items) |corner| try testing.expectEqual(@as(f32, 0.5), corner.u);
}

test "ribbon points are every live particle, youngest first" {
    var world = World.init(testing.allocator);
    defer world.deinit();
    const entity = try world.createEntity();
    try world.setComponent(entity, components.Transform, .{});
    // One particle a tick, carried along +X by moving the emitter.
    try world.setComponent(entity, components.ParticleEmitter, .{ .rate = 60, .speed = 0, .speed_jitter = 0, .gravity = math.vec3(0, 0, 0), .lifetime = 10, .render = .ribbon });
    for (0..5) |step| {
        world.getComponentMut(entity, components.Transform).?.position = math.vec3(@floatFromInt(step), 0, 0);
        system.tick(&world, 1.0 / 60.0);
    }
    const emitter = world.getComponent(entity, components.ParticleEmitter).?;
    const pool = world.getComponent(entity, pool_mod.Pool).?;
    var points: [16]ribbon.Point = undefined;
    const count = ribbon.ribbonPoints(emitter, pool, math.identity(), &points);
    try testing.expectEqual(@as(usize, 5), count);
    // The newest (at x 4) first, the oldest (x 0) last.
    try testing.expectApproxEqAbs(@as(f32, 4), points[0].position[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0), points[4].position[0], 1e-5);
    try testing.expectEqual(@as(f32, 0), points[0].position[3]);
}

test "a trail runs back along the ballistic path, tapering and fading to nothing" {
    const emitter = components.ParticleEmitter{ .gravity = math.vec3(0, -10, 0), .trail_seconds = 0.2, .size_start = 0.3, .size_end = 0.3 };
    const particle = pool_mod.Particle{
        .position = math.vec3(1, 2, 0),
        .velocity = math.vec3(5, 0, 0),
        .age = 1,
        .lifetime = 10,
    };
    var buffer: [ribbon.trail_points]ribbon.Point = undefined;
    const points = ribbon.trailPoints(&emitter, particle, math.identity(), &buffer);
    try testing.expectEqual(ribbon.trail_points, points.len);
    // Head: where the particle is, full width and alpha.
    try testing.expectApproxEqAbs(@as(f32, 1), points[0].position[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.3), points[0].width, 1e-6);
    // Tail, 0.2 s back: x 1 - 5·0.2 = 0; the particle is at the top of its
    // arc (no vertical speed), so 0.2 s ago it was still climbing, ½·10·0.04
    // = 0.2 m lower: y 1.8. Width and alpha 0.
    const tail = points[points.len - 1];
    try testing.expectApproxEqAbs(@as(f32, 0), tail.position[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1.8), tail.position[1], 1e-5);
    try testing.expectEqual(@as(f32, 0), tail.width);
    try testing.expectEqual(@as(f32, 0), tail.color[3]);
}

test "a trail never reaches back past the particle's birth" {
    const emitter = components.ParticleEmitter{ .gravity = math.vec3(0, 0, 0), .trail_seconds = 1 };
    const young = pool_mod.Particle{ .position = math.vec3(1, 0, 0), .velocity = math.vec3(10, 0, 0), .age = 0.05, .lifetime = 5 };
    var buffer: [ribbon.trail_points]ribbon.Point = undefined;
    const points = ribbon.trailPoints(&emitter, young, math.identity(), &buffer);
    // 0.05 s at 10 m/s: the tail is 0.5 m back, where it was born.
    try testing.expectApproxEqAbs(@as(f32, 0.5), points[points.len - 1].position[0], 1e-5);
    // Newborn: no trail at all yet (one point, no strip).
    const newborn = pool_mod.Particle{ .position = math.vec3(1, 0, 0), .velocity = math.vec3(10, 0, 0), .age = 0, .lifetime = 5 };
    try testing.expectEqual(@as(usize, 1), ribbon.trailPoints(&emitter, newborn, math.identity(), &buffer).len);
}
