//! `zigame.quest` from Lua: every call leaves the wish the runner grants, what is
//! read counts it as granted, and a mistake is an error in words.
const std = @import("std");
const core = @import("../core.zig");
const support = @import("test_support.zig");

const Harness = support.Harness;
const Quests = core.components.Quests;
const quests_mod = core.components.quests_mod;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const harbour =
    \\{ "title": "The way to the harbour", "text": "The gate is shut.", "steps": [
    \\  { "id": "key", "text": "Find the key" },
    \\  { "id": "coins", "text": "Pick up coins", "on": "collect Coin", "times": 3 },
    \\  { "id": "quiet", "text": "Wake nobody", "fail_on": "alarm", "hidden": true, "optional": true } ] }
;

test "a script starts a quest, finishes a step of it, reads how far it is and turns the tracker" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    var files: support.StoryFiles = .init(harness.root());
    defer files.deinit();
    var diag: core.story.quest_file.Diag = .{};
    try files.quests.put("quests/harbour.quest.json", harbour, &diag);
    try files.quests.put("quests/water.quest.json",
        \\{ "title": "Fetch water", "repeats": true, "steps": [ { "id": "well", "text": "Go to the well" } ] }
    , &diag);
    harness.runtime.story_hook = files.hook();
    try harness.write("scripts/quest.lua",
        \\local frame = 0
        \\function on_update(self)
        \\  frame = frame + 1
        \\  local quest = zigame.quest
        \\  if frame == 1 then
        \\    assert(#quest.list() == 0 and quest.get() == nil and quest.get(1) == nil)
        \\    assert(quest.state("harbour") == "off" and quest.state("harbour", "key") == "off")
        \\    assert(quest.get("harbour").state == "off" and #quest.get("harbour").steps == 3)
        \\    quest.start("harbour")
        \\    assert(quest.state("harbour") == "on" and quest.state("harbour", "key") == "on")
        \\    assert(quest.state("harbour", "coins") == "off")
        \\    assert(quest.done("harbour", "key"))
        \\    assert(not quest.done("harbour", "key"))
        \\    assert(quest.state("harbour", 1) == "done")
        \\    quest.track("harbour")
        \\  elseif frame == 2 then
        \\    local now = quest.get()
        \\    assert(now.name == "harbour" and now.title == "The way to the harbour" and now.text == "The gate is shut." and now.tracked)
        \\    assert(now.state == "on" and now.steps[1].state == "done" and now.steps[1].count == nil)
        \\    assert(now.steps[2].id == "coins" and now.steps[2].state == "on" and now.steps[2].count == 2 and now.steps[2].to == 3)
        \\    assert(now.steps[3].hidden and now.steps[3].optional and not now.steps[2].hidden)
        \\    assert(quest.get(1).name == "harbour" and quest.get(2) == nil and quest.get("quests/harbour.quest.json").name == "harbour")
        \\    local all = quest.list()
        \\    assert(#all == 1 and all[1].name == "harbour" and all[1].tracked)
        \\    quest.track()
        \\    assert(quest.get() == nil)
        \\    assert(quest.fail("harbour"))
        \\    assert(quest.state("harbour") == "failed")
        \\    assert(not quest.done("harbour") and not quest.fail("harbour") and quest.state("harbour") == "failed")
        \\    quest.start("harbour", { again = true })
        \\    assert(quest.state("harbour") == "on" and quest.state("harbour", "key") == "on")
        \\  elseif frame == 3 then
        \\    -- One that is over: it stays so, unless its file repeats it.
        \\    quest.start("harbour")
        \\    assert(quest.state("harbour") == "done")
        \\    quest.start("water")
        \\    assert(quest.state("water") == "on" and quest.state("water", "well") == "on")
        \\    assert(quest.done("water", "well"))
        \\  end
        \\end
    );
    _ = try harness.spawnScript("Script", "scripts/quest.lua");
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    const quests = quests_mod.tableMut(&harness.world).?;
    const quest = &quests.quests[0];
    try expect(quest.wish == .start and quest.step(0) == quests_mod.asked_to_end);
    try std.testing.expectEqualStrings("harbour", quests.getTracked());
    // What the runner makes of it, and two coins.
    quest.wish = .none;
    quest.state = .on;
    quest.setStep(0, quests_mod.step_done);
    quest.setStep(1, 2);
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expect(quest.wish == .again and quest.steps_len == 0);
    try expectEqual(@as(u8, 0), quests.tracked_len);
    quest.* = .{ .state = .done };
    quest.setName("harbour");
    const water = &quests.quests[quests.take("water").?];
    water.state = .done;
    water.setStep(0, quests_mod.step_done);
    harness.runtime.update(0.016);
    try harness.expectNoErrors();
    try expect(water.wish == .again and water.step(0) == quests_mod.asked_to_end);
}

test "a mistake with a quest is an error that says what there is" {
    var harness: Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    var files: support.StoryFiles = .init(harness.root());
    defer files.deinit();
    var diag: core.story.quest_file.Diag = .{};
    try files.quests.put("quests/harbour.quest.json", harbour, &diag);
    harness.runtime.story_hook = files.hook();
    const cases = [_][2][]const u8{
        .{ "zigame.quest.start(\"harbur\")", "zigame.quest.start: no quest called \"harbur\" (quests/harbur.quest.json is not there, or does not read)" },
        .{ "zigame.quest.start(self)", "zigame.quest.start: a quest is its file's name, \"harbour\" for quests/harbour.quest.json" },
        .{ "zigame.quest.done(\"harbour\", \"window\")", "zigame.quest.done: no step of \"harbour\" is called \"window\"" },
        .{ "zigame.quest.fail(\"harbour\", 4)", "zigame.quest.fail: \"harbour\" has 3 steps" },
        .{ "zigame.quest.track(\"harbour\")", "zigame.quest.track: \"harbour\" was not started, and this scene's Quests do not list it" },
    };
    for (cases, 0..) |case, index| {
        var path_buffer: [32]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "scripts/wrong{d}.lua", .{index});
        const source = try std.fmt.allocPrint(std.testing.allocator, "function on_update(self)\n  {s}\nend\n", .{case[0]});
        defer std.testing.allocator.free(source);
        try harness.write(path, source);
        const entity = try harness.spawnScript("Wrong", path);
        harness.runtime.update(0.016);
        const failures = harness.runtime.failures.items;
        const said = failures[failures.len - 1];
        if (std.mem.indexOf(u8, said.message, case[1]) == null) {
            std.debug.print("said: {s}\nwanted: {s}\n", .{ said.message, case[1] });
            return error.NotSaid;
        }
        _ = harness.world.destroyEntity(entity);
    }
    try expectEqual(null, quests_mod.owner(&harness.world));
}
