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
