const std = @import("std");
const fighter_mod = @import("fighter.zig");
const stage_mod = @import("fight_stage.zig");

test "a Fighter defaults to player one with no moveset, turning its model" {
    const fighter: fighter_mod.Fighter = .{};
    try std.testing.expectEqual(@as(u8, 1), fighter.player);
    try std.testing.expectEqualStrings("", fighter.movesetPath());
    try std.testing.expect(fighter.turn_model);
    try std.testing.expect(!fighter.ready);
}

test "the moveset and prefix setters cut to capacity and keep the terminator" {
    var fighter: fighter_mod.Fighter = .{};
    fighter.setMoveset("assets/fighters/rei.moves.json");
    try std.testing.expectEqualStrings("assets/fighters/rei.moves.json", fighter.movesetPath());
    const long = "pppppppppppppppppppppppppppppppppppppppp";
    fighter.setInputPrefix(long);
    try std.testing.expectEqual(fighter_mod.prefix_capacity - 1, fighter.inputPrefix().len);
    try std.testing.expectEqual(@as(u8, 0), fighter.input_prefix[fighter_mod.prefix_capacity - 1]);
}

test "the live fields and the authoring fields are described; the simulation state is not" {
    var names: [16][]const u8 = undefined;
    for (fighter_mod.meta.fields, 0..) |field, index| names[index] = field.name;
    const described = names[0..fighter_mod.meta.fields.len];
    for ([_][]const u8{ "moveset", "player", "input_prefix", "turn_model", "health", "meter", "combo", "action" }) |name| {
        var found = false;
        for (described) |candidate| found = found or std.mem.eql(u8, candidate, name);
        try std.testing.expect(found);
    }
    for (described) |name| {
        try std.testing.expect(!std.mem.eql(u8, name, "state"));
        try std.testing.expect(!std.mem.eql(u8, name, "input"));
    }
}

test "a FightStage defaults to a 99-second, best-of-three round at the intro" {
    const stage: stage_mod.FightStage = .{};
    try std.testing.expectEqual(@as(u16, 99), stage.round_seconds);
    try std.testing.expectEqual(@as(u8, 2), stage.rounds_to_win);
    try std.testing.expectEqual(stage_mod.Phase.intro, stage.phase);
    try std.testing.expectEqual(@as(usize, 17), stage_mod.meta.fields.len);
    try std.testing.expect(!stage.training);
    try std.testing.expectEqual(stage_mod.DummyMode.player, stage.dummy);
}
