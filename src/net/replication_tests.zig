//! Replication from the registry: a `Replicated` becomes a layout of slots
//! the descriptors choose codecs for; a record encodes as its difference from
//! a baseline and decodes to the same integers; applying puts it back into a
//! world (blended, extrapolated, with components coming and going); and a
//! damaged stream is an error, never a crash.
const std = @import("std");
const replication = @import("replication.zig");
const quantize = @import("quantize.zig");
const components = @import("../components/mod.zig");
const component_registry = @import("../ecs/component_registry.zig");
const world_mod = @import("../ecs/world.zig");
const math = @import("../math/vec.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;
const allocator = std.testing.allocator;
const Transform = components.Transform;
const World = world_mod.World;

fn registry() !component_registry.ComponentRegistry {
    var built = component_registry.ComponentRegistry.init(allocator);
    errdefer built.deinit();
    try components.registerBuiltins(&built);
    return built;
}

test "the default Replicated is Transform and the velocity: eleven slots, each its codec" {
    var reg = try registry();
    defer reg.deinit();
    var layout = try replication.buildLayout(allocator, &reg, &components.Replicated{}, null);
    defer layout.deinit(allocator);
    try expectEqual(@as(usize, 11), layout.slots.len);
    try expectEqual(replication.Codec.presence, layout.slots[0].codec);
    try expectEqual(@as(?usize, 1), layout.position);
    try expectEqual(@as(?usize, 4), layout.rotation);
    try expectEqual(@as(?usize, 8), layout.velocity);
    try expectEqual(replication.Codec.fixed, layout.slots[1].codec);
    try expectEqual(@as(f32, 0.001), layout.slots[1].quantum);
    try expectEqual(replication.Codec.quaternion, layout.slots[4].codec);
    try expectEqual(replication.Codec.fixed, layout.slots[8].codec);
    try std.testing.expectApproxEqAbs(@as(f32, 0.01), layout.slots[8].quantum, 1e-7);
}

test "single fields, bounded floats, a row table, and names that are not there" {
    var reg = try registry();
    defer reg.deinit();
    var replicated = components.Replicated{ .velocity = false };
    replicated.setFields("ActiveRagdoll.strength, Rope.length, Variables");
    var layout = try replication.buildLayout(allocator, &reg, &replicated, null);
    defer layout.deinit(allocator);
    // ActiveRagdoll: presence + strength (0 … 2: 16 bits).
    try expectEqual(replication.Codec.bounded, layout.slots[1].codec);
    try expectEqual(@as(u7, 16), layout.slots[1].bits);
    try expectEqual(@as(?usize, null), layout.velocity);
    try expectEqual(@as(?usize, null), layout.position);
    // Variables: a row count and every row's fields, texts among them.
    var row_counts: usize = 0;
    for (layout.slots) |slot| {
        if (slot.source == .row_count) row_counts += 1;
    }
    try expectEqual(@as(usize, 1), row_counts);
    try expect(layout.text_slots >= 16);

    var problem: []const u8 = "";
    replicated.setFields("Transform, Teleporter");
    try expectError(error.UnknownComponent, replication.buildLayout(allocator, &reg, &replicated, &problem));
    try expectEqualStrings("Teleporter", problem);
    replicated.setFields("Transform.wobble");
    try expectError(error.UnknownField, replication.buildLayout(allocator, &reg, &replicated, &problem));
    try expectEqualStrings("Transform.wobble", problem);
}

test "a record encodes as its difference from a baseline and decodes to the same integers" {
    var reg = try registry();
    defer reg.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    const crate = try world.createNamedEntity("Crate");
    try world.setComponent(crate, Transform, .{ .position = math.vec3(1.2345, -0.5, 30), .rotation = math.vec4(0, 0.3826834, 0, 0.9238795) });
    var layout = try replication.buildLayout(allocator, &reg, &components.Replicated{}, null);
    defer layout.deinit(allocator);

    var baseline = try replication.defaultRecord(allocator, &layout);
    defer baseline.deinit(allocator);
    var first = try replication.capture(allocator, &layout, &world, crate, .{ 0.5, 0, -2 }, .{});
    defer first.deinit(allocator);
    try expectEqual(@as(u64, 1), first.values[0]);

    var buffer: [256]u8 = undefined;
    var writer = quantize.BitWriter.init(&buffer);
    replication.encode(&writer, &layout, &first, &baseline);
    try expect(!writer.overflow);
    var reader = quantize.BitReader.init(buffer[0..writer.byteLen()]);
    var decoded = try replication.decode(allocator, &reader, &layout, &baseline);
    defer decoded.deinit(allocator);
    try expect(decoded.eql(&first));

    // Nothing changed: one bit a slot and nothing else.
    var same_writer = quantize.BitWriter.init(&buffer);
    replication.encode(&same_writer, &layout, &first, &first);
    try expectEqual(layout.slots.len, same_writer.bit);

    // A few centimetres of movement is a few bits more, not a whole position.
    try world.setComponent(crate, Transform, .{ .position = math.vec3(1.2745, -0.5, 30), .rotation = math.vec4(0, 0.3826834, 0, 0.9238795) });
    var moved = try replication.capture(allocator, &layout, &world, crate, .{ 0.5, 0, -2 }, .{});
    defer moved.deinit(allocator);
    var moved_writer = quantize.BitWriter.init(&buffer);
    replication.encode(&moved_writer, &layout, &moved, &first);
    try expect(moved_writer.bit <= layout.slots.len + 16);
    var moved_reader = quantize.BitReader.init(buffer[0..moved_writer.byteLen()]);
    var moved_back = try replication.decode(allocator, &moved_reader, &layout, &first);
    defer moved_back.deinit(allocator);
    try expect(moved_back.eql(&moved));
    try expect(moved_back.digest() != first.digest());
}

test "applying a record puts the state back, blends toward the next and carries it forward" {
    var reg = try registry();
    defer reg.deinit();
    var host = World.init(allocator);
    defer host.deinit();
    const crate = try host.createNamedEntity("Crate");
    var layout = try replication.buildLayout(allocator, &reg, &components.Replicated{}, null);
    defer layout.deinit(allocator);

    try host.setComponent(crate, Transform, .{ .position = math.vec3(0, 1, 0) });
    var before = try replication.capture(allocator, &layout, &host, crate, .{ 2, 0, 0 }, .{});
    defer before.deinit(allocator);
    try host.setComponent(crate, Transform, .{ .position = math.vec3(1, 1, 0), .rotation = math.vec4(0, 0.7071068, 0, 0.7071068) });
    var after = try replication.capture(allocator, &layout, &host, crate, .{ 2, 0, 0 }, .{});
    defer after.deinit(allocator);

    var client = World.init(allocator);
    defer client.deinit();
    const copy = try client.createNamedEntity("Crate");
    try replication.apply(&client, &layout, copy, &before, .{});
    try expectEqual(@as(f32, 1), client.getComponent(copy, Transform).?.position[1]);
    // Halfway: half a metre along, a quarter turn half done.
    try replication.apply(&client, &layout, copy, &before, .{ .toward = &after, .blend = 0.5 });
    const halfway = client.getComponent(copy, Transform).?.*;
    try expect(@abs(halfway.position[0] - 0.5) < 1e-4);
    try expect(@abs(halfway.rotation[1] - 0.3826834) < 2e-3);
    // Carried forward a quarter second at 2 m/s.
    try replication.apply(&client, &layout, copy, &after, .{ .extrapolate_seconds = 0.25 });
    try expect(@abs(client.getComponent(copy, Transform).?.position[0] - 1.5) < 1e-4);
    // What was applied captures back to the same integers.
    try replication.apply(&client, &layout, copy, &after, .{});
    var again = try replication.capture(allocator, &layout, &client, copy, .{ 2, 0, 0 }, .{});
    defer again.deinit(allocator);
    try expectEqual(after.values[1], again.values[1]);
    try expectEqual(after.values[2], again.values[2]);
    try expectEqual(after.values[3], again.values[3]);
}

test "a component the host took away goes away, and a text change travels" {
    var reg = try registry();
    defer reg.deinit();
    var host = World.init(allocator);
    defer host.deinit();
    const wall = try host.createNamedEntity("Wall");
    try host.setComponent(wall, Transform, .{});
    var renderer = components.MeshRenderer{};
    renderer.setMesh("cube");
    try host.setComponent(wall, components.MeshRenderer, renderer);
    var replicated = components.Replicated{ .velocity = false };
    replicated.setFields("Transform.position, MeshRenderer.mesh");
    var layout = try replication.buildLayout(allocator, &reg, &replicated, null);
    defer layout.deinit(allocator);
    var whole = try replication.capture(allocator, &layout, &host, wall, null, .{});
    defer whole.deinit(allocator);

    var client = World.init(allocator);
    defer client.deinit();
    const copy = try client.createNamedEntity("Wall");
    try replication.apply(&client, &layout, copy, &whole, .{});
    try expectEqualStrings("cube", client.getComponent(copy, components.MeshRenderer).?.getMesh());

    renderer.setMesh("sphere");
    try host.setComponent(wall, components.MeshRenderer, renderer);
    var round = try replication.capture(allocator, &layout, &host, wall, null, .{});
    defer round.deinit(allocator);
    var buffer: [128]u8 = undefined;
    var writer = quantize.BitWriter.init(&buffer);
    replication.encode(&writer, &layout, &round, &whole);
    var reader = quantize.BitReader.init(buffer[0..writer.byteLen()]);
    var decoded = try replication.decode(allocator, &reader, &layout, &whole);
    defer decoded.deinit(allocator);
    try replication.apply(&client, &layout, copy, &decoded, .{});
    try expectEqualStrings("sphere", client.getComponent(copy, components.MeshRenderer).?.getMesh());

    host.removeComponent(wall, components.MeshRenderer);
    var gone = try replication.capture(allocator, &layout, &host, wall, null, .{});
    defer gone.deinit(allocator);
    try replication.apply(&client, &layout, copy, &gone, .{});
    try expect(client.getComponent(copy, components.MeshRenderer) == null);
}

test "an effect sent by its `playing` alone brings the number of its starts, and the client knows whose word it is" {
    var reg = try registry();
    defer reg.deinit();
    var replicated = components.Replicated{ .velocity = false };
    replicated.setFields("Transform.position, Effect.playing");
    var layout = try replication.buildLayout(allocator, &reg, &replicated, null);
    defer layout.deinit(allocator);
    // Behind Transform's four: whether it is there, `playing`, `starts`.
    try expectEqual(@as(usize, 7), layout.slots.len);
    try expectEqualStrings("playing", layout.slots[5].descriptor.?.name);
    try expectEqualStrings("starts", layout.slots[6].descriptor.?.name);
    try expect(layout.effect_playing and !layout.effect_age);

    var host = World.init(allocator);
    defer host.deinit();
    const door = try host.createNamedEntity("Door");
    try host.setComponent(door, Transform, .{ .position = math.vec3(1, 0, 0) });
    var knock = components.Effect{ .starts = 7 };
    knock.setEffect("hit_stone");
    try host.setComponent(door, components.Effect, knock);
    var first = try replication.capture(allocator, &layout, &host, door, null, .{});
    defer first.deinit(allocator);
    // Hit again while the last one still plays: only the number tells.
    host.getComponentMut(door, components.Effect).?.starts = 8;
    var second = try replication.capture(allocator, &layout, &host, door, null, .{});
    defer second.deinit(allocator);
    try expectEqual(first.values[5], second.values[5]);

    var client = World.init(allocator);
    defer client.deinit();
    const copy = try client.createNamedEntity("Door");
    try client.setComponent(copy, components.Effect, knock);
    try expect(!client.getComponent(copy, components.Effect).?.told.by_host);
    try replication.apply(&client, &layout, copy, &first, .{});
    try replication.apply(&client, &layout, copy, &second, .{});
    const told = client.getComponent(copy, components.Effect).?;
    try expect(told.told.by_host and !told.told.with_age and told.playing);
    try expectEqual(@as(u8, 8), told.starts);
    try expectEqual(@as(u8, 8), told.told.starts);
}

test "a damaged stream is Truncated or Malformed, never a crash" {
    var reg = try registry();
    defer reg.deinit();
    var replicated = components.Replicated{};
    replicated.setFields("Transform, Variables, MeshRenderer");
    var layout = try replication.buildLayout(allocator, &reg, &replicated, null);
    defer layout.deinit(allocator);
    var baseline = try replication.defaultRecord(allocator, &layout);
    defer baseline.deinit(allocator);
    var prng = std.Random.DefaultPrng.init(5);
    const random = prng.random();
    var bytes: [96]u8 = undefined;
    var round: usize = 0;
    while (round < 500) : (round += 1) {
        random.bytes(&bytes);
        const length = random.intRangeAtMost(usize, 0, bytes.len);
        var reader = quantize.BitReader.init(bytes[0..length]);
        if (replication.decode(allocator, &reader, &layout, &baseline)) |decoded| {
            var owned = decoded;
            owned.deinit(allocator);
        } else |err| switch (err) {
            error.Truncated, error.Malformed => {},
            error.OutOfMemory => return err,
        }
    }
}

test "adversarial: replication refuses NaN and infinity in float32 and float64 slots" {
    var reg = try registry();
    defer reg.deinit();
    var replicated = components.Replicated{ .velocity = false };
    replicated.setFields("Bar.min, Variables");
    var layout = try replication.buildLayout(allocator, &reg, &replicated, null);
    defer layout.deinit(allocator);
    var baseline = try replication.defaultRecord(allocator, &layout);
    defer baseline.deinit(allocator);

    // 1. NaN and +inf in a .float32 slot (Rope.length) are refused.
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) }) |bad| {
        var record = try replication.defaultRecord(allocator, &layout);
        defer record.deinit(allocator);
        var touched: usize = 0;
        for (layout.slots, 0..) |slot, index| {
            if (slot.codec == .float32) {
                record.values[index] = @as(u32, @bitCast(bad));
                touched += 1;
            }
        }
        try expect(touched > 0);
        var buffer: [512]u8 = undefined;
        var writer = quantize.BitWriter.init(&buffer);
        replication.encode(&writer, &layout, &record, &baseline);
        var reader = quantize.BitReader.init(buffer[0..writer.byteLen()]);
        try std.testing.expectError(error.Malformed, replication.decode(allocator, &reader, &layout, &baseline));
    }

    // 2. NaN and inf in a .float64 slot (Variables row value) are refused.
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64) }) |bad| {
        var record = try replication.defaultRecord(allocator, &layout);
        defer record.deinit(allocator);
        var touched: usize = 0;
        for (layout.slots, 0..) |slot, index| {
            if (slot.codec == .float64) {
                record.values[index] = @bitCast(bad);
                touched += 1;
                break;
            }
        }
        try expect(touched > 0);
        var buffer: [512]u8 = undefined;
        var writer = quantize.BitWriter.init(&buffer);
        replication.encode(&writer, &layout, &record, &baseline);
        var reader = quantize.BitReader.init(buffer[0..writer.byteLen()]);
        try std.testing.expectError(error.Malformed, replication.decode(allocator, &reader, &layout, &baseline));
    }
}

