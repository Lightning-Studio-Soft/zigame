//! What a name about a quest asks for, right and wrong.
const std = @import("std");
const quest_name = @import("quest_name.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "a name says which quest and what of it" {
    try expectEqual(.title, std.meta.activeTag(quest_name.read("quest.title").?.what));
    try expectEqual(.tracked, std.meta.activeTag(quest_name.read("quest.progress").?.quest));
    try expectEqual(1, quest_name.read("quest.2.state").?.quest.row);
    const step = quest_name.read("quest.lamp.steps.3.count").?;
    try std.testing.expectEqualStrings("lamp", step.quest.name);
    try expectEqual(2, step.what.step.place);
    try expectEqual(.count, step.what.step.what);
    try expectEqual(null, quest_name.read("quest.step").?.what.step.place);
}

test "a name with a word nobody knows is none" {
    for ([_][]const u8{
        "quest",       "quest.",       "quest.titel",       "quest.lamp",          "quest.lamp.titel",     "quest.0.title",
        "quest.steps", "quest.steps.", "quest.steps.0",     "quest.steps.two",     "quest.steps.1.counts", "quest.title.more",
        "quest..",     "quest..title", "quest.lamp.steps.", "quest.step.words",    "quest.step.count.to",  "quests.title",
        "coins",       "",             "quest.steps.-1",    "quest.steps.1.words", "quest.lamp.oil.title", "Quest.title",
    }) |name| try expectEqual(null, quest_name.read(name));
}

test "a bar shows how far a quest or a step is, not its words" {
    for ([_][]const u8{ "quest.progress", "quest.step", "quest.steps.1", "quest.step.count", "quest.step.to", "quest.lamp.step.progress" }) |name| {
        try expect(!quest_name.read(name).?.isWords());
    }
    for ([_][]const u8{ "quest.title", "quest.1.text", "quest.lamp.state", "quest.steps.1.state" }) |name| {
        try expect(quest_name.read(name).?.isWords());
    }
}
