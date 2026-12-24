//! Tests for starting a conversation by its name (`talk_control.zig`).
const std = @import("std");
const components = @import("../components/mod.zig");
const control = @import("talk_control.zig");
const World = @import("../ecs/world.zig").World;

const Talk = components.Talk;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "the scene's own conversation is spoken; without one whoever asks speaks it" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const guard = try world.createNamedEntity("Guard");
    var own: Talk = .{};
    own.setFile("talks/gate.talk.json");
    try world.setComponent(guard, Talk, own);
    const film = try world.createNamedEntity("Film");
    for ([_][]const u8{ "gate", "Guard", "talks/gate.talk.json" }) |name| try expectEqual(guard, try control.findOrGive(&world, film, name));

    try expectEqual(film, try control.findOrGive(&world, film, "market"));
    try std.testing.expectEqualStrings("talks/market.talk.json", world.getComponent(film, Talk).?.getFile());
    control.start(&world, film, null);
    try expect(control.isOn(&world, "market") and !control.isOn(&world, "gate") and !control.isOn(&world, "nobody"));
    // It speaks: another conversation gets an entity of its own.
    const harbour = try control.findOrGive(&world, film, "harbour");
    try expect(harbour != film);
    try std.testing.expectEqualStrings("harbour", world.getName(harbour).?);
}

test "one that is spoken goes on, unless a line is asked for" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const entity = try control.findOrMake(&world, "gate");
    control.start(&world, entity, null);
    const talk = world.getComponentMut(entity, Talk).?;
    try expectEqual(@as(i32, -1), talk.line);
    talk.line = 3;
    control.start(&world, entity, null);
    try expectEqual(@as(i32, 3), talk.line);
    control.start(&world, entity, 7);
    try expectEqual(@as(i32, -8), talk.line);
    control.stop(&world, entity);
    try expect(talk.state == .off);
    control.hurry(&world, entity);
    try expect(!talk.hurried);
}

test "an answer from a script is one that is offered, and a line that asks nothing takes none" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const entity = try control.findOrMake(&world, "gate");
    try expect(!control.answer(&world, entity, 0, null));
    control.start(&world, entity, null);
    // It has yet to begin.
    try expect(!control.answer(&world, entity, 0, null));
    const talk = world.getComponentMut(entity, Talk).?;
    talk.line = 2;
    try expect(!control.answer(&world, entity, 0, 1));
    try expect(control.answer(&world, entity, 0, null));
    try expectEqual(@as(i32, 1), talk.ready);
    talk.ready = 0;
    talk.offered = 0b101;
    try expect(!control.answer(&world, entity, 1, null) and !control.answer(&world, entity, 1, 1) and !control.answer(&world, entity, 99, 0));
    try expectEqual(@as(i32, 0), talk.ready);
    try expect(control.answer(&world, entity, 1, 2));
    try expectEqual(@as(i32, 0b10), talk.ready);
    try expectEqual(@as(u8, 2), talk.picked[1]);
    try expectEqual(@as(?u8, 2), talk.focusOf(1));
}