test "a looping clip that has played for an hour, or plays backwards, is at the host's moment on a client" {
    var reg = try registry();
    defer reg.deinit();
    var host = World.init(allocator);
    defer host.deinit();
    const hero = try host.createNamedEntity("Hero");
    var replicated = components.Replicated{};
    replicated.setFields("Animator");
    var layout = try replication.buildLayout(allocator, &reg, &replicated, null);
    defer layout.deinit(allocator);
    var client = World.init(allocator);
    defer client.deinit();
    const copy = try client.createNamedEntity("Hero");

    const cycle: f32 = 1.3;
    const tick: f32 = 1.0 / 20.0;
    for ([_]f32{ 12.5, 3599.98, 3605.3, 90_000.25, -0.02, -0.4, -7205.1 }) |time| {
        for ([_]f32{ 1, -1 }) |speed| {
            var animator = components.Animator{ .time = time, .speed = speed, .cycle = cycle };
            animator.setClip("Walk");
            try host.setComponent(hero, components.Animator, animator);
            var before = try replication.capture(allocator, &layout, &host, hero, .{ 0, 0, 0 }, .{});
            defer before.deinit(allocator);
            const next = time + speed * tick;
            host.getComponentMut(hero, components.Animator).?.time = next;
            var after = try replication.capture(allocator, &layout, &host, hero, .{ 0, 0, 0 }, .{});
            defer after.deinit(allocator);

            try replication.apply(&client, &layout, copy, &before, .{});
            try expectSameMoment(time, client.getComponent(copy, components.Animator).?.time, cycle, 0.005);
            try replication.apply(&client, &layout, copy, &after, .{});
            try expectSameMoment(next, client.getComponent(copy, components.Animator).?.time, cycle, 0.005);
            // Between the two it moves on the way the clip runs. Where the clock itself starts
            // again it is one of the two.
            try replication.apply(&client, &layout, copy, &before, .{ .toward = &after, .blend = 0.5 });
            const between = client.getComponent(copy, components.Animator).?.time;
            try expectSameMoment(time + speed * tick / 2, between, cycle, 0.005 + tick / 2);
        }
    }

    // A clip that does not loop stays at its end, however long ago that was.
    try host.setComponent(hero, components.Animator, .{ .time = 5000, .loop = false });
    var ended = try replication.capture(allocator, &layout, &host, hero, .{ 0, 0, 0 }, .{});
    defer ended.deinit(allocator);
    try replication.apply(&client, &layout, copy, &ended, .{});
    try expectEqual(@as(f32, 3600), client.getComponent(copy, components.Animator).?.time);
}

