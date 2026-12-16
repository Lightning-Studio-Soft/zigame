//! Tests for `FollowCamera`: the captured offset, the damping, the dead zone,
//! the presets, the bounds, and the pull-in against a stand-in wall (the real
//! physics world's is `ops/follow_camera_pull_in_tests.zig`).
const std = @import("std");
const follow_camera_mod = @import("follow_camera.zig");
const support = @import("behaviour_test_support.zig");
const components = @import("mod.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;

const FollowCamera = follow_camera_mod.FollowCamera;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A camera at `at` watching `target`, with the preset and damping given.
fn watcher(
    fixture: *support.Fixture,
    at: math.Vec,
    target: support.Entity,
    preset: follow_camera_mod.Preset,
    damping: f32,
) !support.Entity {
    const entity = try fixture.spawnAt("Camera", at);
    try fixture.world.setComponent(entity, FollowCamera, .{
        .target = target,
        .preset = preset,
        .damping = damping,
    });
    return entity;
}

test "it keeps the offset it was authored with, and catches up with damping" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const player = try fixture.spawnAt("Player", math.vec3(0, 0, 0));
    const camera = try watcher(&fixture, math.vec3(0, 12, 0), player, .top_down, 8);

    fixture.run(1);
    try expectEqual(@as(f32, 12), fixture.positionOf(camera)[1]);

    // Move the player and let the camera chase it.
    fixture.world.getComponentMut(player, Transform).?.position = math.vec3(10, 0, 0);
    fixture.run(1);
    const early = fixture.positionOf(camera)[0];
    try expect(early > 0 and early < 10);
    fixture.runSeconds(2.0);
    try expect(@abs(fixture.positionOf(camera)[0] - 10) < 0.05);
    // Height untouched: that is what top_down means.
    try expectEqual(@as(f32, 12), fixture.positionOf(camera)[1]);
}

test "a dead zone stops it chasing every wobble" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const player = try fixture.spawnAt("Player", math.vec3(0, 0, 0));
    const camera = try watcher(&fixture, math.vec3(0, 12, 0), player, .top_down, 20);
    fixture.world.getComponentMut(camera, FollowCamera).?.dead_zone = 1.0;
    fixture.run(1);

    fixture.world.getComponentMut(player, Transform).?.position = math.vec3(0.5, 0, 0);
    fixture.runSeconds(1.0);
    try expectEqual(@as(f32, 0), fixture.positionOf(camera)[0]);

    // Past the dead zone it moves, but only as far as the edge of it.
    fixture.world.getComponentMut(player, Transform).?.position = math.vec3(5, 0, 0);
    fixture.runSeconds(2.0);
    const settled = fixture.positionOf(camera)[0];
    try expect(settled > 3.5 and settled < 4.5);
}

test "an authored offset wins over the one it started with" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const player = try fixture.spawnAt("Player", math.vec3(0, 0, 0));
    const camera = try fixture.spawnAt("Camera", math.vec3(0, 3, 0));
    try fixture.world.setComponent(camera, FollowCamera, .{
        .target = player,
        .preset = .free,
        .damping = 20,
        .offset = math.vec3(0, 20, 0),
    });

    fixture.runSeconds(2.0);
    try expect(@abs(fixture.positionOf(camera)[1] - 20) < 0.1);
}

test "side_scroller keeps its depth, third_person turns to face" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const player = try fixture.spawnAt("Player", math.vec3(0, 0, 0));
    const side = try watcher(&fixture, math.vec3(0, 2, 10), player, .side_scroller, 20);
    const chase = try watcher(&fixture, math.vec3(0, 4, 8), player, .third_person, 20);
    fixture.run(1);

    fixture.world.getComponentMut(player, Transform).?.position = math.vec3(6, 1, -20);
    fixture.runSeconds(2.0);
    try expectEqual(@as(f32, 10), fixture.positionOf(side)[2]);
    try expect(@abs(fixture.positionOf(side)[0] - 6) < 0.2);
    // The chase camera followed all three axes and is looking down at it.
    try expect(@abs(fixture.positionOf(chase)[2] + 12) < 0.5);
    const facing = fixture.world.getComponent(chase, Transform).?.forward();
    try expect(facing[1] < 0);
}

test "bounds keep the camera inside the level" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const player = try fixture.spawnAt("Player", math.vec3(0, 0, 0));
    const camera = try watcher(&fixture, math.vec3(0, 12, 0), player, .top_down, 20);
    const follow = fixture.world.getComponentMut(camera, FollowCamera).?;
    follow.use_bounds = true;
    follow.bounds_min = math.vec3(-3, -100, -3);
    follow.bounds_max = math.vec3(3, 100, 3);
    fixture.run(1);

    fixture.world.getComponentMut(player, Transform).?.position = math.vec3(50, 0, 0);
    fixture.runSeconds(2.0);
    try expectEqual(@as(f32, 3), fixture.positionOf(camera)[0]);
}

