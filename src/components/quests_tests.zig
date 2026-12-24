//! Tests for the `Quests` component: its rows, and what they keep of a step.
const std = @import("std");
const quests_mod = @import("quests.zig");
const component_registry = @import("../ecs/component_registry.zig");
const components = @import("mod.zig");
const serialization = @import("../scene/serialization.zig");

const Quests = quests_mod.Quests;
const World = quests_mod.World;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "a quest has one row, from when it is first asked for" {
    var quests: Quests = .{};
    try expectEqual(null, quests.find("harbour"));
    try expectEqual(@as(?usize, 0), quests.take("harbour"));
    try expectEqual(@as(?usize, 1), quests.take("lighthouse"));
    try expectEqual(@as(?usize, 0), quests.take("harbour"));
    try expectEqual(@as(usize, 2), quests.all().len);
    try expectEqual(null, quests.take(""));
    try expectEqual(null, quests.take("a name that is longer than thirty-one bytes"));
    var buffer: [16]u8 = undefined;
    while (quests.quest_count < quests_mod.capacity) {
        const count = quests.quest_count;
        try expectEqual(@as(?usize, count), quests.take(try std.fmt.bufPrint(&buffer, "quest_{d}", .{count})));
    }
    try expectEqual(null, quests.take("one_more"));
    try expectEqual(@as(?usize, 1), quests.take("lighthouse"));
}

test "a step is two digits of a text a save can hold" {
    var quest: quests_mod.Quest = .{};
    try expectEqual(@as(u8, 0), quest.step(0));
    quest.setStep(2, 3);
    quest.setStep(0, quests_mod.step_done);
    try expectEqualStrings("ff0003", quest.steps[0..quest.steps_len]);
    try expectEqual(@as(u8, 3), quest.step(2));
    try expectEqual(@as(u8, 0), quest.step(31));
    quest.setStep(31, quests_mod.step_failed);
    try expectEqual(quests_mod.step_failed, quest.step(31));
    // One past the last, and a text somebody edited: nothing happens.
    quest.setStep(32, 1);
    quest.steps[4] = 'z';
    try expectEqual(@as(u8, 0), quest.step(2));
    try expectEqual(quests_mod.step_done, quest.step(0));
    quest.state = .done;
    quest.reset();
    try expectEqual(@as(u8, 0), quest.steps_len);
    try expectEqual(quests_mod.State.off, quest.state);
}

test "a scene without quests gets them on an entity of their own, and the lowest entity with them counts" {
    var world = World.init(allocator);
    defer world.deinit();
    const game = try world.createNamedEntity("Game");
    try world.setComponent(game, components.Variables, .{});
    try expectEqual(null, quests_mod.owner(&world));
    _ = (try quests_mod.tableOrMake(&world)).take("harbour");
    const own = quests_mod.owner(&world).?;
    try expectEqualStrings("Quests", world.getName(own).?);
    try expect(!world.hasComponent(game, Quests));
    const other = try world.createNamedEntity("Other");
    try world.setComponent(other, Quests, .{});
    try expectEqual(@as(?quests_mod.Entity, own), quests_mod.owner(&world));
    _ = (try quests_mod.tableOrMake(&world)).take("lamp");
    try expectEqual(@as(usize, 2), quests_mod.table(&world).?.all().len);
}

test "a scene that lists a quest writes no more than its name" {
    var world = World.init(allocator);
    defer world.deinit();
    var registry = component_registry.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const game = try world.createNamedEntity("Game");
    var quests: Quests = .{};
    _ = quests.take("harbour");
    try world.setComponent(game, Quests, quests);
    const text = try serialization.worldToJson(allocator, &world, &registry);
    defer allocator.free(text);
    const start = std.mem.indexOf(u8, text, "\"Quests\"").?;
    var squeezed: std.ArrayList(u8) = .empty;
    defer squeezed.deinit(allocator);
    for (text[start..]) |byte| if (byte != ' ' and byte != '\n') try squeezed.append(allocator, byte);
    try expect(std.mem.startsWith(u8, squeezed.items, "\"Quests\":{\"quests\":[{\"name\":\"harbour\"}]}"));
}
