//! `SaveTrigger` through the behaviour phase. It never touches a file: the
//! contract under test is "what slot did it ask the host for, and when".
const std = @import("std");
const support = @import("behaviour_test_support.zig");
const components = @import("mod.zig");
const math = @import("../math/vec.zig");
const save_trigger = @import("save_trigger.zig");

const SaveTrigger = components.SaveTrigger;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "walking into a save point asks for the slot, once" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const shrine = try fixture.spawnAt("Shrine", math.vec3(0, 0.5, 0));
    var trigger = SaveTrigger{ .size = math.vec3(1, 1, 1) };
    setSlot(&trigger, "slot1");
    try fixture.world.setComponent(shrine, SaveTrigger, trigger);
    const player = try fixture.spawnTagged("Player", "player", math.vec3(5, 0.5, 0));

    fixture.run(2);
    try expectEqualStrings("", fixture.requestedSave());

    // Walk in.
    try fixture.world.setComponent(player, components.Transform, .{ .position = math.vec3(0.2, 0.5, 0) });
    fixture.run(1);
    try expectEqualStrings("slot1", fixture.requestedSave());
    try expect(!fixture.save_is_load);
    try expect(fixture.recorder.sawTopic(save_trigger.saved_event));

    // Standing in it does not write sixty files a second: the cooldown holds.
    var saves: usize = 0;
    for (fixture.recorder.seen.items) |event| {
        if (std.mem.eql(u8, event.topic(), save_trigger.saved_event)) saves += 1;
    }
    fixture.run(60);
    var later: usize = 0;
    for (fixture.recorder.seen.items) |event| {
        if (std.mem.eql(u8, event.topic(), save_trigger.saved_event)) later += 1;
    }
    try expectEqual(saves, later);
}

test "the tag filter is what stops an enemy saving your game" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const shrine = try fixture.spawnAt("Shrine", math.vec3(0, 0.5, 0));
    try fixture.world.setComponent(shrine, SaveTrigger, .{ .size = math.vec3(1, 1, 1) });
    _ = try fixture.spawnTagged("Bat", "enemy", math.vec3(0.1, 0.5, 0));

    fixture.run(3);
    try expectEqualStrings("", fixture.requestedSave());
}

test "load mode asks for a load, and `now` fires with nobody in the box" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const button = try fixture.spawnAt("Continue", math.vec3(0, 0.5, 0));
    var trigger = SaveTrigger{ .mode = .load, .now = true };
    setSlot(&trigger, "auto");
    try fixture.world.setComponent(button, SaveTrigger, trigger);

    fixture.run(1);
    try expectEqualStrings("auto", fixture.requestedSave());
    try expect(fixture.save_is_load);
    try expect(fixture.recorder.sawTopic(save_trigger.loaded_event));
    // `now` is a button, not a switch: it turns itself off.
    try expect(!fixture.world.getComponent(button, SaveTrigger).?.now);
}

test "disabled saves nothing, whoever walks in" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const shrine = try fixture.spawnAt("Shrine", math.vec3(0, 0.5, 0));
    try fixture.world.setComponent(shrine, SaveTrigger, .{ .enabled = false, .now = true, .size = math.vec3(1, 1, 1) });
    _ = try fixture.spawnTagged("Player", "player", math.vec3(0.1, 0.5, 0));
    fixture.run(3);
    try expectEqualStrings("", fixture.requestedSave());
}

test "a save_game reaction row asks for a slot with no component at all" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const clock = try fixture.spawnAt("Autosave", math.vec3(0, 0, 0));
    var timer = components.Timer{ .duration = 0.2, .mode = .once, .running = true };
    timer.reactions[0] = .{ .on = .timer, .do = .save_game };
    setTarget(&timer.reactions[0], "auto");
    timer.reaction_count = 1;
    try fixture.world.setComponent(clock, components.Timer, timer);

    fixture.runSeconds(0.3);
    try expectEqualStrings("auto", fixture.requestedSave());
    try expect(!fixture.save_is_load);
}

test "every field of the trigger is described" {
    try expectEqual(@as(usize, 8), save_trigger.fields.len);
    for (save_trigger.fields) |field| try expect(field.tooltip.len > 0);
}

fn setSlot(trigger: *SaveTrigger, slot: []const u8) void {
    @memcpy(trigger.slot[0..slot.len], slot);
    trigger.slot[slot.len] = 0;
    trigger.slot_len = @intCast(slot.len);
}

fn setTarget(row: *components.Reaction, target: []const u8) void {
    @memcpy(row.target[0..target.len], target);
    row.target_len = @intCast(target.len);
}