test "no target, or disabled, leaves the camera exactly where it is" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const player = try fixture.spawnAt("Player", math.vec3(20, 0, 0));
    const aimless = try fixture.spawnAt("Camera", math.vec3(1, 2, 3));
    try fixture.world.setComponent(aimless, FollowCamera, .{ .damping = 20 });
    const off = try watcher(&fixture, math.vec3(4, 5, 6), player, .free, 20);
    fixture.world.getComponentMut(off, FollowCamera).?.enabled = false;

    fixture.runSeconds(1.0);
    try expectEqual(@as(f32, 1), fixture.positionOf(aimless)[0]);
    try expectEqual(@as(f32, 4), fixture.positionOf(off)[0]);
}

fn distance(fixture: *const support.Fixture, from: support.Entity, to: support.Entity) f32 {
    return math.length3(fixture.positionOf(from) - fixture.positionOf(to))[0];
}

test "a wall pulls a third_person or free camera in to just short of it; top_down, side_scroller and pull_in off never move" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    // Every line meets a wall 4.7 m from where it starts.
    fixture.character.wall_at = 4.7;
    const player = try fixture.spawnAt("Player", math.vec3(0, 0, 0));
    const chase = try watcher(&fixture, math.vec3(0, 0, 10), player, .third_person, 20);
    const free = try watcher(&fixture, math.vec3(10, 0, 0), player, .free, 20);
    const above = try watcher(&fixture, math.vec3(0, 10, 0), player, .top_down, 20);
    const side = try watcher(&fixture, math.vec3(0, 0, -10), player, .side_scroller, 20);
    const off = try watcher(&fixture, math.vec3(-10, 0, 0), player, .free, 20);
    fixture.world.getComponentMut(off, FollowCamera).?.pull_in = false;
    fixture.runSeconds(1.0);

    // The ray leaves 0.3 m out and meets the wall 4.7 m on: 5 m from the
    // player, and the camera stops its own 0.3 m short of it.
    const pulled: f32 = 0.3 + 4.7 - 0.3;
    try std.testing.expectApproxEqAbs(pulled, distance(&fixture, chase, player), 1e-3);
    try std.testing.expectApproxEqAbs(pulled, distance(&fixture, free, player), 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 10), distance(&fixture, above, player), 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 10), distance(&fixture, side, player), 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 10), distance(&fixture, off, player), 1e-3);
}

test "the camera's own line passes through the camera, the target and everything the target carries" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const player = try fixture.spawnAt("Player", math.vec3(0, 0, 0));
    const lantern = try fixture.spawnAt("Lantern", math.vec3(0, 1, 0));
    try fixture.world.setParent(lantern, player);
    const flame = try fixture.spawnAt("Flame", math.vec3(0, 1.2, 0));
    try fixture.world.setParent(flame, lantern);
    const chase = try watcher(&fixture, math.vec3(0, 3, 6), player, .third_person, 20);
    fixture.run(1);

    try expect(fixture.character.casts > 0);
    const ignored = fixture.character.ignored[0..fixture.character.ignored_len];
    for ([_]support.Entity{ chase, player, lantern, flame }) |entity| {
        try expect(std.mem.indexOfScalar(support.Entity, ignored, entity) != null);
    }
}

test "the pull-in fields are the game's, not draw-only, and on by default" {
    const defaults = FollowCamera{};
    try expect(defaults.pull_in);
    try expect(defaults.pull_in_radius > 0);
    try expect(!follow_camera_mod.meta.field("pull_in").?.presentation);
    try expect(!follow_camera_mod.meta.field("pull_in_radius").?.presentation);
    try expect(follow_camera_mod.meta.field("pulled") == null);
    try expect(follow_camera_mod.meta.field("pull_limit") == null);
}

test "the descriptors cover the authored fields and none of the runtime ones" {
    try expectEqual(@as(usize, 16), follow_camera_mod.fields.len);
    for (follow_camera_mod.fields) |field| try expect(field.tooltip.len > 0);
    try expect(follow_camera_mod.meta.field("live_offset") == null);
    try expect(follow_camera_mod.meta.field("captured") == null);
}

test "the fade fields are draw-only: the digest skips them, the follow fields it reads" {
    for (follow_camera_mod.fields) |field| {
        const drawn = std.mem.startsWith(u8, field.name, "fade_");
        try expectEqual(drawn, field.presentation);
    }
    // On by default: the craft default, not the programmer-art one.
    const defaults = FollowCamera{};
    try expect(defaults.fade_occluders);
    try expect(defaults.fade_radius > 0 and defaults.fade_near > 0);
    try expect(defaults.fade_opacity > 0 and defaults.fade_opacity < 1);
}
