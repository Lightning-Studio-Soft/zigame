//! Tests for `Spawner`: the clock, the two caps, the scatter, and the copy
//! being a real copy.
const std = @import("std");
const spawner_mod = @import("spawner.zig");
const support = @import("behaviour_test_support.zig");
const components = @import("mod.zig");
const math = @import("../math/vec.zig");

const Spawner = spawner_mod.Spawner;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// How many entities are named `name` (the copies keep the template's name).
fn countNamed(fixture: *support.Fixture, name: []const u8) usize {
    var total: usize = 0;
    var iter = fixture.world.entityIterator();
    while (iter.next()) |entity| {
        const found = fixture.world.getName(entity) orelse continue;
        if (std.mem.eql(u8, found, name)) total += 1;
    }
    return total;
}

test "a spawner copies its prefab on the interval and stops at max alive" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const bat = try fixture.spawnTagged("Bat", "enemy", math.vec3(0, 0, -10));
    const nest = try fixture.spawnAt("Nest", math.vec3(0, 0, 0));
    try fixture.world.setComponent(nest, Spawner, .{ .prefab = bat, .interval = 0.25, .max_alive = 3 });

    fixture.runSeconds(2.0);
    // Eight intervals, three alive: the cap holds.
    try expectEqual(@as(u8, 3), fixture.world.getComponent(nest, Spawner).?.alive_count);
    try expectEqual(@as(usize, 4), countNamed(&fixture, "Bat")); // 3 copies + the template
    try expectEqual(@as(usize, 3), fixture.recorder.count(.spawned));

    // Kill one and the nest makes another.
    const alive = fixture.world.getComponent(nest, Spawner).?.alive[0];
    fixture.world.destroyEntity(alive);
    fixture.runSeconds(0.3);
    try expectEqual(@as(u8, 3), fixture.world.getComponent(nest, Spawner).?.alive_count);
}

test "count caps how many are ever made" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    // The template is an ordinary entity, so it must not carry a Lifetime of
    // its own -- it would die and the nest would have nothing to copy. Copies
    // get their lifetime from the spawner instead.
    const bat = try fixture.spawnAt("Bat", math.vec3(0, 0, -10));
    const nest = try fixture.spawnAt("Nest", math.vec3(0, 0, 0));
    try fixture.world.setComponent(nest, Spawner, .{
        .prefab = bat,
        .interval = 0.1,
        .max_alive = 8,
        .count = 2,
        .lifetime = 0.1,
    });

    fixture.runSeconds(2.0);
    try expectEqual(@as(u32, 2), fixture.world.getComponent(nest, Spawner).?.made);
    try expectEqual(@as(usize, 2), fixture.recorder.count(.spawned));
}

test "the copy has the prefab's components and is scattered inside the area" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const bat = try fixture.spawnTagged("Bat", "enemy", math.vec3(0, 0, -10));
    try fixture.world.setComponent(bat, components.Health, .{ .max = 7, .current = 7 });
    const nest = try fixture.spawnAt("Nest", math.vec3(5, 0, 5));
    try fixture.world.setComponent(nest, Spawner, .{
        .prefab = bat,
        .interval = 0.1,
        .max_alive = 4,
        .area = math.vec3(2, 0, 2),
        .lifetime = 9,
    });

    fixture.runSeconds(0.5);
    var copies: usize = 0;
    var spread = false;
    var iter = fixture.world.entityIterator();
    while (iter.next()) |entity| {
        if (entity == bat) continue;
        if (fixture.world.getComponent(entity, components.Health) == null) continue;
        copies += 1;
        try expectEqual(@as(f32, 7), fixture.world.getComponent(entity, components.Health).?.max);
        try expect(fixture.world.getComponent(entity, components.Tag) != null);
        // The spawner's own lifetime is put on every copy.
        try expectEqual(@as(f32, 9), fixture.world.getComponent(entity, components.Lifetime).?.seconds);
        const position = fixture.positionOf(entity);
        try expect(@abs(position[0] - 5) <= 2.001 and @abs(position[2] - 5) <= 2.001);
        if (@abs(position[0] - 5) > 0.01) spread = true;
    }
    try expect(copies >= 3);
    try expect(spread);
}

test "no prefab, no interval or a full world spawns nothing" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const empty = try fixture.spawnAt("Nothing", math.vec3(0, 0, 0));
    try fixture.world.setComponent(empty, Spawner, .{ .interval = 0.05, .max_alive = 9 });
    const off = try fixture.spawnAt("Off", math.vec3(0, 0, 0));
    const bat = try fixture.spawnAt("Bat", math.vec3(0, 0, -10));
    try fixture.world.setComponent(off, Spawner, .{ .prefab = bat, .interval = 0.05, .enabled = false });
    const capped = try fixture.spawnAt("Capped", math.vec3(0, 0, 0));
    try fixture.world.setComponent(capped, Spawner, .{ .prefab = bat, .interval = 0.05, .max_alive = 0 });

    const before = fixture.world.entityCount();
    fixture.runSeconds(1.0);
    try expectEqual(before, fixture.world.entityCount());
    try expectEqual(@as(u8, 0), fixture.world.getComponent(empty, Spawner).?.alive_count);
    try expectEqual(@as(usize, 0), fixture.recorder.count(.spawned));
}

test "spawn_now makes one immediately, whatever the clock says" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const bat = try fixture.spawnAt("Bat", math.vec3(0, 0, -10));
    const nest = try fixture.spawnAt("Nest", math.vec3(0, 0, 0));
    try fixture.world.setComponent(nest, Spawner, .{ .prefab = bat, .interval = 600, .max_alive = 2 });

    var ctx = fixture.context();
    fixture.bus.beginFrame();
    try expect(spawner_mod.spawnNow(&ctx, nest) != null);
    try expect(spawner_mod.spawnNow(&ctx, nest) != null);
    // The cap still holds for the verb.
    try expect(spawner_mod.spawnNow(&ctx, nest) == null);
    try expectEqual(@as(usize, 3), countNamed(&fixture, "Bat"));
    // The event was delivered there and then, not queued for next frame.
    try expectEqual(@as(usize, 2), fixture.recorder.count(.spawned));
}

test "the descriptors cover the authored fields and none of the runtime ones" {
    try expectEqual(@as(usize, 9), spawner_mod.fields.len);
    for (spawner_mod.fields) |field| try expect(field.tooltip.len > 0);
    try expect(spawner_mod.meta.field("alive") == null);
    try expect(spawner_mod.meta.field("made") == null);
}