/// `shown` is within `slack` seconds of `time` on the circle a looping clip of `cycle` seconds is,
/// and a number the field holds.
fn expectSameMoment(time: f32, shown: f32, cycle: f32, slack: f32) !void {
    try expect(shown >= 0 and shown <= 3600);
    const apart = @mod(@as(f64, shown) - time, cycle);
    if (@min(apart, cycle - apart) <= slack) return;
    std.debug.print("the clip is {d:.3} s in at the host and {d:.3} s at the client\n", .{ @mod(time, cycle), @mod(shown, cycle) });
    return error.TestUnexpectedResult;
}

test "a clip played backwards moves smoothly on a client, and one started again is never drawn half way" {
    var reg = try registry();
    defer reg.deinit();
    var host = World.init(allocator);
    defer host.deinit();
    const hero = try host.createNamedEntity("Hero");
    var replicated = components.Replicated{};
    replicated.setFields("Animator, AnimationLayers");
    var layout = try replication.buildLayout(allocator, &reg, &replicated, null);
    defer layout.deinit(allocator);
    var client = World.init(allocator);
    defer client.deinit();
    const copy = try client.createNamedEntity("Hero");
    // From, to, the way it runs, and what is shown half way between two snapshots, a little after.
    for ([_][4]f32{ .{ 0.6, 0.5, -1, 0.55 }, .{ 0.5, 0.6, 1, 0.55 }, .{ 0.9, 0.1, 1, 0.1 }, .{ 0.1, 0.9, -1, 0.9 } }) |case| {
        const from, const to, const speed, const shown = case;
        var stack = components.AnimationLayers{};
        const arms = stack.add("Arms", "Slash").?;
        arms.time = from;
        arms.speed = speed;
        try host.setComponent(hero, components.AnimationLayers, stack);
        try host.setComponent(hero, components.Animator, .{ .time = from, .speed = speed });
        var before = try replication.capture(allocator, &layout, &host, hero, .{ 0, 0, 0 }, .{});
        defer before.deinit(allocator);
        host.getComponentMut(hero, components.AnimationLayers).?.layers[0].time = to;
        host.getComponentMut(hero, components.Animator).?.time = to;
        var after = try replication.capture(allocator, &layout, &host, hero, .{ 0, 0, 0 }, .{});
        defer after.deinit(allocator);
        try replication.apply(&client, &layout, copy, &before, .{ .toward = &after, .blend = 0.5 });
        try std.testing.expectApproxEqAbs(shown, client.getComponent(copy, components.Animator).?.time, 1e-3);
        try std.testing.expectApproxEqAbs(shown, client.getComponent(copy, components.AnimationLayers).?.layers[0].time, 1e-3);
    }
}

