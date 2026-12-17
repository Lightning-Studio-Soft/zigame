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
    try expectEqual(@as(u32, 3), fixture.world.getComponent(nest, Spawner).?.alive_count);
    try expectEqual(@as(usize, 4), countNamed(&fixture, "Bat")); // 3 copies + the template
    try expectEqual(@as(usize, 3), fixture.recorder.count(.spawned));

    // Kill one and the nest makes another.
    const alive = spawner_mod.firstCopy(&fixture.world, nest).?;
    fixture.world.destroyEntity(alive);
    fixture.runSeconds(0.3);
    try expectEqual(@as(u32, 3), fixture.world.getComponent(nest, Spawner).?.alive_count);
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
    try expectEqual(@as(u32, 0), fixture.world.getComponent(empty, Spawner).?.alive_count);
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
    try expectEqual(@as(usize, 16), spawner_mod.fields.len);
    for (spawner_mod.fields) |field| try expect(field.tooltip.len > 0);
    try expect(spawner_mod.meta.field("alive") == null);
    try expect(spawner_mod.meta.field("made") == null);
}

// ─── Bursts, layouts, variations ──────────────────────────────────────

/// The copies of `nest`, in the order they were made.
fn copiesOf(fixture: *support.Fixture, nest: Entity, out: []Entity) []Entity {
    var filled: usize = 0;
    for (fixture.world.entitiesWith(spawner_mod.SpawnCopy)) |copy| {
        const marker = fixture.world.getComponent(copy, spawner_mod.SpawnCopy).?;
        if (marker.spawner != nest) continue;
        if (filled < out.len) out[marker.index] = copy;
        filled += 1;
    }
    return out[0..@min(filled, out.len)];
}

const Entity = support.Entity;

test "a spawner bursts 500 at once on its first frame, past max alive and the old cap of 16" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const ball = try fixture.spawnAt("Ball", math.vec3(0, 5, 0));
    const nest = try fixture.spawnAt("Balls", math.vec3(0, 0, 0));
    try fixture.world.setComponent(nest, Spawner, .{ .prefab = ball, .interval = 600, .burst = 500, .area = math.vec3(4, 0, 4) });

    fixture.run(1);
    try expectEqual(@as(usize, 501), countNamed(&fixture, "Ball"));
    try expectEqual(@as(u32, 500), fixture.world.getComponent(nest, Spawner).?.alive_count);
    try expectEqual(@as(u32, 500), spawner_mod.copiesOf(&fixture.world, nest));
    // One event for the burst, saying how many.
    try expectEqual(@as(usize, 1), fixture.recorder.count(.spawned));
    try expectEqual(@as(f64, 500), fixture.recorder.seen.items[0].number);

    // The burst is once a run: more frames make no more.
    fixture.run(30);
    try expectEqual(@as(usize, 501), countNamed(&fixture, "Ball"));
}

test "a spawner burst over one frame's share finishes on the next, every index once" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const ball = try fixture.spawnAt("Ball", math.vec3(0, 5, 0));
    const nest = try fixture.spawnAt("Balls", math.vec3(0, 0, 0));
    const wanted = spawner_mod.max_burst_per_tick + 100;
    try fixture.world.setComponent(nest, Spawner, .{ .prefab = ball, .interval = 600, .burst = wanted });

    fixture.run(1);
    try expectEqual(spawner_mod.max_burst_per_tick, spawner_mod.copiesOf(&fixture.world, nest));
    fixture.run(1);
    try expectEqual(wanted, spawner_mod.copiesOf(&fixture.world, nest));
    var seen = try std.testing.allocator.alloc(bool, wanted);
    defer std.testing.allocator.free(seen);
    @memset(seen, false);
    for (fixture.world.entitiesWith(spawner_mod.SpawnCopy)) |copy| {
        const index = fixture.world.getComponent(copy, spawner_mod.SpawnCopy).?.index;
        try expect(!seen[index]);
        seen[index] = true;
    }
}

