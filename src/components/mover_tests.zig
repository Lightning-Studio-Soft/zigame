//! Tests for `Mover`: the four modes, the three loop rules, and the two events.
const std = @import("std");
const mover_mod = @import("mover.zig");
const support = @import("behaviour_test_support.zig");
const components = @import("mod.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;

const Mover = mover_mod.Mover;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A mover with `points` filled in, because a path is the fiddly part to build.
fn withPath(mode: mover_mod.Mode, loop: mover_mod.Loop, speed: f32, points: []const math.Vec) Mover {
    var mover = Mover{ .mode = mode, .loop = loop, .speed = speed };
    for (points, 0..) |position, index| {
        mover.points[index] = .{ .position = position };
    }
    mover.point_count = @intCast(points.len);
    return mover;
}

test "waypoints: it walks to the point at its speed and says it arrived" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const walker = try fixture.spawnAt("Walker", math.vec3(0, 0, 0));
    try fixture.world.setComponent(walker, Mover, withPath(.waypoints, .once, 2, &.{math.vec3(4, 0, 0)}));

    fixture.runSeconds(1.0);
    const half = fixture.positionOf(walker)[0];
    try expect(half > 1.9 and half < 2.1);
    try expectEqual(@as(usize, 0), fixture.recorder.count(.arrived));

    // Exactly on the point at t = 2 s, and it stops there (`once`).
    fixture.runSeconds(1.0);
    try expectEqual(@as(f32, 4), fixture.positionOf(walker)[0]);
    try expectEqual(@as(usize, 1), fixture.recorder.count(.arrived));
    fixture.runSeconds(1.0);
    try expectEqual(@as(f32, 4), fixture.positionOf(walker)[0]);
}

test "waypoints: loop wraps round, ping_pong turns back, and both say loop" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const looper = try fixture.spawnAt("Loop", math.vec3(0, 0, 0));
    try fixture.world.setComponent(looper, Mover, withPath(.waypoints, .loop, 4, &.{
        math.vec3(1, 0, 0),
        math.vec3(1, 0, 1),
    }));

    const pong = try fixture.spawnAt("Pong", math.vec3(0, 0, 0));
    try fixture.world.setComponent(pong, Mover, withPath(.waypoints, .ping_pong, 4, &.{
        math.vec3(1, 0, 0),
        math.vec3(-1, 0, 0),
    }));

    fixture.runSeconds(2.0);
    try expect(fixture.recorder.countAbout(.arrived, looper) >= 2);
    try expect(fixture.recorder.countAbout(.loop, looper) >= 1);
    try expect(fixture.recorder.countAbout(.loop, pong) >= 1);
    // Ping-pong stays between its two points, never past them.
    const x = fixture.positionOf(pong)[0];
    try expect(x >= -1.001 and x <= 1.001);
}

test "waypoints: wait holds it still at each point" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const walker = try fixture.spawnAt("Walker", math.vec3(0, 0, 0));
    var mover = withPath(.waypoints, .once, 4, &.{math.vec3(1, 0, 0)});
    mover.wait = 1.0;
    try fixture.world.setComponent(walker, Mover, mover);

    fixture.runSeconds(0.5);
    try expectEqual(@as(f32, 1), fixture.positionOf(walker)[0]);
    // Still waiting; nothing else happens.
    fixture.runSeconds(0.4);
    try expectEqual(@as(f32, 1), fixture.positionOf(walker)[0]);
    try expectEqual(@as(usize, 1), fixture.recorder.count(.arrived));
}

test "oscillate: it swings about where it started and comes back" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const bobber = try fixture.spawnAt("Bobber", math.vec3(0, 2, 0));
    try fixture.world.setComponent(bobber, Mover, .{
        .mode = .oscillate,
        .axis = math.vec3_up,
        .amplitude = 1,
        .period = 2,
    });

    fixture.runSeconds(0.5);
    try expect(fixture.positionOf(bobber)[1] > 2.9);
    fixture.runSeconds(0.5);
    try expect(@abs(fixture.positionOf(bobber)[1] - 2) < 0.05);
    fixture.runSeconds(0.5);
    try expect(fixture.positionOf(bobber)[1] < 1.1);
    // A full period is one `loop`.
    fixture.runSeconds(0.6);
    try expect(fixture.recorder.count(.loop) >= 1);
}