test "an animation layer's clock travels, its weight blends, and its clock is never drawn half way back" {
    var reg = try registry();
    defer reg.deinit();
    var host = World.init(allocator);
    defer host.deinit();
    const hero = try host.createNamedEntity("Hero");
    var replicated = components.Replicated{};
    replicated.setFields("AnimationLayers");
    var layout = try replication.buildLayout(allocator, &reg, &replicated, null);
    defer layout.deinit(allocator);

    var stack = components.AnimationLayers{};
    const arms = stack.add("Arms", "Slash").?;
    arms.setBones("Spine");
    arms.time = 0.9;
    arms.weight = 0;
    try host.setComponent(hero, components.AnimationLayers, stack);
    var before = try replication.capture(allocator, &layout, &host, hero, .{ 0, 0, 0 }, .{});
    defer before.deinit(allocator);
    // The slash starts again, at half weight.
    host.getComponentMut(hero, components.AnimationLayers).?.layers[0].time = 0.1;
    host.getComponentMut(hero, components.AnimationLayers).?.layers[0].weight = 1;
    var after = try replication.capture(allocator, &layout, &host, hero, .{ 0, 0, 0 }, .{});
    defer after.deinit(allocator);

    var client = World.init(allocator);
    defer client.deinit();
    const copy = try client.createNamedEntity("Hero");
    try replication.apply(&client, &layout, copy, &before, .{ .toward = &after, .blend = 0.5 });
    const shown = &client.getComponent(copy, components.AnimationLayers).?.layers[0];
    try expectEqualStrings("Slash", shown.getClip());
    try expectEqualStrings("Spine", shown.getBones());
    try expect(@abs(shown.weight - 0.5) < 1e-2);
    // 0.5 would be the middle of the swing, where the arm never is.
    try expect(@abs(shown.time - 0.9) < 1e-2 or @abs(shown.time - 0.1) < 1e-2);
}

