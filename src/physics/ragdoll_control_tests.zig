//! What scripts and the agent do to a character that can fall
//! (`ragdoll_control.zig`): found from what carries it, its parts by bone and
//! by place, a fall with a push, one spawned to fall, and what is told of it.
const std = @import("std");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const event_bus = @import("../components/event_bus.zig");
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const fixture = @import("ragdoll_fixture.zig");
const ragdoll_control = @import("ragdoll_control.zig");

const Stage = fixture.Stage;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "a character is found from what carries it, and its parts by bone, by a bone they hold and by place" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    const character = ragdoll_control.of(&stage.world, &stage.library, stage.hero) orelse return error.TestUnexpectedResult;
    try expectEqual(stage.model, character.entity);
    try expect(ragdoll_control.of(&stage.world, &stage.library, stage.floor) == null);
    const hand = character.partNamed("LeftHand") orelse return error.TestUnexpectedResult;
    try expectEqualStrings("LeftHand", character.boneOf(hand));
    try expectEqualStrings("left arm", character.regionOf(hand));
    // Its eye is no part: the part that holds it is what a shot at it hits.
    const head = character.partNamed("LeftEye") orelse return error.TestUnexpectedResult;
    try expectEqualStrings("head", character.regionOf(head));
    try expectEqual(head, character.partNamed("Head").?);
    try expectEqual(@as(?u8, 0), character.partNamed("hips"));
    try expectEqualStrings("LeftUpperArm", character.boneOf(character.partNamed("Left Arm").?));
    try expect(character.partNamed("Tail") == null);
    try expectEqualStrings("", character.boneOf(200));
}

test "a push on the shoulder turns it as it falls, and one that lies is moved by the next" {
    var turned: [2]f32 = undefined;
    for (&turned, [2]f32{ 0, 1 }) |*found, share| {
        const stage = try Stage.init(.climber);
        defer stage.deinit();
        stage.run(5);
        const character = ragdoll_control.of(&stage.world, &stage.library, stage.hero).?;
        const shoulder = character.partNamed("LeftUpperArm").?;
        // From the front, 1 m/s for the whole of it.
        try expect(ragdoll_control.fall(&stage.world, stage.simulation, &character, .{ .impulse = math.vec3(0, 0, -character.body.mass * share), .part = shoulder }));
        stage.run(12);
        const left = try stage.boneAt("LeftUpperArm");
        const right = try stage.boneAt("RightUpperArm");
        found.* = left[2] - right[2];
        if (share == 0) continue;
        stage.run(200);
        try expect(stage.ragdoll().settled);
        const lay = stage.ragdoll().position;
        try expect(ragdoll_control.fall(&stage.world, stage.simulation, &character, .{ .impulse = math.vec3(character.body.mass * 2, 0, 0), .part = 0 }));
        stage.run(20);
        try expect(stage.ragdoll().position[0] > lay[0] + 0.05);
        try expect(ragdoll_control.getUp(&stage.world, &character));
        try expect(!ragdoll_control.getUp(&stage.world, &character));
    }
    std.debug.print("\n[shoulder] told to fall the shoulders are {d:.3} m apart in depth, hit on the left {d:.3}", .{ turned[0], turned[1] });
    try expect(turned[1] < turned[0] - 0.1);
}

test "one spawned to fall, and pushed in the same breath, flies off" {
    const stage = try Stage.init(.fighter);
    defer stage.deinit();
    stage.run(5);
    const thrown = try stage.world.createNamedEntity("Thrown");
    const model = try stage.addCharacter(thrown, math.vec3(4, 1, 0));
    const character = ragdoll_control.of(&stage.world, &stage.library, thrown).?;
    try expectEqual(model, character.entity);
    try expect(ragdoll_control.fall(&stage.world, stage.simulation, &character, .{ .impulse = math.vec3(character.body.mass * 3, 0, 0), .part = character.partNamed("chest").? }));
    stage.animate();
    stage.run(20);
    const lies = stage.world.getComponent(model, components.Ragdoll).?;
    std.debug.print("\n[spawned] thrown at 3 m/s it is {d:.3} m on after 20 steps", .{lies.position[0] - 4});
    try expect(lies.position[0] > 4.4);
}

test "a fall, lying still and standing again are told once each, about what carries it" {
    const stage = try Stage.init(.fighter);
    defer stage.deinit();
    var bus = event_bus.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var registry = ComponentRegistry.init(std.testing.allocator);
    defer registry.deinit();
    var context = components.reactions.Context{ .world = &stage.world, .registry = &registry, .bus = &bus };
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(std.testing.allocator);
    stage.run(5);
    stage.ragdoll().fall();
    // Long enough to be asleep first: one that gets up sooner never settles.
    stage.ragdoll().get_up_after = 1.5;
    for (0..500) |_| {
        stage.tick();
        bus.beginFrame();
        components.ragdoll_mod.tick(&context, fixture.step_seconds);
        for (bus.events()) |event| {
            try expectEqual(stage.hero, event.source);
            try expectEqual(stage.model, event.other);
            try names.print(std.testing.allocator, "{s} ", .{event.topic()});
        }
    }
    try expectEqualStrings("ragdoll_fell ragdoll_settled ragdoll_up ", names.items);
}
