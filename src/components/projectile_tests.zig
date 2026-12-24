//! Tests for `Projectile` and `Shooter`: flight, the hit, the arc, the rate,
//! and never shooting yourself.
const std = @import("std");
const projectile_mod = @import("projectile.zig");
const support = @import("behaviour_test_support.zig");
const components = @import("mod.zig");
const math = @import("../math/vec.zig");

const Projectile = projectile_mod.Projectile;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

fn bulletAt(fixture: *support.Fixture, at: math.Vec, tag: []const u8) !support.Entity {
    const entity = try fixture.spawnAt("Bullet", at);
    var bullet = Projectile{ .speed = 10, .direction = math.vec3_right, .lifetime = 5, .damage = 25 };
    @memcpy(bullet.hit_tag[0..tag.len], tag);
    bullet.hit_tag_len = @intCast(tag.len);
    try fixture.world.setComponent(entity, Projectile, bullet);
    return entity;
}

test "a projectile flies along its direction at its speed" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const bullet = try bulletAt(&fixture, math.vec3(0, 1, 0), "enemy");

    fixture.runSeconds(0.5);
    const x = fixture.positionOf(bullet)[0];
    try expect(x > 4.8 and x < 5.2);
    try expectEqual(@as(f32, 1), fixture.positionOf(bullet)[1]);
}

test "it hurts what it reaches, emits hit on both sides, and is spent" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const target = try fixture.spawnTagged("Enemy", "enemy", math.vec3(2, 1, 0));
    try fixture.world.setComponent(target, components.Health, .{ .max = 100, .current = 100, .invulnerable = 0 });
    const bullet = try bulletAt(&fixture, math.vec3(0, 1, 0), "enemy");

    fixture.runSeconds(0.5);
    try expectEqual(@as(f32, 75), fixture.world.getComponent(target, components.Health).?.current);
    try expect(!fixture.world.isAlive(bullet));
    // One `hit` about the victim, one about the bullet.
    try expectEqual(@as(usize, 2), fixture.recorder.count(.hit));
}

test "it never hits its owner, and it dies of old age" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const owner = try fixture.spawnTagged("Player", "player", math.vec3(0, 1, 0));
    try fixture.world.setComponent(owner, components.Health, .{ .max = 100, .current = 100, .invulnerable = 0 });
    const bullet = try bulletAt(&fixture, math.vec3(0, 1, 0), "player");
    fixture.world.getComponentMut(bullet, Projectile).?.speed = 0;
    fixture.world.getComponentMut(bullet, Projectile).?.lifetime = 0.5;
    projectile_mod.launch(&fixture.world, bullet, owner);

    fixture.runSeconds(0.3);
    try expectEqual(@as(f32, 100), fixture.world.getComponent(owner, components.Health).?.current);
    try expect(fixture.world.isAlive(bullet));
    fixture.runSeconds(0.4);
    try expect(!fixture.world.isAlive(bullet));
}

test "gravity bends the line into an arc" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const grenade = try bulletAt(&fixture, math.vec3(0, 10, 0), "nobody");
    fixture.world.getComponentMut(grenade, Projectile).?.gravity = true;

    fixture.runSeconds(1.0);
    try expect(fixture.positionOf(grenade)[1] < 6);
    try expect(fixture.positionOf(grenade)[0] > 9);
}

test "a Shooter fires on the action at its rate, and never faster" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const bullet = try bulletAt(&fixture, math.vec3(0, 0, -50), "enemy");
    const player = try fixture.spawnAt("Player", math.vec3(0, 1, 0));
    try fixture.world.setComponent(player, components.Shooter, .{
        .projectile = bullet,
        .rate = 4,
        .muzzle = math.vec3(1, 0, 0),
    });

    // Nothing held: nothing fired.
    fixture.runSeconds(0.5);
    try expectEqual(@as(usize, 0), fixture.recorder.count(.fire));

    fixture.actions.press("fire");
    fixture.runSeconds(1.0);
    // Four a second, give or take the frame the first one lands on.
    const shots = fixture.recorder.count(.fire);
    try expect(shots >= 4 and shots <= 5);
}

test "an auto Shooter needs no input, and one without a projectile fires nothing" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const bullet = try bulletAt(&fixture, math.vec3(0, 0, -50), "enemy");
    const turret = try fixture.spawnAt("Turret", math.vec3(0, 1, 0));
    try fixture.world.setComponent(turret, components.Shooter, .{
        .projectile = bullet,
        .rate = 2,
        .auto = true,
    });
    const dud = try fixture.spawnAt("Dud", math.vec3(0, 1, 0));
    try fixture.world.setComponent(dud, components.Shooter, .{ .rate = 20, .auto = true });

    fixture.runSeconds(1.1);
    const shots = fixture.recorder.count(.fire);
    try expect(shots >= 2 and shots <= 3);
    for (fixture.recorder.seen.items) |event| {
        if (event.kind == .fire) try expectEqual(turret, event.source);
    }
}

test "the descriptors cover the authored fields and none of the runtime ones" {
    try expectEqual(@as(usize, 8), projectile_mod.fields.len);
    for (projectile_mod.fields) |field| try expect(field.tooltip.len > 0);
    try expect(projectile_mod.meta.field("velocity") == null);
    try expect(projectile_mod.meta.field("owner") == null);
    for (components.shooter_mod.fields) |field| try expect(field.tooltip.len > 0);
    try expect(components.shooter_mod.meta.field("cooldown") == null);
}

test "a pictured bullet lands where a real one would, plays its hit and hurts nobody" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const target = try fixture.spawnTagged("Enemy", "enemy", math.vec3(2, 1, 0));
    try fixture.world.setComponent(target, components.Health, .{ .max = 100, .current = 100, .invulnerable = 0 });
    _ = try fixture.spawnTagged("Score", "score", math.vec3(0, 50, 0));
    const bullet = try bulletAt(&fixture, math.vec3(0, 1, 0), "enemy");
    const flying = fixture.world.getComponentMut(bullet, Projectile).?;
    flying.pictured = true;
    flying.reactions[0] = .{ .on = .hit, .do = .play_sound };
    flying.reactions[0].target_len = 7;
    @memcpy(flying.reactions[0].target[0..7], "hit.wav");
    flying.reactions[1] = .{ .on = .hit, .do = .destroy };
    flying.reactions[1].target_len = 5;
    @memcpy(flying.reactions[1].target[0..5], "Score");
    flying.reaction_count = 2;

    fixture.runSeconds(0.5);
    try expect(!fixture.world.isAlive(bullet));
    try expectEqual(@as(f32, 100), fixture.world.getComponent(target, components.Health).?.current);
    try expectEqual(@as(usize, 1), fixture.sounds);
    // What the host decides is not done here.
    try expect(components.reactions.findByName(&fixture.world, "Score") != null);
    try expectEqual(@as(usize, 0), fixture.recorder.count(.hit));
}