test "an animation state machine's clock is never drawn half way back, and its parameters step" {
    var reg = try registry();
    defer reg.deinit();
    var host = World.init(allocator);
    defer host.deinit();
    const hero = try host.createNamedEntity("Hero");
    var replicated = components.Replicated{};
    replicated.setFields("AnimationStates");
    var layout = try replication.buildLayout(allocator, &reg, &replicated, null);
    defer layout.deinit(allocator);

    var machine = components.AnimationStates{};
    machine.setMachine("assets/animations/hero.states.json");
    _ = machine.setParameter("grounded", 0);
    const row = machine.addLayer("").?;
    row.setState("Walk");
    row.time = 0.9;
    try host.setComponent(hero, components.AnimationStates, machine);
    var before = try replication.capture(allocator, &layout, &host, hero, .{ 0, 0, 0 }, .{});
    defer before.deinit(allocator);
    // The hero jumps: a new state from 0 s, and it has left the ground.
    const live = host.getComponentMut(hero, components.AnimationStates).?;
    live.layers[0].setState("Jump");
    live.layers[0].time = 0.1;
    live.parameters[0].value = 1;
    var after = try replication.capture(allocator, &layout, &host, hero, .{ 0, 0, 0 }, .{});
    defer after.deinit(allocator);

    var client = World.init(allocator);
    defer client.deinit();
    const copy = try client.createNamedEntity("Hero");
    try replication.apply(&client, &layout, copy, &before, .{ .toward = &after, .blend = 0.4 });
    const shown = client.getComponent(copy, components.AnimationStates).?;
    try expectEqualStrings("assets/animations/hero.states.json", shown.getMachine());
    // 0.5 s into the walk would be a moment the hero never had; a bool of
    // 0.4 would be neither.
    try expect(@abs(shown.layers[0].time - 0.9) < 1e-2);
    try expect(shown.parameters[0].value == 0);
    try replication.apply(&client, &layout, copy, &before, .{ .toward = &after, .blend = 0.6 });
    const later = client.getComponent(copy, components.AnimationStates).?;
    try expect(@abs(later.layers[0].time - 0.1) < 1e-2);
    try expect(later.parameters[0].value == 1);
}

test "a character's fall: one bit while nothing of it changed, and no blend between standing and lying" {
    var reg = try registry();
    defer reg.deinit();
    var host = World.init(allocator);
    defer host.deinit();
    const hero = try host.createNamedEntity("Hero");
    try host.setComponent(hero, components.Animator, .{});
    try host.setComponent(hero, components.Ragdoll, .{});
    var replicated = components.Replicated{ .velocity = false };
    replicated.setFields("Animator, Ragdoll");
    var layout = try replication.buildLayout(allocator, &reg, &replicated, null);
    defer layout.deinit(allocator);
    const fall = layout.tableList()[0].slots.count;
    try expect(fall > 60);

    var stands = try replication.capture(allocator, &layout, &host, hero, .{ 0, 0, 0 }, .{});
    defer stands.deinit(allocator);
    var buffer: [2048]u8 = undefined;
    var writer = quantize.BitWriter.init(&buffer);
    replication.encode(&writer, &layout, &stands, &stands);
    try expectEqual(layout.slots.len - fall + 1, writer.bit);

    const ragdoll = host.getComponentMut(hero, components.Ragdoll).?;
    ragdoll.state = .limp;
    ragdoll.time = 0.5;
    ragdoll.position = math.vec3(2, 1, 0);
    var falls = try replication.capture(allocator, &layout, &host, hero, .{ 0, 0, 0 }, .{});
    defer falls.deinit(allocator);
    ragdoll.time = 0.6;
    ragdoll.position = math.vec3(2, 0.5, 0);
    var later = try replication.capture(allocator, &layout, &host, hero, .{ 0, 0, 0 }, .{});
    defer later.deinit(allocator);
    // Told to fall by a script, after the step.
    ragdoll.time = 0;
    ragdoll.position = math.vec3(0, 0, 0);
    var told = try replication.capture(allocator, &layout, &host, hero, .{ 0, 0, 0 }, .{});
    defer told.deinit(allocator);
    // The bit off, every slot has its own again.
    writer = quantize.BitWriter.init(&buffer);
    replication.encode(&writer, &layout, &falls, &stands);
    var reader = quantize.BitReader.init(buffer[0..writer.byteLen()]);
    var decoded = try replication.decode(allocator, &reader, &layout, &stands);
    defer decoded.deinit(allocator);
    try expect(decoded.eql(&falls));

    var client = World.init(allocator);
    defer client.deinit();
    const copy = try client.createNamedEntity("Hero");
    try client.setComponent(copy, components.Animator, .{ .time = 3 });
    try client.setComponent(copy, components.Ragdoll, .{});
    const shown = client.getComponentMut(copy, components.Ragdoll).?;
    // One that stands is nowhere on the way to one that lies.
    try replication.apply(&client, &layout, copy, &stands, .{ .toward = &falls, .blend = 0.5, .only = "Ragdoll" });
    try expectEqual(components.ragdoll_mod.State.animated, shown.state);
    try expectEqual(@as(f32, 0), shown.position[0]);
    try replication.apply(&client, &layout, copy, &falls, .{ .toward = &later, .blend = 0.5, .only = "Ragdoll" });
    try expectEqual(components.ragdoll_mod.State.limp, shown.state);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), shown.position[1], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 0.55), shown.time, 1e-3);
    // One that was only told to fall is nowhere: that is no place to come from.
    try replication.apply(&client, &layout, copy, &told, .{ .toward = &falls, .blend = 0.5, .only = "Ragdoll" });
    try expectEqual(components.ragdoll_mod.State.limp, shown.state);
    try expectEqual(@as(f32, 0), shown.time);
    try expectEqual(@as(f32, 0), shown.position[0]);
    // A fall that began again doesn't run backwards to its start: it is there
    // from the middle on.
    for ([_]f32{ 0.4, 0.6 }, [_]f32{ 0.6, 0.5 }) |blend, time| {
        try replication.apply(&client, &layout, copy, &later, .{ .toward = &falls, .blend = blend, .only = "Ragdoll" });
        try std.testing.expectApproxEqAbs(time, shown.time, 1e-3);
    }
    // Only what was asked for, and all but it.
    try expectEqual(@as(f32, 3), client.getComponent(copy, components.Animator).?.time);
    try replication.apply(&client, &layout, copy, &stands, .{ .skip_fall = true });
    try expectEqual(components.ragdoll_mod.State.limp, shown.state);
    try expectEqual(@as(f32, 0), client.getComponent(copy, components.Animator).?.time);
}

