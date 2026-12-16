//! Tests for `Hitbox` + `Damage`: who gets hurt, how often, and what a hit
//! costs when nothing matches.
const std = @import("std");
const hitbox_mod = @import("hitbox.zig");
const support = @import("behaviour_test_support.zig");
const components = @import("mod.zig");
const math = @import("../math/vec.zig");

const Hitbox = hitbox_mod.Hitbox;
const Damage = components.Damage;
const Health = components.Health;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A spike at `at` that hurts things tagged `tag`.
fn spike(fixture: *support.Fixture, at: math.Vec, tag: []const u8, amount: f32, cooldown: f32) !support.Entity {
    const entity = try fixture.spawnAt("Spike", at);
    try fixture.world.setComponent(entity, Hitbox, .{ .size = math.vec3(1, 1, 1) });
    var hurt = Damage{ .amount = amount, .cooldown = cooldown };
    @memcpy(hurt.tag_filter[0..tag.len], tag);
    hurt.tag_filter_len = @intCast(tag.len);
    try fixture.world.setComponent(entity, Damage, hurt);
    return entity;
}

test "a hitbox hurts what stands in it, once per cooldown" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const player = try fixture.spawnTagged("Player", "player", math.vec3(0, 0, 0));
    try fixture.world.setComponent(player, Health, .{ .max = 100, .current = 100, .invulnerable = 0 });
    _ = try spike(&fixture, math.vec3(0, 0, 0), "player", 10, 0.5);

    // Half a second standing in it is one hit, not thirty.
    fixture.runSeconds(0.4);
    try expectEqual(@as(f32, 90), fixture.world.getComponent(player, Health).?.current);
    fixture.runSeconds(0.4);
    try expectEqual(@as(f32, 80), fixture.world.getComponent(player, Health).?.current);
    // Both halves of the hit are on the bus: the victim's and the spike's.
    try expect(fixture.recorder.count(.hit) >= 4);
}

test "the tag filter is the whole of who may be hurt" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const bystander = try fixture.spawnTagged("Crate", "prop", math.vec3(0, 0, 0));
    try fixture.world.setComponent(bystander, Health, .{ .max = 50, .current = 50, .invulnerable = 0 });
    _ = try spike(&fixture, math.vec3(0, 0, 0), "player", 10, 0.1);

    fixture.runSeconds(1.0);
    try expectEqual(@as(f32, 50), fixture.world.getComponent(bystander, Health).?.current);
    try expectEqual(@as(usize, 0), fixture.recorder.count(.hit));
}

test "standing outside the box, or with the hitbox off, costs nothing" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const far = try fixture.spawnTagged("Far", "player", math.vec3(5, 0, 0));
    try fixture.world.setComponent(far, Health, .{ .max = 50, .current = 50, .invulnerable = 0 });
    const spike_entity = try spike(&fixture, math.vec3(0, 0, 0), "player", 10, 0.1);
    fixture.runSeconds(0.5);
    try expectEqual(@as(f32, 50), fixture.world.getComponent(far, Health).?.current);

    // Now bring it into reach, but with the hitbox switched off.
    fixture.world.getComponentMut(spike_entity, Hitbox).?.enabled = false;
    fixture.world.getComponentMut(far, components.Transform).?.position = math.vec3(0, 0, 0);
    fixture.runSeconds(0.5);
    try expectEqual(@as(f32, 50), fixture.world.getComponent(far, Health).?.current);

    // ...and on again, so the test proves the switch and not the geometry.
    fixture.world.getComponentMut(spike_entity, Hitbox).?.enabled = true;
    fixture.runSeconds(0.1);
    try expect(fixture.world.getComponent(far, Health).?.current < 50);
}

test "from_collider takes the box from the Collider instead of Size" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const player = try fixture.spawnTagged("Player", "player", math.vec3(2.5, 0, 0));
    try fixture.world.setComponent(player, Health, .{ .max = 50, .current = 50, .invulnerable = 0 });
    const wide = try spike(&fixture, math.vec3(0, 0, 0), "player", 10, 0.1);
    // The 1 m box does not reach; a 3 m collider does.
    fixture.runSeconds(0.2);
    try expectEqual(@as(f32, 50), fixture.world.getComponent(player, Health).?.current);

    try fixture.world.setComponent(wide, components.Collider, .{ .shape = .box, .size = math.vec3(3, 1, 1) });
    fixture.world.getComponentMut(wide, Hitbox).?.from_collider = true;
    fixture.runSeconds(0.2);
    try expect(fixture.world.getComponent(player, Health).?.current < 50);
}

test "knockback pushes the victim away, and destroy_on_hit spends the attacker" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const player = try fixture.spawnTagged("Player", "player", math.vec3(0.5, 0, 0));
    try fixture.world.setComponent(player, Health, .{ .max = 50, .current = 50, .invulnerable = 0 });
    const mine = try spike(&fixture, math.vec3(0, 0, 0), "player", 10, 0.5);
    fixture.world.getComponentMut(mine, Damage).?.knockback = 6;
    fixture.world.getComponentMut(mine, Damage).?.destroy_on_hit = true;

    fixture.run(1);
    try expect(fixture.positionOf(player)[0] > 0.5);
    try expect(!fixture.world.isAlive(mine));
}

test "the descriptors cover the authored fields and none of the runtime ones" {
    try expectEqual(@as(usize, 4), hitbox_mod.fields.len);
    for (hitbox_mod.fields) |field| try expect(field.tooltip.len > 0);
    try expect(hitbox_mod.meta.field("recent") == null);
    for (components.damage_mod.fields) |field| try expect(field.tooltip.len > 0);
}
