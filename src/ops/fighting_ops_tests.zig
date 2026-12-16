//! **A fight through the Session's doors** (docs/FIGHTING.md → "In a scene"):
//! a project with two `Fighter`s and a `FightStage`, played, driven by
//! `inject_input` and `step`, read back through `events` — the loop the agent
//! and a play test use — and put back by Stop.
const std = @import("std");
const ops_mod = @import("ops.zig");
const api = @import("api.zig");
const fighter_mod = @import("../components/fighter.zig");
const stage_mod = @import("../components/fight_stage.zig");
const match_mod = @import("../fighting/match.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;

const rei_json = @embedFile("../fighting/fixtures/rei.moves.json");

const Fight = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    first: u32,
    second: u32,
    stage: u32,

    fn init() !Fight {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "fight" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "Fight", .{ .git = false });
        try project.writeFile("assets/fighters/rei.moves.json", rei_json);
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const ops = session.ops();
        try ops.setInputMap(.{ .action = "light", .keys = &.{"J"} });
        try ops.setInputMap(.{ .action = "p2_light", .keys = &.{"Keypad 1"} });
        const fighter_json = "{\"Transform\":{},\"Fighter\":{\"moveset\":\"assets/fighters/rei.moves.json\",\"player\":1}}";
        const first = try ops.spawn(.{ .name = "Rei", .components_json = fighter_json });
        const second = try ops.spawn(.{ .name = "Kai", .components_json = "{\"Transform\":{},\"Fighter\":{\"moveset\":\"assets/fighters/rei.moves.json\",\"player\":2,\"input_prefix\":\"p2_\"}}" });
        var stage_json: [256]u8 = undefined;
        const stage_text = try std.fmt.bufPrint(&stage_json, "{{\"Transform\":{{}},\"FightStage\":{{\"fighter_a\":{d},\"fighter_b\":{d},\"start_distance\":0.7,\"intro_frames\":5}}}}", .{ first, second });
        const stage = try ops.spawn(.{ .name = "Stage", .components_json = stage_text });
        try ops.saveScene("scenes/main.json");
        return .{ .tmp = tmp, .root = root, .session = session, .first = first, .second = second, .stage = stage };
    }

    fn deinit(self: *Fight) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn fighter(self: *Fight, entity: u32) *const fighter_mod.Fighter {
        return self.session.world.getComponent(entity, fighter_mod.Fighter).?;
    }

    /// The `fight` rows in the trace, as `events` answers them.
    fn fightRows(self: *Fight) ![]api.EventRecord {
        return self.session.ops().events(allocator, .{ .kind = "fight" });
    }
};

test "inject_input and step drive a fight, and the trace names the hit" {
    var fight = try Fight.init();
    defer fight.deinit();
    const ops = fight.session.ops();
    try ops.setPlayState(.playing);
    try ops.step(8);
    try std.testing.expectEqual(stage_mod.Phase.fight, fight.session.world.getComponent(fight.stage, stage_mod.FightStage).?.phase);
    try std.testing.expectEqual(@as(i32, 1000), fight.fighter(fight.second).health);
    try ops.injectInput(.{ .kind = .action, .name = "light", .phase = .press });
    try ops.step(10);
    try std.testing.expectEqual(@as(i32, 970), fight.fighter(fight.second).health);
    try std.testing.expectEqual(match_mod.Action.hitstun, fight.fighter(fight.second).action);

    const rows = try fight.fightRows();
    defer Session.freeEventRecords(allocator, rows);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualStrings("Rei", rows[0].entity_name);
    try std.testing.expect(std.mem.indexOf(u8, rows[0].detail_json, "\"kind\":\"hit\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rows[0].detail_json, "\"move\":\"5L\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rows[0].detail_json, "\"damage\":30") != null);
}

test "player two's prefixed action drives the other fighter" {
    var fight = try Fight.init();
    defer fight.deinit();
    const ops = fight.session.ops();
    try ops.setPlayState(.playing);
    try ops.step(8);
    try ops.injectInput(.{ .kind = .action, .name = "p2_light", .phase = .press });
    try ops.step(10);
    try std.testing.expectEqual(@as(i32, 970), fight.fighter(fight.first).health);
    try std.testing.expectEqual(@as(i32, 1000), fight.fighter(fight.second).health);
}

test "player two's own slot drives the second fighter: inject_input with player 2" {
    var fight = try Fight.init();
    defer fight.deinit();
    const ops = fight.session.ops();
    try ops.setPlayState(.playing);
    try ops.step(8);
    try ops.injectInput(.{ .kind = .action, .name = "light", .phase = .press, .player = 2 });
    try ops.step(10);
    try std.testing.expectEqual(@as(i32, 970), fight.fighter(fight.first).health);
    try std.testing.expectEqual(@as(i32, 1000), fight.fighter(fight.second).health);
}

test "Stop puts the fight back as the scene had it" {
    var fight = try Fight.init();
    defer fight.deinit();
    const ops = fight.session.ops();
    const before = fight.session.stateDigest();
    try ops.setPlayState(.playing);
    try ops.step(8);
    try ops.injectInput(.{ .kind = .action, .name = "light", .phase = .press });
    try ops.step(10);
    try std.testing.expect(fight.fighter(fight.second).ready);
    try ops.setPlayState(.stopped);
    try std.testing.expect(!fight.fighter(fight.second).ready);
    try std.testing.expectEqual(before, fight.session.stateDigest());
}

