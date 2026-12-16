//! `Shooter`'s own behaviour is exercised alongside `Projectile` (they are one
//! feature and one test file); this keeps the module's `test` block honest and
//! pins the muzzle, which is the part that is easy to get backwards.
const std = @import("std");
const shooter_mod = @import("shooter.zig");
const support = @import("behaviour_test_support.zig");
const components = @import("mod.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "the bullet starts at the muzzle, in the shooter's own local space" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const template = try fixture.spawnAt("Bullet", math.vec3(0, 0, -50));
    try fixture.world.setComponent(template, components.Projectile, .{ .speed = 0, .lifetime = 10 });

    const turret = try fixture.spawnAt("Turret", math.vec3(3, 1, 0));
    // Turned a quarter turn about Y: local +X now points along world −Z.
    fixture.world.getComponentMut(turret, Transform).?.rotation =
        math.quatFromAxisAngle(math.vec3_up, std.math.pi / 2.0);
    try fixture.world.setComponent(turret, components.Shooter, .{
        .projectile = template,
        .rate = 1,
        .muzzle = math.vec3(2, 0, 0),
        .auto = true,
    });

    fixture.run(1);
    var found: ?support.Entity = null;
    var iter = fixture.world.entityIterator();
    while (iter.next()) |entity| {
        if (entity == template) continue;
        if (fixture.world.getComponent(entity, components.Projectile) != null) found = entity;
    }
    const bullet = found orelse return error.NothingFired;
    const position = fixture.positionOf(bullet);
    try expect(@abs(position[0] - 3) < 0.01);
    try expect(@abs(position[1] - 1) < 0.01);
    try expect(@abs(position[2] + 2) < 0.01);
}

test "a disabled shooter fires nothing" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const template = try fixture.spawnAt("Bullet", math.vec3(0, 0, -50));
    try fixture.world.setComponent(template, components.Projectile, .{ .speed = 0, .lifetime = 10 });
    const turret = try fixture.spawnAt("Turret", math.vec3(0, 0, 0));
    try fixture.world.setComponent(turret, components.Shooter, .{
        .projectile = template,
        .rate = 10,
        .auto = true,
        .enabled = false,
    });

    fixture.runSeconds(1.0);
    try expectEqual(@as(usize, 0), fixture.recorder.count(.fire));
}

test "the action name is a field, not a key" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const template = try fixture.spawnAt("Bullet", math.vec3(0, 0, -50));
    try fixture.world.setComponent(template, components.Projectile, .{ .speed = 0, .lifetime = 10 });
    const player = try fixture.spawnAt("Player", math.vec3(0, 0, 0));
    var shooter = components.Shooter{ .projectile = template, .rate = 10 };
    @memcpy(shooter.action[0..8], "interact");
    shooter.action_len = 8;
    try fixture.world.setComponent(player, components.Shooter, shooter);

    fixture.actions.press("fire");
    fixture.runSeconds(0.5);
    try expectEqual(@as(usize, 0), fixture.recorder.count(.fire));
    fixture.actions.release();
    fixture.actions.press("interact");
    fixture.runSeconds(0.5);
    try expect(fixture.recorder.count(.fire) > 0);
    try expectEqual(@as(usize, 6), shooter_mod.fields.len);
}
