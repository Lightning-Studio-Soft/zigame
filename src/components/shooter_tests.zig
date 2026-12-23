//! `Shooter`'s own behaviour is exercised alongside `Projectile` (they are one
//! feature and one test file); this keeps the module's `test` block honest and
//! pins the muzzle, which is the part that is easy to get backwards.
const std = @import("std");
const shooter_mod = @import("shooter.zig");
const support = @import("behaviour_test_support.zig");
const components = @import("mod.zig");
const reactions = @import("reactions.zig");
const math = @import("../math/vec.zig");
const steady_memory = @import("../util/steady_memory.zig");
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
    try expectEqual(@as(usize, 7), shooter_mod.fields.len);
}

/// A client's match whose every action brings back a hundred guns it has put
/// away, and puts them away again.
const Arsenal = struct {
    world: *@import("../ecs/world.zig").World,
    asked: [4]support.Entity = undefined,
    count: usize = 0,
    /// Whether that moved the list of guns.
    moved: bool = false,

    fn hook(self: *Arsenal) reactions.Context.Actions {
        return .{ .ctx = self, .decides = false, .shows = shows, .asks = asks, .start = start, .is_to_do = isToDo, .did = did, .lands = lands };
    }

    fn start(ctx: *anyopaque, _: []const u8, gun: support.Entity, _: support.Entity, _: []const u8) void {
        const self: *Arsenal = @ptrCast(@alignCast(ctx));
        if (self.count == self.asked.len) return;
        self.asked[self.count] = gun;
        self.count += 1;
        const before = self.world.entitiesWith(components.Shooter).ptr;
        var kept: [100]support.Entity = undefined;
        for (&kept) |*one| {
            one.* = self.world.createEntity() catch return;
            self.world.setComponent(one.*, components.Shooter, .{ .auto = true }) catch return;
        }
        if (self.world.entitiesWith(components.Shooter).ptr != before) self.moved = true;
        for (kept) |one| self.world.destroyEntity(one);
    }

    fn shows(_: *anyopaque, _: support.Entity, _: []const u8) bool {
        return false;
    }
    fn asks(_: *anyopaque, _: support.Entity) bool {
        return true;
    }
    fn isToDo(_: *anyopaque, _: reactions.Context.Actions.What, _: support.Entity, _: support.Entity) bool {
        return true;
    }
    fn did(_: *anyopaque, _: reactions.Context.Actions.What, _: support.Entity, _: support.Entity, _: ?support.Entity) void {}
    fn lands(_: *anyopaque, _: support.Entity) bool {
        return false;
    }
};

test "every gun that is to fire in a tick is asked for, though a shot brings others back for a moment and moves their list" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    fixture.world.deinit();
    // Memory that never grows where it is: whether a list moves would be
    // chance, and one that did not would hide a tick that reads the old one.
    fixture.world = .init(steady_memory.allocator);
    const guns = [2]support.Entity{ try fixture.spawnAt("Left", math.vec3(-1, 0, 0)), try fixture.spawnAt("Right", math.vec3(1, 0, 0)) };
    for (guns) |gun| try fixture.world.setComponent(gun, components.Shooter, .{ .rate = 1, .auto = true });
    var arsenal = Arsenal{ .world = &fixture.world };
    var ctx = fixture.context();
    ctx.actions = arsenal.hook();
    shooter_mod.tick(&ctx, support.dt);
    try std.testing.expect(arsenal.moved);
    try std.testing.expectEqualSlices(support.Entity, &guns, arsenal.asked[0..arsenal.count]);
    // Once a second each, though the match shows no shot of theirs here.
    for (0..2) |_| shooter_mod.tick(&ctx, support.dt);
    try std.testing.expectEqualSlices(support.Entity, &guns, arsenal.asked[0..arsenal.count]);
}

/// A prefab file's stand-in: a bullet of half a second, made in the world.
fn makeBullet(ctx: *anyopaque, path: []const u8) ?support.Entity {
    const fixture: *support.Fixture = @ptrCast(@alignCast(ctx));
    if (!std.mem.eql(u8, path, "prefabs/bullet.json")) return null;
    const bullet = fixture.spawnAt("Bullet", math.vec3(0, 0, 0)) catch return null;
    fixture.world.setComponent(bullet, components.Projectile, .{ .speed = 1, .lifetime = 0.5 }) catch return null;
    return bullet;
}

test "a gun that fires a prefab file goes on firing; one that copies a bullet of the scene stops when that is gone" {
    const path = "prefabs/bullet.json";
    var shots: [2]usize = undefined;
    for (&shots, [_]bool{ false, true }) |*fired, from_file| {
        var fixture = try support.Fixture.init();
        defer fixture.deinit();
        const template = try fixture.spawnAt("Template", math.vec3(0, 0, -50));
        try fixture.world.setComponent(template, components.Projectile, .{ .speed = 1, .lifetime = 0.5 });
        const gun = try fixture.spawnAt("Gun", math.vec3(5, 0, 0));
        var shooter = components.Shooter{ .projectile = template, .rate = 10, .auto = true };
        if (from_file) {
            @memcpy(shooter.prefab_path[0..path.len], path);
            shooter.prefab_path_len = path.len;
        }
        try fixture.world.setComponent(gun, components.Shooter, shooter);
        for (0..180) |_| {
            var ctx = fixture.context();
            ctx.spawn_prefab = .{ .ctx = &fixture, .call = makeBullet };
            @import("behaviours.zig").tick(&ctx, support.dt);
        }
        fired.* = fixture.recorder.countAbout(.fire, gun);
        // Each is the gun's own: it starts at the muzzle and never hits the gun.
        for (fixture.world.entitiesWith(components.Projectile)) |bullet| {
            try expectEqual(gun, fixture.world.getComponent(bullet, components.Projectile).?.owner);
            try expect(@abs(fixture.positionOf(bullet)[0] - 5) < 0.01);
        }
    }
    // A tenth of a second is seven ticks here: 180 of them are 26 shots.
    try expect(shots[0] <= 6);
    try expectEqual(@as(usize, 26), shots[1]);
}
