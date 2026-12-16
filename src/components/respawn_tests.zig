//! Tests for `Respawn`: the delay, the refill, the fallback to where the scene
//! put it, and running out of lives.
const std = @import("std");
const respawn_mod = @import("respawn.zig");
const support = @import("behaviour_test_support.zig");
const components = @import("mod.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;

const Respawn = respawn_mod.Respawn;
const Health = components.Health;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A player that dies the moment it walks into the spike at `spike_at`.
fn dyingPlayer(fixture: *support.Fixture, at: math.Vec, spike_at: math.Vec) !support.Entity {
    const player = try fixture.spawnTagged("Player", "player", at);
    try fixture.world.setComponent(player, Health, .{ .max = 10, .current = 10, .invulnerable = 0 });
    const spike = try fixture.spawnAt("Spike", spike_at);
    try fixture.world.setComponent(spike, components.Hitbox, .{ .size = math.vec3(0.5, 0.5, 0.5) });
    var hurt = components.Damage{ .amount = 50, .cooldown = 0.5 };
    @memcpy(hurt.tag_filter[0..6], "player");
    hurt.tag_filter_len = 6;
    try fixture.world.setComponent(spike, components.Damage, hurt);
    return player;
}

test "death waits the delay, then puts it back and fills the bar" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const player = try dyingPlayer(&fixture, math.vec3(-5, 0, 0), math.vec3(0, 0, 0));
    try fixture.world.setComponent(player, Respawn, .{ .delay = 0.5, .reset_health = true });
    fixture.run(1);
    // Now walk into the spike.
    fixture.world.getComponentMut(player, Transform).?.position = math.vec3(0, 0, 0);

    fixture.runSeconds(0.2);
    try expect(fixture.world.isAlive(player));
    try expectEqual(@as(f32, 0), fixture.world.getComponent(player, Health).?.current);
    // Still dead, still waiting.
    try expect(fixture.world.getComponent(player, Respawn).?.pending);

    fixture.runSeconds(0.5);
    try expectEqual(@as(f32, 10), fixture.world.getComponent(player, Health).?.current);
    // Back where the scene put it, because no checkpoint was passed.
    try expectEqual(@as(f32, -5), fixture.positionOf(player)[0]);
    try expect(fixture.recorder.sawTopic("respawn"));
}

test "a checkpoint's point wins over where the scene put it" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const player = try dyingPlayer(&fixture, math.vec3(-5, 0, 0), math.vec3(0, 0, 0));
    try fixture.world.setComponent(player, Respawn, .{
        .delay = 0.1,
        .point = math.vec3(3, 0, 0),
        .has_point = true,
    });
    fixture.run(1);
    fixture.world.getComponentMut(player, Transform).?.position = math.vec3(0, 0, 0);

    fixture.runSeconds(0.4);
    try expectEqual(@as(f32, 3), fixture.positionOf(player)[0]);
}

test "lives run out, and then it stays dead" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const player = try dyingPlayer(&fixture, math.vec3(0, 0, 0), math.vec3(0, 0, 0));
    try fixture.world.setComponent(player, Respawn, .{ .delay = 0.05, .lives = 2 });

    fixture.runSeconds(3.0);
    const respawn = fixture.world.getComponent(player, Respawn).?;
    try expectEqual(@as(u32, 2), respawn.used);
    try expect(fixture.world.getComponent(player, Health).?.dead);
}

test "the death after the last life says out_of_lives, once" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const player = try dyingPlayer(&fixture, math.vec3(0, 0, 0), math.vec3(0, 0, 0));
    try fixture.world.setComponent(player, Respawn, .{ .delay = 0.05, .lives = 2 });

    fixture.runSeconds(3.0);
    var announced: usize = 0;
    var revived: usize = 0;
    for (fixture.recorder.seen.items) |event| {
        if (event.source != player) continue;
        if (std.mem.eql(u8, event.topic(), respawn_mod.out_of_lives_event)) announced += 1;
        if (std.mem.eql(u8, event.topic(), respawn_mod.event_name)) revived += 1;
    }
    // Back twice, then the third death is the last: one announcement, however
    // long it stays dead.
    try expectEqual(@as(usize, 2), revived);
    try expectEqual(@as(usize, 1), announced);
}

test "lives of 0 come back for ever and never run out" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const player = try dyingPlayer(&fixture, math.vec3(0, 0, 0), math.vec3(0, 0, 0));
    try fixture.world.setComponent(player, Respawn, .{ .delay = 0.05 });
    fixture.runSeconds(3.0);
    try expect(!fixture.recorder.sawTopic(respawn_mod.out_of_lives_event));
}

test "the descriptors cover the authored fields and none of the runtime ones" {
    try expectEqual(@as(usize, 5), respawn_mod.fields.len);
    for (respawn_mod.fields) |field| try expect(field.tooltip.len > 0);
    try expect(respawn_mod.meta.field("home") == null);
    try expect(respawn_mod.meta.field("pending") == null);
    // `point` IS authored: a designer sets it, and a save file keeps it.
    try expect(respawn_mod.meta.field("point") != null);
}