/// A character that holds on with both hands and has three bones turned by hand.
fn holdsOn(world: *World) !u32 {
    const hero = try world.createNamedEntity("Hero");
    try world.setComponent(hero, components.Animator, .{});
    try world.setComponent(hero, components.Ragdoll, .{});
    var limbs = components.LimbIk{};
    for ([_][]const u8{ "LeftHand", "RightHand" }) |hand| {
        const limb = limbs.add(hand, hand).?;
        limb.mode = .reach;
        limb.target = math.vec3(0.5, 2, 1);
    }
    try world.setComponent(hero, components.LimbIk, limbs);
    var posed = components.PosedBones{};
    for ([_][]const u8{ "Head", "Chest", "LeftThumb" }) |bone| try posed.set(bone, .{ .turn = .{ 10, 20, 30 } }, 0);
    try world.setComponent(hero, components.PosedBones, posed);
    return hero;
}

test "limbs that reach and bones turned by hand cost a bit each, and the rows that aren't there nothing" {
    var reg = try registry();
    defer reg.deinit();
    var host = World.init(allocator);
    defer host.deinit();
    const hero = try holdsOn(&host);
    var replicated = components.Replicated{ .velocity = false };
    replicated.setFields("Animator, LimbIk, PosedBones, Ragdoll");
    var layout = try replication.buildLayout(allocator, &reg, &replicated, null);
    defer layout.deinit(allocator);
    var others = layout.slots.len;
    for (layout.tableList()) |*table| others -= table.slots.count;

    var before = try replication.capture(allocator, &layout, &host, hero, null, .{});
    defer before.deinit(allocator);
    var buffer: [2048]u8 = undefined;
    var writer = quantize.BitWriter.init(&buffer);
    replication.encode(&writer, &layout, &before, &before);
    try expectEqual(others + 3, writer.bit);

    // One hand moves: the slots of one limb, not those of eight.
    host.getComponentMut(hero, components.LimbIk).?.limbs[1].target[1] = 2.5;
    var moved = try replication.capture(allocator, &layout, &host, hero, null, .{});
    defer moved.deinit(allocator);
    writer = quantize.BitWriter.init(&buffer);
    replication.encode(&writer, &layout, &moved, &before);
    const limbs = &layout.tableList()[0];
    try std.testing.expectEqualStrings("LimbIk", layout.slots[limbs.count].meta.name);
    std.debug.print("\n[rows] all of it is {d} slots, {d} bits while nothing moves and {d} when one hand does\n", .{ layout.slots.len, others + 3, writer.bit });
    try expect(writer.bit < others + 3 + (limbs.slots.count - limbs.rows.count) + limbs.each + 40);
    var reader = quantize.BitReader.init(buffer[0..writer.byteLen()]);
    var heard = try replication.decode(allocator, &reader, &layout, &before);
    defer heard.deinit(allocator);
    try expect(heard.eql(&moved));
}

test "a row that went is as if it had never been there, whatever it left behind" {
    var reg = try registry();
    defer reg.deinit();
    var host = World.init(allocator);
    defer host.deinit();
    const hero = try holdsOn(&host);
    var replicated = components.Replicated{ .velocity = false };
    replicated.setFields("LimbIk, PosedBones");
    var layout = try replication.buildLayout(allocator, &reg, &replicated, null);
    defer layout.deinit(allocator);
    var before = try replication.capture(allocator, &layout, &host, hero, null, .{});
    defer before.deinit(allocator);
    host.getComponentMut(hero, components.LimbIk).?.limb_count = 1;
    host.getComponentMut(hero, components.PosedBones).?.bone_count = 0;
    var after = try replication.capture(allocator, &layout, &host, hero, null, .{});
    defer after.deinit(allocator);

    var buffer: [2048]u8 = undefined;
    var writer = quantize.BitWriter.init(&buffer);
    replication.encode(&writer, &layout, &after, &before);
    var reader = quantize.BitReader.init(buffer[0..writer.byteLen()]);
    var heard = try replication.decode(allocator, &reader, &layout, &before);
    defer heard.deinit(allocator);
    try expect(heard.eql(&after));
    // The same as one that had but the one hand all along.
    var fresh = World.init(allocator);
    defer fresh.deinit();
    const other = try holdsOn(&fresh);
    const one = fresh.getComponentMut(other, components.LimbIk).?;
    one.limbs[1] = .{};
    one.limb_count = 1;
    try fresh.setComponent(other, components.PosedBones, .{});
    var never = try replication.capture(allocator, &layout, &fresh, other, null, .{});
    defer never.deinit(allocator);
    try expect(heard.eql(&never));
}

test "a limb is on the way to where it goes, never to where another one is" {
    var reg = try registry();
    defer reg.deinit();
    var host = World.init(allocator);
    defer host.deinit();
    const hero = try holdsOn(&host);
    var replicated = components.Replicated{ .velocity = false };
    replicated.setFields("LimbIk, PosedBones");
    var layout = try replication.buildLayout(allocator, &reg, &replicated, null);
    defer layout.deinit(allocator);
    var from = try replication.capture(allocator, &layout, &host, hero, null, .{});
    defer from.deinit(allocator);
    // The left hand lets go for good, so that the right one is the first row now,
    // and goes a metre up; of the bones the last is given back.
    const limbs = host.getComponentMut(hero, components.LimbIk).?;
    limbs.limbs[1].target[1] = 3;
    limbs.limbs[0] = limbs.limbs[1];
    limbs.limb_count = 1;
    const posed = host.getComponentMut(hero, components.PosedBones).?;
    posed.bones[0].turn[0] = 50;
    posed.bone_count = 2;
    var to = try replication.capture(allocator, &layout, &host, hero, null, .{});
    defer to.deinit(allocator);

    var client = World.init(allocator);
    defer client.deinit();
    const copy = try client.createNamedEntity("Hero");
    try replication.apply(&client, &layout, copy, &from, .{ .toward = &to, .blend = 0.5 });
    const shown = client.getComponent(copy, components.LimbIk).?;
    try expectEqual(@as(u8, 2), shown.limb_count);
    try std.testing.expectApproxEqAbs(@as(f32, 2), shown.limbs[0].target[1], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 2), shown.limbs[1].target[1], 1e-3);
    // One that is the same bone in both is half way; one that goes stays.
    const bones = client.getComponent(copy, components.PosedBones).?.list();
    try expectEqual(@as(usize, 3), bones.len);
    try std.testing.expectApproxEqAbs(@as(f32, 30), bones[0].turn[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 10), bones[2].turn[0], 1e-3);
    try expectEqual(@as(f32, 1), bones[2].weight);
}