test "rotate: it is the old Spinner, and it wins over one on the same entity" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const turntable = try fixture.spawnAt("Turntable", math.vec3(0, 0, 0));
    try fixture.world.setComponent(turntable, Mover, .{ .mode = .rotate, .degrees_per_second = 90 });
    try fixture.world.setComponent(turntable, components.Spinner, .{ .degrees_per_second = 90 });

    fixture.runSeconds(1.0);
    // A quarter turn from the Mover; the Spinner is skipped, so it is not a
    // half turn.
    const facing = fixture.world.getComponent(turntable, Transform).?.forward();
    try expect(@abs(facing[0] + 1) < 0.05);
    try expect(@abs(facing[2]) < 0.05);

    // ...and the Spinner's own system agrees it has nothing to do here.
    const before = fixture.world.getComponent(turntable, Transform).?.rotation;
    components.spinner_mod.tick(&fixture.world, 1.0);
    try expect(std.meta.eql(before, fixture.world.getComponent(turntable, Transform).?.rotation));
}

test "look_at: it turns towards the target no faster than turn_speed" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const target = try fixture.spawnAt("Player", math.vec3(0, 0, 5));
    const sentry = try fixture.spawnAt("Sentry", math.vec3(0, 0, 0));
    try fixture.world.setComponent(sentry, Mover, .{
        .mode = .look_at,
        .target = target,
        .turn_speed = 90,
    });

    // 180° to turn at 90°/s: half way after one second.
    fixture.runSeconds(1.0);
    const half = fixture.world.getComponent(sentry, Transform).?.forward();
    try expect(@abs(half[2]) < 0.2);
    fixture.runSeconds(1.1);
    const done = fixture.world.getComponent(sentry, Transform).?.forward();
    try expect(done[2] > 0.99);
}

test "a Mover with no path, no axis or no target does nothing at all" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const empty = try fixture.spawnAt("Empty", math.vec3(1, 2, 3));
    try fixture.world.setComponent(empty, Mover, .{ .mode = .waypoints, .speed = 10 });
    const axisless = try fixture.spawnAt("Axisless", math.vec3(4, 5, 6));
    try fixture.world.setComponent(axisless, Mover, .{ .mode = .oscillate, .axis = math.vec3_zero, .amplitude = 5 });
    const aimless = try fixture.spawnAt("Aimless", math.vec3(7, 8, 9));
    try fixture.world.setComponent(aimless, Mover, .{ .mode = .look_at });
    const off = try fixture.spawnAt("Off", math.vec3(0, 0, 0));
    var disabled = withPath(.waypoints, .loop, 10, &.{math.vec3(9, 0, 0)});
    disabled.enabled = false;
    try fixture.world.setComponent(off, Mover, disabled);

    fixture.runSeconds(1.0);
    try expectEqual(@as(f32, 1), fixture.positionOf(empty)[0]);
    try expectEqual(@as(f32, 5), fixture.positionOf(axisless)[1]);
    try expectEqual(@as(f32, 9), fixture.positionOf(aimless)[2]);
    try expectEqual(@as(f32, 0), fixture.positionOf(off)[0]);
}

test "the descriptors cover every authored field, and none of the runtime ones" {
    try expectEqual(@as(usize, 11), mover_mod.fields.len);
    try expectEqual(@as(usize, 2), mover_mod.rows.len);
    for (mover_mod.fields) |field| try expect(field.tooltip.len > 0);
    try expect(mover_mod.meta.field("index") == null);
    try expect(mover_mod.meta.field("origin") == null);
    try expect(mover_mod.meta.rowTable("points") != null);
    try expect(mover_mod.meta.rowTable("reactions") != null);
}