test "two Sessions fed the same inputs fight to the same digest" {
    var digests: [2]u64 = undefined;
    for (&digests) |*digest| {
        var fight = try Fight.init();
        defer fight.deinit();
        const ops = fight.session.ops();
        try ops.setPlayState(.playing);
        for (0..120) |frame| {
            if (frame % 17 == 8) try ops.injectInput(.{ .kind = .action, .name = "light", .phase = .press });
            if (frame % 23 == 11) try ops.injectInput(.{ .kind = .action, .name = "p2_light", .phase = .press });
            try ops.step(1);
        }
        digest.* = fight.session.stateDigest();
        try std.testing.expect(fight.fighter(fight.first).health < 1000 or fight.fighter(fight.second).health < 1000);
    }
    try std.testing.expectEqual(digests[0], digests[1]);
}

test "fighter_frames reports every move from the file and measured, and they agree" {
    var fight = try Fight.init();
    defer fight.deinit();
    const result = try fight.session.ops().fighterFrames(allocator, .{ .path = "assets/fighters/rei.moves.json" });
    defer Session.freeFighterFrames(allocator, result);
    try std.testing.expectEqualStrings("Rei", result.name);
    try std.testing.expectEqual(@as(usize, 11), result.moves.len);
    for (result.moves) |move| {
        errdefer std.debug.print("{s} disagrees\n", .{move.name});
        try std.testing.expect(move.agrees);
    }
    const jab = result.moves[0];
    try std.testing.expectEqualStrings("5L", jab.name);
    try std.testing.expectEqualStrings("L", jab.command);
    try std.testing.expectEqual(@as(u16, 5), jab.startup);
    try std.testing.expectEqual(@as(u16, 5), jab.measured_startup);
    try std.testing.expectEqual(@as(i32, 3), jab.on_hit);
    try std.testing.expectEqual(@as(i32, -1), jab.on_block);

    const one = try fight.session.ops().fighterFrames(allocator, .{ .path = "assets/fighters/rei.moves.json", .move = "Rising Blade" });
    defer Session.freeFighterFrames(allocator, one);
    try std.testing.expectEqual(@as(usize, 1), one.moves.len);
    try std.testing.expectEqualStrings("623H", one.moves[0].command);
    try std.testing.expectEqualStrings("special", one.moves[0].level);
}

test "fighter_frames refuses a missing file or move, and a broken moveset" {
    var fight = try Fight.init();
    defer fight.deinit();
    const ops = fight.session.ops();
    try std.testing.expectError(error.NotFound, ops.fighterFrames(allocator, .{ .path = "assets/fighters/gone.moves.json" }));
    try std.testing.expectError(error.NotFound, ops.fighterFrames(allocator, .{ .path = "../outside.moves.json" }));
    try std.testing.expectError(error.NotFound, ops.fighterFrames(allocator, .{ .path = "assets/fighters/rei.moves.json", .move = "Hadouken" }));
    try fight.session.project.writeFile("assets/fighters/bad.moves.json", "{\"moves\": [{\"name\": \"x\"}]}");
    try std.testing.expectError(error.InvalidJson, ops.fighterFrames(allocator, .{ .path = "assets/fighters/bad.moves.json" }));
}

// Run 8: three sets of eight fighter actions and the menu's filled the 32 the
// engine held, so the agent deleted the engine's `ui_join_start` and turned the
// join screen off.
test "a map of 54 actions: set_input_map takes 32 more, the file loads whole, and the last set drives a fighter" {
    var fight = try Fight.init();
    defer fight.deinit();
    const ops = fight.session.ops();
    const before = fight.session.input_map.slice().len;
    const sets = [_][]const u8{ "p1_", "k1_", "p3_", "k2_" };
    const verbs = [_][]const u8{ "left", "right", "up", "down", "light", "medium", "heavy", "special" };
    var name: [32]u8 = undefined;
    var key: [16]u8 = undefined;
    for (sets, 0..) |set, set_index| {
        for (verbs, 0..) |verb, verb_index| {
            const key_name = try std.fmt.bufPrint(&key, "Key {d}", .{set_index * verbs.len + verb_index});
            try ops.setInputMap(.{ .action = try std.fmt.bufPrint(&name, "{s}{s}", .{ set, verb }), .keys = &.{key_name} });
        }
    }
    // The file holds them all, beside the defaults, the menu's and the join screen's.
    fight.session.reloadInputMap();
    try std.testing.expectEqual(before + 32, fight.session.input_map.slice().len);
    try std.testing.expectEqual(@as(usize, 54), before + 32);
    try std.testing.expect(fight.session.input_map.find("ui_join_start") != null);

    // Kai answers to the last set: `k2_light` is "Key 28".
    fight.session.world.getComponentMut(fight.second, fighter_mod.Fighter).?.setInputPrefix("k2_");
    try ops.setPlayState(.playing);
    try ops.step(8);
    try ops.injectInput(.{ .kind = .key, .name = "Key 28", .phase = .press });
    try ops.step(10);
    try std.testing.expectEqual(@as(i32, 970), fight.fighter(fight.first).health);
}