/// A face that wears `count` shapes, by as much as `at` says of each.
fn faceOf(count: usize, at: f32) !components.BlendShapes {
    var worn = components.BlendShapes{};
    var name: [32]u8 = undefined;
    for (0..count) |index| try worn.set(try std.fmt.bufPrint(&name, "browOuterUpLeft{d:0>3}", .{index}), 0.5 + 0.4 * @sin(at + @as(f32, @floatFromInt(index))));
    return worn;
}

test "of a face with forty shapes on their way only how much of each is worn travels, and nothing of one that stands still" {
    var reg = try registry();
    defer reg.deinit();
    var host = World.init(allocator);
    defer host.deinit();
    const face = try host.createNamedEntity("Face");
    try host.setComponent(face, components.BlendShapes, try faceOf(40, 0));
    var replicated = components.Replicated{ .velocity = false };
    replicated.setFields("BlendShapes");
    var layout = try replication.buildLayout(allocator, &reg, &replicated, null);
    defer layout.deinit(allocator);
    var none = try replication.defaultRecord(allocator, &layout);
    defer none.deinit(allocator);
    var before = try replication.capture(allocator, &layout, &host, face, null, .{});
    defer before.deinit(allocator);
    // A thirtieth of a second later, and another shape on top.
    try host.setComponent(face, components.BlendShapes, try faceOf(40, 0.1));
    var after = try replication.capture(allocator, &layout, &host, face, null, .{});
    defer after.deinit(allocator);
    try host.getComponentMut(face, components.BlendShapes).?.set("aBlink", 1);
    var more = try replication.capture(allocator, &layout, &host, face, null, .{});
    defer more.deinit(allocator);
    // Two in the middle go, one more comes, and the rest moves on.
    const mixed = host.getComponentMut(face, components.BlendShapes).?;
    for ([_][]const u8{ "browOuterUpLeft012", "browOuterUpLeft013", "mouthPucker" }, [_]f32{ 0, 0, 0.5 }) |name, weight| try mixed.set(name, weight);
    for (mixed.shapes[0..mixed.shape_count]) |*row| row.weight += 0.01;
    var other = try replication.capture(allocator, &layout, &host, face, null, .{});
    defer other.deinit(allocator);

    const Step = struct { what: []const u8, from: *const replication.Record, to: *const replication.Record, most: usize };
    for ([_]Step{
        .{ .what = "the first of it, names and all", .from = &none, .to = &before, .most = 1024 },
        .{ .what = "forty shapes that changed", .from = &before, .to = &after, .most = 90 },
        .{ .what = "none that did", .from = &after, .to = &after, .most = 1 },
        .{ .what = "one that comes before all of them", .from = &after, .to = &more, .most = 24 },
        .{ .what = "the same one gone again", .from = &more, .to = &after, .most = 24 },
        .{ .what = "two that go, one that comes and all of them on their way", .from = &more, .to = &other, .most = 110 },
        .{ .what = "back to none", .from = &other, .to = &none, .most = 16 },
    }) |step| {
        var buffer: [2048]u8 = undefined;
        var writer = quantize.BitWriter.init(&buffer);
        replication.encode(&writer, &layout, step.to, step.from);
        std.debug.print("a face over the wire, {s}: {d} bytes\n", .{ step.what, writer.byteLen() });
        try expect(writer.byteLen() <= step.most);
        var reader = quantize.BitReader.init(buffer[0..writer.byteLen()]);
        var heard = try replication.decode(allocator, &reader, &layout, step.from);
        defer heard.deinit(allocator);
        try expect(heard.eql(step.to));
    }
    // It lands as the host has it, to a thousandth.
    var client = World.init(allocator);
    defer client.deinit();
    const copy = try client.createNamedEntity("Face");
    try replication.apply(&client, &layout, copy, &other, .{});
    const shown = client.getComponent(copy, components.BlendShapes).?.list();
    for (host.getComponent(face, components.BlendShapes).?.list(), shown) |*row, *there| {
        try std.testing.expectEqualStrings(row.getShape(), there.getShape());
        try std.testing.expectApproxEqAbs(row.weight, there.weight, 1.0 / 1024.0);
    }
}

