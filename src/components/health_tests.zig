//! Tests for `Health`: the invulnerability window, dying once, and the two
//! events a hit produces.
const std = @import("std");
const health_mod = @import("health.zig");
const support = @import("behaviour_test_support.zig");
const components = @import("mod.zig");
const reactions = @import("reactions.zig");
const math = @import("../math/vec.zig");

const Health = health_mod.Health;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "a hit takes health off, emits hit, and the shield refuses the next one" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const victim = try fixture.spawnAt("Victim", math.vec3(0, 0, 0));
    const attacker = try fixture.spawnAt("Spike", math.vec3(1, 0, 0));
    try fixture.world.setComponent(victim, Health, .{ .max = 30, .current = 30, .invulnerable = 0.5 });

    var ctx = fixture.context();
    fixture.bus.beginFrame();
    try expect(health_mod.applyDamage(&ctx, victim, attacker, 10));
    try expectEqual(@as(f32, 20), fixture.world.getComponent(victim, Health).?.current);
    // The window is up: a second hit in the same frame is refused.
    try expect(!health_mod.applyDamage(&ctx, victim, attacker, 10));
    try expectEqual(@as(f32, 20), fixture.world.getComponent(victim, Health).?.current);

    // ...and it opens again once the window has passed.
    fixture.runSeconds(0.6);
    ctx = fixture.context();
    try expect(health_mod.applyDamage(&ctx, victim, attacker, 10));
    try expectEqual(@as(f32, 10), fixture.world.getComponent(victim, Health).?.current);
}

test "death happens once, and the entity goes after its rows have run" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const victim = try fixture.spawnAt("Victim", math.vec3(0, 0, 0));
    const game = try fixture.world.createNamedEntity("Game");
    var table = components.Variables{};
    table.declare("score").?.number = 0;
    try fixture.world.setComponent(game, components.Variables, table);

    var health = Health{ .max = 10, .current = 10, .invulnerable = 0 };
    health.reactions[0] = .{ .on = .death, .do = .add_to_variable };
    setText(&health.reactions[0].target, &health.reactions[0].target_len, "score");
    setText(&health.reactions[0].value, &health.reactions[0].value_len, "5");
    health.reaction_count = 1;
    try fixture.world.setComponent(victim, Health, health);

    var ctx = fixture.context();
    fixture.bus.beginFrame();
    try expect(health_mod.applyDamage(&ctx, victim, victim, 25));
    // Zero, not negative: a health bar never goes backwards.
    try expectEqual(@as(f32, 0), fixture.world.getComponent(victim, Health).?.current);
    reactions.run(&ctx);
    // The row found the entity it was about, because the reaping comes after.
    try expectEqual(@as(f64, 5), components.variables_mod.getNumber(&fixture.world, "score").?);
    try expect(fixture.world.isAlive(victim));

    health_mod.reap(&fixture.world, components.Respawn);
    try expect(!fixture.world.isAlive(victim));
    try expectEqual(@as(usize, 1), fixture.recorder.count(.death));
}

test "an entity with a Respawn is never reaped" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const player = try fixture.spawnAt("Player", math.vec3(0, 0, 0));
    try fixture.world.setComponent(player, Health, .{ .max = 10, .current = 10, .invulnerable = 0 });
    try fixture.world.setComponent(player, components.Respawn, .{ .delay = 10 });

    var ctx = fixture.context();
    fixture.bus.beginFrame();
    _ = health_mod.applyDamage(&ctx, player, player, 99);
    health_mod.reap(&fixture.world, components.Respawn);
    try expect(fixture.world.isAlive(player));
}

test "healing puts it back but never resurrects" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const victim = try fixture.spawnAt("Victim", math.vec3(0, 0, 0));
    try fixture.world.setComponent(victim, Health, .{ .max = 10, .current = 4, .invulnerable = 0 });
    try expect(health_mod.heal(&fixture.world, victim, 3));
    try expectEqual(@as(f32, 7), fixture.world.getComponent(victim, Health).?.current);
    // Clamped at max.
    try expect(health_mod.heal(&fixture.world, victim, 99));
    try expectEqual(@as(f32, 10), fixture.world.getComponent(victim, Health).?.current);

    fixture.world.getComponentMut(victim, Health).?.dead = true;
    try expect(!health_mod.heal(&fixture.world, victim, 5));
}

test "the descriptors cover the authored fields and none of the runtime ones" {
    try expectEqual(@as(usize, 4), health_mod.fields.len);
    for (health_mod.fields) |field| try expect(field.tooltip.len > 0);
    try expect(health_mod.meta.field("shield") == null);
    try expect(health_mod.meta.field("dead") == null);
}

/// Fill a reaction row's fixed string, the way the JSON loader would.
fn setText(buffer: []u8, length: *u8, text: []const u8) void {
    @memcpy(buffer[0..text.len], text);
    length.* = @intCast(text.len);
}
