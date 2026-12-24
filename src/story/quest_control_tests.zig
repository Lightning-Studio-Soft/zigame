//! Tests for the doors of a quest: what each leaves behind for the runner.
const std = @import("std");
const quest_control = @import("quest_control.zig");
const quests_mod = @import("../components/mod.zig").quests_mod;
const World = @import("../ecs/world.zig").World;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "a quest is called by its file's name, or by the whole path" {
    try expectEqualStrings("harbour", quest_control.nameOf("harbour"));
    try expectEqualStrings("harbour", quest_control.nameOf("quests/harbour.quest.json"));
    try expectEqualStrings("harbour", quest_control.nameOf("harbour.quest.json"));
    var buffer: [quest_control.path_capacity]u8 = undefined;
    try expectEqualStrings("quests/harbour.quest.json", quest_control.pathOf(&buffer, "harbour").?);
    try expect(quest_control.pathOf(&buffer, "a_name_of_exactly_31_bytes_long").?.len == quest_control.path_capacity);
    try expectEqual(null, quest_control.pathOf(&buffer, "a_name_of_exactly_32_bytes_longg"));
    try expectEqual(null, quest_control.pathOf(&buffer, ""));
}

test "what is asked of a quest is a wish, and reads as granted" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    try std.testing.expectError(error.BadName, quest_control.start(&world, "", false));
    try expect(quests_mod.table(&world) == null);
    try quest_control.start(&world, "harbour", false);
    const quests = quests_mod.tableMut(&world).?;
    const quest = &quests.quests[0];
    try expectEqual(quests_mod.State.off, quest.state);
    try expectEqual(quests_mod.State.on, quest_control.stateOf(quest));

    // One that is over is not on again because somebody asked.
    quest.* = .{ .state = .done, .wish = .start };
    try expectEqual(quests_mod.State.done, quest_control.stateOf(quest));
    quest.wish = .again;
    try expectEqual(quests_mod.State.on, quest_control.stateOf(quest));

    // Finished before it was ever started: a script may say so.
    try expect(try quest_control.end(&world, "tutorial", .done));
    try expectEqual(@as(usize, 2), quests.all().len);
    try expectEqual(quests_mod.State.done, quest_control.stateOf(&quests.quests[1]));
    // Over is over: it is not failed as well, and starting it does not take its end away.
    try expect(!try quest_control.end(&world, "tutorial", .fail));
    try quest_control.start(&world, "tutorial", false);
    try expectEqual(quests_mod.State.done, quest_control.stateOf(&quests.quests[1]));
    try quest_control.start(&world, "tutorial", true);
    try expect(try quest_control.end(&world, "tutorial", .fail));
    try expectEqual(quests_mod.State.failed, quest_control.stateOf(&quests.quests[1]));
}

test "there is room for so many quests, and the next is refused" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var buffer: [16]u8 = undefined;
    for (0..quests_mod.capacity) |index| try quest_control.start(&world, try std.fmt.bufPrint(&buffer, "quest_{d}", .{index}), false);
    try std.testing.expectError(error.Full, quest_control.start(&world, "one_more", false));
    try quest_control.start(&world, "quest_7", true);
}

test "the tracker is the game's to turn to another quest, or off" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    // With no quests there is nothing to track.
    quest_control.track(&world, "harbour");
    try expect(quests_mod.table(&world) == null);
    try quest_control.start(&world, "harbour", false);
    quest_control.track(&world, "harbour");
    try expectEqualStrings("harbour", quests_mod.table(&world).?.getTracked());
    quest_control.track(&world, "");
    try expectEqualStrings("", quests_mod.table(&world).?.getTracked());
}