test "whatever a face wore and wears now, a client hears what the host has, and rows that moved are not told as others" {
    var reg = try registry();
    defer reg.deinit();
    var host = World.init(allocator);
    defer host.deinit();
    const face = try host.createNamedEntity("Face");
    try host.setComponent(face, components.BlendShapes, .{});
    var replicated = components.Replicated{ .velocity = false };
    replicated.setFields("BlendShapes");
    var layout = try replication.buildLayout(allocator, &reg, &replicated, null);
    defer layout.deinit(allocator);
    var random = std.Random.DefaultPrng.init(77);
    const dice = random.random();
    var before = try replication.defaultRecord(allocator, &layout);
    defer before.deinit(allocator);
    for (0..200) |round| {
        errdefer std.debug.print("\nround {d}\n", .{round});
        const worn = host.getComponentMut(face, components.BlendShapes).?;
        // Mostly a few come and go; now and then everything, up to all there is room for,
        // and rows in an order of their own, as a file may have them.
        const steps = if (round % 20 == 19) @as(usize, 600) else dice.uintLessThan(usize, 6);
        for (0..steps) |_| {
            var name: [16]u8 = undefined;
            const shape = try std.fmt.bufPrint(&name, "s{d}", .{dice.uintLessThan(usize, 400)});
            worn.set(shape, if (dice.boolean()) 0 else dice.float(f32) * 2 - 1) catch |err| try expect(err == error.TooManyShapes);
        }
        if (round % 7 == 6) dice.shuffle(components.WornShape, worn.shapes[0..worn.shape_count]);
        var now = try replication.capture(allocator, &layout, &host, face, null, .{});
        errdefer now.deinit(allocator);
        var buffer: [8192]u8 = undefined;
        var writer = quantize.BitWriter.init(&buffer);
        replication.encode(&writer, &layout, &now, &before);
        try expect(!writer.overflow);
        var reader = quantize.BitReader.init(buffer[0..writer.byteLen()]);
        var heard = try replication.decode(allocator, &reader, &layout, &before);
        defer heard.deinit(allocator);
        try expect(heard.eql(&now));
        // Half of it, and any bit another: refused or read, never a crash.
        var short = quantize.BitReader.init(buffer[0 .. writer.byteLen() / 2]);
        if (replication.decode(allocator, &short, &layout, &before)) |read| {
            var made = read;
            made.deinit(allocator);
        } else |_| {}
        buffer[dice.uintLessThan(usize, writer.byteLen())] ^= @as(u8, 1) << dice.int(u3);
        var damaged = quantize.BitReader.init(buffer[0..writer.byteLen()]);
        if (replication.decode(allocator, &damaged, &layout, &before)) |read| {
            var made = read;
            made.deinit(allocator);
        } else |_| {}
        before.deinit(allocator);
        before = now;
    }
}

test "a shape goes on to where it goes when another comes or leaves before it in the alphabet" {
    var reg = try registry();
    defer reg.deinit();
    var host = World.init(allocator);
    defer host.deinit();
    const face = try host.createNamedEntity("Face");
    var worn = components.BlendShapes{};
    for ([_][]const u8{ "Blink", "JawOpen", "Smile" }, [_]f32{ 1, 0, 0.5 }) |name, weight| if (weight != 0) try worn.set(name, weight);
    try host.setComponent(face, components.BlendShapes, worn);
    var replicated = components.Replicated{ .velocity = false };
    replicated.setFields("BlendShapes");
    var layout = try replication.buildLayout(allocator, &reg, &replicated, null);
    defer layout.deinit(allocator);
    var from = try replication.capture(allocator, &layout, &host, face, null, .{});
    defer from.deinit(allocator);
    // The eye opens, a brow goes up and the mouth opens, and the smile widens.
    const now = host.getComponentMut(face, components.BlendShapes).?;
    for ([_][]const u8{ "Blink", "AngryBrow", "JawOpen", "Smile" }, [_]f32{ 0, 1, 1, 1 }) |name, weight| try now.set(name, weight);
    var to = try replication.capture(allocator, &layout, &host, face, null, .{});
    defer to.deinit(allocator);
    var client = World.init(allocator);
    defer client.deinit();
    const copy = try client.createNamedEntity("Face");
    try replication.apply(&client, &layout, copy, &from, .{ .toward = &to, .blend = 0.5 });
    const shown = client.getComponent(copy, components.BlendShapes).?;
    try expectEqual(@as(usize, 2), shown.list().len);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), shown.weight("Blink"), 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), shown.weight("Smile"), 1e-3);
}

test "a damaged stream of a whole character is Truncated or Malformed, never a crash" {
    var reg = try registry();
    defer reg.deinit();
    var host = World.init(allocator);
    defer host.deinit();
    const hero = try holdsOn(&host);
    var replicated = components.Replicated{ .velocity = false };
    replicated.setFields("Animator, LimbIk, PosedBones, Ragdoll");
    var layout = try replication.buildLayout(allocator, &reg, &replicated, null);
    defer layout.deinit(allocator);
    var baseline = try replication.defaultRecord(allocator, &layout);
    defer baseline.deinit(allocator);
    var record = try replication.capture(allocator, &layout, &host, hero, null, .{});
    defer record.deinit(allocator);
    var buffer: [2048]u8 = undefined;
    var writer = quantize.BitWriter.init(&buffer);
    replication.encode(&writer, &layout, &record, &baseline);
    const written = writer.byteLen();
    var random = std.Random.DefaultPrng.init(11);
    const from = random.random();
    var client = World.init(allocator);
    defer client.deinit();
    const copy = try client.createNamedEntity("Hero");
    var refused: usize = 0;
    for (0..600) |round| {
        var broken: [2048]u8 = undefined;
        @memcpy(broken[0..written], buffer[0..written]);
        for (0..1 + round % 4) |_| broken[from.uintLessThan(usize, written)] ^= @as(u8, 1) << from.int(u3);
        var reader = quantize.BitReader.init(broken[0 .. from.uintLessThan(usize, written) + 1]);
        var heard = replication.decode(allocator, &reader, &layout, &baseline) catch |err| switch (err) {
            error.Truncated, error.Malformed => {
                refused += 1;
                continue;
            },
            else => return err,
        };
        defer heard.deinit(allocator);
        for (layout.tableList()) |*table| try expect(heard.values[table.count] <= table.rows.count / table.each);
        try replication.apply(&client, &layout, copy, &heard, .{ .toward = &record, .blend = 0.5 });
    }
    try expect(refused > 300);
}
