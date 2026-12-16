//! Tests for `Checkpoint` and `Respawn`: the point moves as you pass flags, and
//! death puts you back at the last one.
const std = @import("std");
const checkpoint_mod = @import("checkpoint.zig");
const support = @import("behaviour_test_support.zig");
const components = @import("mod.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "walking into a checkpoint sets the respawn point, and emits enter" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const player = try fixture.spawnTagged("Player", "player", math.vec3(-5, 0, 0));
    try fixture.world.setComponent(player, components.Respawn, .{ .delay = 1 });
    const flag = try fixture.spawnAt("Flag", math.vec3(0, 0, 0));
    try fixture.world.setComponent(flag, components.Checkpoint, .{ .size = math.vec3(1, 1, 1) });

    fixture.run(1);
    try expect(!fixture.world.getComponent(player, components.Respawn).?.has_point);

    fixture.world.getComponentMut(player, Transform).?.position = math.vec3(0, 0, 0);
    fixture.run(1);
    const respawn = fixture.world.getComponent(player, components.Respawn).?;
    try expect(respawn.has_point);
    try expectEqual(@as(f32, 0), respawn.point[0]);
    try expectEqual(@as(usize, 1), fixture.recorder.count(.enter));

    // Standing still does not fire it again.
    fixture.run(10);
    try expectEqual(@as(usize, 1), fixture.recorder.count(.enter));
}

test "the second flag replaces the first, and the respawn offset is honoured" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const player = try fixture.spawnTagged("Player", "player", math.vec3(0, 0, 0));
    try fixture.world.setComponent(player, components.Respawn, .{ .delay = 1 });
    const first = try fixture.spawnAt("Flag1", math.vec3(0, 0, 0));
    try fixture.world.setComponent(first, components.Checkpoint, .{ .size = math.vec3(1, 1, 1) });
    const second = try fixture.spawnAt("Flag2", math.vec3(10, 0, 0));
    try fixture.world.setComponent(second, components.Checkpoint, .{
        .size = math.vec3(1, 1, 1),
        .respawn_offset = math.vec3(0, 2, 0),
    });

    fixture.run(1);
    try expectEqual(@as(f32, 0), fixture.world.getComponent(player, components.Respawn).?.point[0]);
    fixture.world.getComponentMut(player, Transform).?.position = math.vec3(10, 0, 0);
    fixture.run(1);
    const point = fixture.world.getComponent(player, components.Respawn).?.point;
    try expectEqual(@as(f32, 10), point[0]);
    try expectEqual(@as(f32, 2), point[1]);
}

test "the tag filter decides who may claim it" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const enemy = try fixture.spawnTagged("Enemy", "enemy", math.vec3(0, 0, 0));
    try fixture.world.setComponent(enemy, components.Respawn, .{ .delay = 1 });
    const flag = try fixture.spawnAt("Flag", math.vec3(0, 0, 0));
    try fixture.world.setComponent(flag, components.Checkpoint, .{ .size = math.vec3(1, 1, 1) });

    fixture.run(2);
    try expect(!fixture.world.getComponent(enemy, components.Respawn).?.has_point);
    try expectEqual(@as(usize, 0), fixture.recorder.count(.enter));
}

test "the descriptors cover the authored fields and none of the runtime ones" {
    try expectEqual(@as(usize, 5), checkpoint_mod.fields.len);
    for (checkpoint_mod.fields) |field| try expect(field.tooltip.len > 0);
    try expect(checkpoint_mod.meta.field("inside") == null);
}