test "a spawner puts each copy where its layout says and varies it from the seed" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const ball = try fixture.spawnAt("Ball", math.vec3(0, 5, 0));
    const nest = try fixture.spawnAt("Balls", math.vec3(2, 0, 1));
    var settings: Spawner = .{ .prefab = ball, .interval = 600, .burst = 9, .layout = .grid, .spacing = math.vec3(2, 1, 2), .seed = 77 };
    var colour: spawner_mod.Variation = .{ .min = .{ 0.1, 0.1, 0.1, 1 }, .max = .{ 1, 1, 1, 1 } };
    colour.setField("Material.base_color");
    settings.addVariation(colour);
    var bounce: spawner_mod.Variation = .{ .min = .{ 0.5, 0, 0, 0 }, .max = .{ 0.95, 0, 0, 0 } };
    bounce.setField("RigidBody.restitution");
    settings.addVariation(bounce);
    try fixture.world.setComponent(nest, Spawner, settings);

    fixture.run(1);
    var buffer: [9]Entity = undefined;
    const copies = copiesOf(&fixture, nest, &buffer);
    try expectEqual(@as(usize, 9), copies.len);
    var colours_differ = false;
    for (copies, 0..) |copy, index| {
        const at = spawner_mod.layout.startPosition(math.vec3(2, 0, 1), settings.layoutSettings(), 77, @intCast(index));
        const position = fixture.positionOf(copy);
        try expectEqual(at[0], position[0]);
        try expectEqual(at[2], position[2]);
        const want = spawner_mod.layout.draw(77, @intCast(index), 0, &settings.variations[0]);
        const material = fixture.world.getComponent(copy, components.MaterialComponent).?;
        try expectEqual(want[0], material.base_color[0]);
        try expectEqual(want[2], material.base_color[2]);
        if (material.base_color[0] != fixture.world.getComponent(copies[0], components.MaterialComponent).?.base_color[0]) colours_differ = true;
        // A copy without the component gets it, with the drawn value.
        const body = fixture.world.getComponent(copy, components.RigidBody).?;
        try expect(body.restitution >= 0.5 and body.restitution <= 0.95);
    }
    try expect(colours_differ);
    // The template itself is left alone.
    try expect(fixture.world.getComponent(ball, components.MaterialComponent) == null);
}

test "the same spawner seed gives the same copies in another world, whatever the spawner's id" {
    var first = try support.Fixture.init();
    defer first.deinit();
    var second = try support.Fixture.init();
    defer second.deinit();
    // The second world numbers its entities differently.
    _ = try second.spawnAt("Rock", math.vec3(0, 0, 0));
    _ = try second.spawnAt("Rock", math.vec3(0, 0, 0));

    var settings: Spawner = .{ .interval = 600, .burst = 20, .area = math.vec3(3, 1, 3), .seed = 5 };
    var size: spawner_mod.Variation = .{ .min = .{ 0.5, 0.5, 0.5, 0 }, .max = .{ 2, 2, 2, 0 }, .uniform = true };
    size.setField("Transform.scale");
    settings.addVariation(size);
    var nests: [2]Entity = undefined;
    for ([_]*support.Fixture{ &first, &second }, 0..) |fixture, index| {
        const ball = try fixture.spawnAt("Ball", math.vec3(0, 5, 0));
        nests[index] = try fixture.spawnAt("Balls", math.vec3(0, 0, 0));
        settings.prefab = ball;
        try fixture.world.setComponent(nests[index], Spawner, settings);
        fixture.run(1);
    }
    try expect(nests[0] != nests[1]);
    var buffer_a: [20]Entity = undefined;
    var buffer_b: [20]Entity = undefined;
    const copies_a = copiesOf(&first, nests[0], &buffer_a);
    const copies_b = copiesOf(&second, nests[1], &buffer_b);
    try expectEqual(@as(usize, 20), copies_a.len);
    for (copies_a, copies_b) |a, b| {
        try expectEqual(first.positionOf(a), second.positionOf(b));
        const scale_a = first.world.getComponent(a, components.Transform).?.scale;
        try expectEqual(scale_a, second.world.getComponent(b, components.Transform).?.scale);
        // Uniform: a ball stays round.
        try expectEqual(scale_a[0], scale_a[1]);
    }
}

