//! Tests for `Switch`: the three ways to work it, the toggle rule and the link.
const std = @import("std");
const switch_mod = @import("switch_component.zig");
const support = @import("behaviour_test_support.zig");
const components = @import("mod.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;

const Switch = switch_mod.Switch;
const Door = components.Door;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

fn lever(fixture: *support.Fixture, trigger: switch_mod.Trigger, link: []const u8) !support.Entity {
    const entity = try fixture.spawnAt("Lever", math.vec3(0, 0, 0));
    var value = Switch{ .trigger = trigger, .size = math.vec3(1, 1, 1) };
    @memcpy(value.link[0..link.len], link);
    value.link_len = @intCast(link.len);
    try fixture.world.setComponent(entity, Switch, value);
    return entity;
}

fn gate(fixture: *support.Fixture, link: []const u8) !support.Entity {
    const entity = try fixture.spawnAt("Gate", math.vec3(5, 0, 0));
    var value = Door{ .move = math.vec3(0, 3, 0), .speed = 10 };
    @memcpy(value.link[0..link.len], link);
    value.link_len = @intCast(link.len);
    try fixture.world.setComponent(entity, Door, value);
    return entity;
}

test "a pressure plate opens the door when the player stands on it" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const plate = try lever(&fixture, .enter, "north");
    const door = try gate(&fixture, "north");
    const player = try fixture.spawnTagged("Player", "player", math.vec3(-5, 0, 0));

    fixture.run(2);
    try expect(!fixture.world.getComponent(door, Door).?.open);

    fixture.world.getComponentMut(player, Transform).?.position = math.vec3(0, 0, 0);
    fixture.run(2);
    try expect(fixture.world.getComponent(plate, Switch).?.state);
    try expect(fixture.world.getComponent(door, Door).?.open);
    try expectEqual(@as(usize, 1), fixture.recorder.count(.enter));
}

test "momentary lets go when you step off; a latching one does not" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const plate = try lever(&fixture, .enter, "north");
    fixture.world.getComponentMut(plate, Switch).?.momentary = true;
    fixture.world.getComponentMut(plate, Switch).?.toggle = false;
    const door = try gate(&fixture, "north");
    const player = try fixture.spawnTagged("Player", "player", math.vec3(0, 0, 0));

    fixture.run(2);
    try expect(fixture.world.getComponent(door, Door).?.open);
    fixture.world.getComponentMut(player, Transform).?.position = math.vec3(-9, 0, 0);
    fixture.run(2);
    try expect(!fixture.world.getComponent(door, Door).?.open);
}

test "a lever needs the interact action, and only on the press" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const handle = try lever(&fixture, .interact, "north");
    fixture.world.getComponentMut(handle, Switch).?.toggle = true;
    _ = try fixture.spawnTagged("Player", "player", math.vec3(0, 0, 0));

    fixture.run(4);
    try expect(!fixture.world.getComponent(handle, Switch).?.state);

    fixture.actions.press("interact");
    fixture.run(8);
    // Holding it flips the lever once, not eight times.
    try expect(fixture.world.getComponent(handle, Switch).?.state);
    try expectEqual(@as(usize, 1), fixture.recorder.count(.enter));

    fixture.actions.release();
    fixture.run(2);
    fixture.actions.press("interact");
    fixture.run(2);
    try expect(!fixture.world.getComponent(handle, Switch).?.state);
}

test "a target is worked by being shot" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const target = try lever(&fixture, .hit, "north");
    try fixture.world.setComponent(target, components.Health, .{ .max = 100, .current = 100, .invulnerable = 0 });
    fixture.world.getComponentMut(target, Switch).?.toggle = false;
    const door = try gate(&fixture, "north");

    const bullet = try fixture.spawnAt("Bullet", math.vec3(-2, 0, 0));
    try fixture.world.setComponent(bullet, components.Projectile, .{
        .speed = 20,
        .direction = math.vec3_right,
        .damage = 5,
        .lifetime = 2,
    });

    fixture.runSeconds(0.4);
    try expect(fixture.world.getComponent(target, Switch).?.state);
    try expect(fixture.world.getComponent(door, Door).?.open);
}

test "the descriptors cover the authored fields and none of the runtime ones" {
    try expectEqual(@as(usize, 10), switch_mod.fields.len);
    for (switch_mod.fields) |field| try expect(field.tooltip.len > 0);
    try expect(switch_mod.meta.field("inside") == null);
    try expect(switch_mod.meta.field("action_held") == null);
}