test "a disabled spawner makes no burst at Play, and spawn_now makes the whole burst" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const ball = try fixture.spawnAt("Ball", math.vec3(0, 5, 0));
    const nest = try fixture.spawnAt("Balls", math.vec3(0, 0, 0));
    try fixture.world.setComponent(nest, Spawner, .{ .prefab = ball, .interval = 600, .burst = 3, .enabled = false });

    fixture.run(5);
    try expectEqual(@as(usize, 1), countNamed(&fixture, "Ball"));
    var ctx = fixture.context();
    fixture.bus.beginFrame();
    try expect(spawner_mod.spawnNow(&ctx, nest) != null);
    try expectEqual(@as(usize, 4), countNamed(&fixture, "Ball"));
    try expectEqual(@as(usize, 1), fixture.recorder.count(.spawned));
    try expectEqual(@as(f64, 3), fixture.recorder.seen.items[0].number);
}

test "a spawner's clock waits for its burst, and the burst counts toward count" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const ball = try fixture.spawnAt("Ball", math.vec3(0, 5, 0));
    const nest = try fixture.spawnAt("Balls", math.vec3(0, 0, 0));
    try fixture.world.setComponent(nest, Spawner, .{ .prefab = ball, .interval = 0.1, .burst = 3, .count = 5, .max_alive = 10 });

    fixture.run(1);
    try expectEqual(@as(u32, 3), fixture.world.getComponent(nest, Spawner).?.made);
    fixture.runSeconds(2);
    try expectEqual(@as(u32, 5), fixture.world.getComponent(nest, Spawner).?.made);
}

test "a spawner's copy carries a hidden marker: its spawner, its index, a velocity to give" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const ball = try fixture.spawnAt("Ball", math.vec3(0, 5, 0));
    const nest = try fixture.spawnAt("Balls", math.vec3(0, 0, 0));
    var settings: Spawner = .{ .prefab = ball, .interval = 600, .burst = 2 };
    var speed: spawner_mod.Variation = .{ .min = .{ -3, 4, -3, 0 }, .max = .{ 3, 6, 3, 0 } };
    speed.setField("velocity");
    settings.addVariation(speed);
    try fixture.world.setComponent(nest, Spawner, settings);
    fixture.run(1);

    var buffer: [2]Entity = undefined;
    const copies = copiesOf(&fixture, nest, &buffer);
    const marker = fixture.world.getComponent(copies[1], spawner_mod.SpawnCopy).?;
    try expectEqual(nest, marker.spawner);
    try expectEqual(@as(u32, 1), marker.index);
    try expect(marker.launch);
    try expect(marker.velocity[1] >= 4 and marker.velocity[1] <= 6);
    try expectEqual(nest, spawner_mod.spawnerOf(&fixture.world, copies[0]).?);
    try expect(spawner_mod.spawnerOf(&fixture.world, ball) == null);
    // Never registered: never saved, hashed or scripted.
    try expect(fixture.registry.getMetaByName("SpawnCopy") == null);
}

test "a spawner shows its burst before it starts and its live copies after" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const ball = try fixture.spawnAt("Ball", math.vec3(0, 5, 0));
    const nest = try fixture.spawnAt("Balls", math.vec3(0, 0, 0));
    try fixture.world.setComponent(nest, Spawner, .{ .prefab = ball, .interval = 600, .burst = 7 });
    try expectEqual(@as(u32, 7), spawner_mod.shownCopies(&fixture.world, nest));
    try expectEqual(@as(u32, 0), spawner_mod.shownCopies(&fixture.world, ball));
    fixture.run(1);
    fixture.world.destroyEntity(spawner_mod.firstCopy(&fixture.world, nest).?);
    try expectEqual(@as(u32, 6), spawner_mod.shownCopies(&fixture.world, nest));
}
