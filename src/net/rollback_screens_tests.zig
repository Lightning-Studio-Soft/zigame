//! **A game's screens in a match that goes back** (docs/NETWORKING.md → "A menu
//! in a match"): one that the game showed in a tick that is taken back is not
//! up, one that it took down is, and one that a person opened or closed stays
//! as they left it. A screen may stop the world, so the match hangs on it.
const std = @import("std");
const components = @import("../components/mod.zig");
const ops_mod = @import("../ops/ops.zig");
const screen_ops = @import("../ops/screen_ops.zig");
const sim_harness = @import("sim_harness.zig");
const state_snapshot = @import("state_snapshot.zig");
const test_project = @import("test_project.zig");
const Driver = @import("driver.zig").Driver;

const Session = ops_mod.Session;
const StateSnapshot = state_snapshot.StateSnapshot;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const names = [_][]const u8{ "hud", "result", "menu", "options" };

/// A screen of one button. Its own rows count in the game how often they heard
/// that it came and that it went.
fn screen(comptime flags: []const u8) []const u8 {
    return
    \\{ "zigame_scene": 1, "entities": [
    \\  { "id": 0, "name": "Root", "parent": null, "components": { "Screen": {
    ++ flags ++
        \\ "reactions": [
        \\    { "on": "custom", "event": "screen_shown", "do": "add_to_variable", "target": "came", "value": "1" },
        \\    { "on": "custom", "event": "screen_hidden", "do": "add_to_variable", "target": "went", "value": "1" } ] } } },
        \\  { "id": 1, "name": "Go", "parent": 0, "components": { "Button": { "label": "Go" } } } ] }
    ;
}

const listed =
    \\"Variables": { "vars": [ { "name": "came" }, { "name": "went" } ] },
    \\"Screens": { "screens": [ { "name": "hud" }, { "name": "result" }, { "name": "menu" }, { "name": "options" } ] }
;

/// One machine of a rollback match, on its own: a test takes the saves.
const Game = struct {
    project: test_project.Created,
    session: *Session,

    fn open(script: []const u8) !Game {
        var project = try test_project.create();
        errdefer project.deinit();
        try test_project.writeFile(project.root, "ui/hud.json", screen("\"pauses_world\": false, \"captures_input\": false,"));
        for (names[1..]) |name| {
            var path: [32]u8 = undefined;
            try test_project.writeFile(project.root, try std.fmt.bufPrint(&path, "ui/{s}.json", .{name}), screen(""));
        }
        try test_project.writeFile(project.root, "scripts/game.lua", script);
        try test_project.writeFile(project.root, "scenes/one.json", "{ \"zigame_scene\": 1, \"entities\": [ { \"id\": 0, \"name\": \"Game\", \"parent\": null, \"components\": { \"Transform\": {}, \"Script\": { \"path\": \"scripts/game.lua\", \"runs_while_paused\": true }, " ++ listed ++ " } } ] }");
        try test_project.writeFile(project.root, "scenes/two.json", "{ \"zigame_scene\": 1, \"entities\": [ { \"id\": 0, \"name\": \"Next\", \"parent\": null, \"components\": { \"Transform\": {}, " ++ listed ++ " } } ] }");
        const session = try Session.open(allocator, std.testing.io, project.root);
        errdefer session.deinit();
        try session.ops().loadScene("scenes/one.json");
        try session.ops().setPlayState(.playing);
        return .{ .project = project, .session = session };
    }

    fn deinit(self: *Game) void {
        self.session.deinit();
        self.project.deinit();
    }

    fn save(self: *Game) !*StateSnapshot {
        return StateSnapshot.capture(allocator, self.session);
    }

    fn step(self: *Game, ticks: u32) !void {
        try self.session.ops().step(ticks);
    }

    fn variable(self: *Game, name: []const u8) f64 {
        const owner = components.variables_mod.owner(&self.session.world).?;
        return self.session.world.getComponent(owner, components.Variables).?.get(name).?.number;
    }

    /// Which of `names` are up, a letter each.
    fn up(self: *Game, buffer: *[names.len]u8) []const u8 {
        var count: usize = 0;
        for (names) |name| if (self.session.screens.isShown(name)) {
            buffer[count] = name[0];
            count += 1;
        };
        return buffer[0..count];
    }

    fn expectUp(self: *Game, wanted: []const u8) !void {
        var buffer: [names.len]u8 = undefined;
        try std.testing.expectEqualStrings(wanted, self.up(&buffer));
    }
};

test "what the game shows and takes down goes back with its tick, and what a person opens and closes does not" {
    var game = try Game.open("");
    defer game.deinit();
    const session = game.session;
    const person = session.ops();
    try session.showScreenNamed("hud", false);
    try person.showScreen(.{ .name = "menu" });
    const hud = session.screens.find("hud").?;
    const save = try game.save();
    defer save.destroy(session);

    // Since then the game took one down and showed another. The person closed theirs and opened another.
    try expect(session.hideScreenNamed("hud"));
    try session.showScreenNamed("result", false);
    try person.hideScreen(.{ .name = "menu" });
    try person.showScreen(.{ .name = "options" });
    const result = session.screens.find("result").?;
    try game.expectUp("ro");

    try save.restore(session);
    try game.expectUp("ho");
    try expectEqual(hud, session.screens.find("hud").?);
    // It stops the world no more. (The person's own does in a game of one.)
    try person.hideScreen(.{ .name = "options" });
    try expect(!screen_ops.stopsWorld(session));

    // The tick that shows it runs again: it is the same one.
    session.resimulating = true;
    try session.showScreenNamed("result", false);
    session.resimulating = false;
    try game.expectUp("hr");
    try expectEqual(result, session.screens.find("result").?);
    try expect(screen_ops.stopsWorld(session));

    // Taken back once more, and not shown again: with the next tick it is gone for good.
    try save.restore(session);
    try game.step(1);
    try game.expectUp("h");
    // The one the person closed waits for the save to go, and is not brought back by it.
    try expectEqual(@as(usize, 1), session.screens.aside.items.len);
    try expect(session.screens.aside.items[0].away == .closed);
}

test "a menu the game showed too is its person's alone again, and one that a save has is not destroyed" {
    var game = try Game.open("");
    defer game.deinit();
    const session = game.session;
    try session.ops().showScreen(.{ .name = "menu" });
    const before = try game.save();
    try session.showScreenNamed("menu", false);
    try expect(!session.screens.find("menu").?.own);
    const after = try game.save();
    try before.restore(session);
    try expect(session.screens.find("menu").?.own);
    try after.restore(session);
    try expect(!session.screens.find("menu").?.own);

    // The game takes it down, and the person opens it again: theirs gives way to the game's.
    try expect(session.hideScreenNamed("menu"));
    try session.ops().showScreen(.{ .name = "menu" });
    try after.restore(session);
    try expectEqual(@as(usize, 1), session.screens.shown().len);
    try expect(!session.screens.shown()[0].own);

    session.screens.clear();
    try expectEqual(@as(usize, 0), session.screens.shown().len);
    before.destroy(session);
    try expectEqual(@as(usize, 1), session.screens.aside.items.len);
    after.destroy(session);
    try expectEqual(@as(usize, 0), session.screens.aside.items.len);

    // Back to before the game showed one and then to after it: it is up, and nothing keeps it once both have gone.
    const none = try game.save();
    try session.showScreenNamed("result", false);
    const some = try game.save();
    try none.restore(session);
    try some.restore(session);
    try game.expectUp("r");
    none.destroy(session);
    some.destroy(session);
    try expect(session.hideScreenNamed("result"));
    try expectEqual(@as(usize, 0), session.screens.aside.items.len);
}

test "a screen's own rows hear of it once: again when it is up after all, and that it went when it never was" {
    var game = try Game.open("");
    defer game.deinit();
    const session = game.session;
    // Shown, and heard in the tick after.
    try session.showScreenNamed("result", false);
    try game.step(1);
    try expectEqual(@as(f64, 1), game.variable("came"));

    // Taken down on a wrong guess. Its rows did what they do when it goes, so they hear that it is there.
    const up = try game.save();
    try expect(session.hideScreenNamed("result"));
    try expectEqual(@as(f64, 1), game.variable("went"));
    try up.restore(session);
    try game.step(3);
    try expectEqual(@as(f64, 2), game.variable("came"));
    try expectEqual(@as(f64, 0), game.variable("went"));

    // Taken down in a tick that runs again, too: once, whichever run it was.
    try up.restore(session);
    session.resimulating = true;
    try expect(session.hideScreenNamed("result"));
    session.resimulating = false;
    try game.step(3);
    try expectEqual(@as(f64, 1), game.variable("went"));
    up.destroy(session);

    // Shown on a wrong guess, and heard. It goes, so what it began ends.
    const down = try game.save();
    defer down.destroy(session);
    try session.showScreenNamed("result", false);
    try game.step(2);
    const came = game.variable("came");
    try down.restore(session);
    try game.step(3);
    try expectEqual(@as(f64, 2), game.variable("went"));
    try expectEqual(@as(usize, 0), session.screens.aside.items.len);

    // Shown on a right one: the tick that shows it runs again, and nothing is heard twice.
    try down.restore(session);
    try session.showScreenNamed("result", false);
    try game.step(1);
    try expectEqual(came, game.variable("came"));
    try down.restore(session);
    session.resimulating = true;
    try session.showScreenNamed("result", false);
    try game.step(1);
    session.resimulating = false;
    try game.step(2);
    try expectEqual(came - 1, game.variable("came"));
}

test "a level that is loaded on a wrong guess gives back the screens it took down, a person's own menu too" {
    var game = try Game.open(
        \\local tick = 0
        \\function on_update(self)
        \\  tick = tick + 1
        \\  if tick == 1 then zigame.ui.show("hud") end
        \\  if tick == 6 then zigame.scene.load("scenes/two.json") end
        \\end
    );
    defer game.deinit();
    const session = game.session;
    try game.step(3);
    try session.ops().showScreen(.{ .name = "menu" });
    const own = session.screens.find("menu").?;
    const save = try game.save();
    defer save.destroy(session);
    try game.step(3);
    try std.testing.expectEqualStrings("scenes/two.json", session.scene_path.?);
    try game.expectUp("");
    // A level that goes takes its screens with it, and none of their rows is told.
    session.resumeGameAfterLoad();
    try game.step(2);
    try expectEqual(@as(f64, 0), game.variable("went"));

    try save.restore(session);
    try game.expectUp("hm");
    try expectEqual(own, session.screens.find("menu").?);
    try expect(own.own);
}

/// A screen of nothing.
fn bare(comptime flags: []const u8) []const u8 {
    return "{ \"zigame_scene\": 1, \"entities\": [ { \"id\": 0, \"name\": \"Root\", \"parent\": null, \"components\": { \"Screen\": {" ++ flags ++ "} } } ] }";
}

/// Two levels, each with a screen that stops the world as it begins: its
/// script, which goes on meanwhile, takes that down. Keys show and take down
/// another one, and go to the other level.
const round_script =
    \\local tick = 0
    \\function on_update(self)
    \\  tick = tick + 1
    \\  if tick == 12 then zigame.ui.hide("card") end
    \\  for slot = 1, tick > 12 and 2 or 0 do
    \\    local keys = zigame.input.player(slot)
    \\    if keys.pressed("jump") then zigame.ui.show("result") end
    \\    if keys.pressed("fire") then zigame.ui.hide("result") end
    \\    if keys.pressed("left") then zigame.scene.load(OTHER) end
    \\  end
    \\  self:set("Transform", { position = { x = zigame.ui.shown("result") and 1 or 0, y = zigame.ui.shown("card") and 1 or 0, z = tick } })
    \\end
;

fn round(comptime other: []const u8, comptime script: []const u8) [2][]const u8 {
    return .{
        "local OTHER = \"scenes/" ++ other ++ ".json\"\n" ++ round_script,
        "{ \"zigame_scene\": 1, \"entities\": [ " ++
            "{ \"id\": 0, \"name\": \"Game\", \"parent\": null, \"components\": { \"Transform\": {}, \"Script\": { \"path\": \"scripts/" ++ script ++ ".lua\", \"runs_while_paused\": true }, \"Screens\": { \"screens\": [ { \"name\": \"card\", \"show_on_start\": true }, { \"name\": \"result\" } ] } } }, " ++
            "{ \"id\": 1, \"name\": \"Clock\", \"parent\": null, \"components\": { \"Transform\": {}, \"Mover\": { \"mode\": \"rotate\", \"degrees_per_second\": 45 } } } ] }",
    };
}

/// What was up at each machine after its last frame, and how often one was seen.
const Seen = struct {
    last: [2][2]bool = @splat(@splat(false)),
    cards: usize = 0,
    results: usize = 0,

    fn watch(ctx: *anyopaque, slot: u8, _: u64, session: *Session, _: *Driver) void {
        const self: *Seen = @ptrCast(@alignCast(ctx));
        // As the program a game runs in does (`startGame`, and `runWindowed` after a frame).
        if (!screen_ops.isGame(session)) {
            const path = session.scene_path.?;
            @memcpy(session.started_scene[0..path.len], path);
            session.started_scene_len = path.len;
        }
        if (session.play_state != .playing) session.resumeGameAfterLoad();
        const now = [2]bool{ session.screens.isShown("card"), session.screens.isShown("result") };
        self.last[slot - 1] = now;
        self.cards += @intFromBool(now[0]);
        self.results += @intFromBool(now[1]);
    }
};

test "a rollback match stays in sync while its players' keys show, take down and begin levels with screens that stop the world" {
    var project = try test_project.create();
    defer project.deinit();
    const one = comptime round("two", "one");
    const two = comptime round("one", "two");
    try test_project.writeFile(project.root, "scripts/one.lua", one[0]);
    try test_project.writeFile(project.root, "scenes/one.json", one[1]);
    try test_project.writeFile(project.root, "scripts/two.lua", two[0]);
    try test_project.writeFile(project.root, "scenes/two.json", two[1]);
    // The card takes the keys as well. The other leaves them, or nothing would take it down.
    try test_project.writeFile(project.root, "ui/card.json", bare(""));
    try test_project.writeFile(project.root, "ui/result.json", bare("\"captures_input\": false"));
    for ([_]u64{ 1, 2, 3 }) |seed| {
        var seen = Seen{};
        var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
            .model = .rollback,
            .scene = "scenes/one.json",
            .ticks = 400,
            .digest_interval = 5,
            .conditions = .{ .latency_ms = 90, .jitter_ms = 40, .loss_percent = 10 },
            .input_rate = 0.2,
            .seed = seed,
            .watch = .{ .ctx = &seen, .call = Seen.watch },
        });
        defer report.deinit(allocator);
        std.debug.print("a match with screens, seed {d}: a card up in {d} frames, a result in {d}, {d} ticks run again, in sync {}\n", .{ seed, seen.cards, seen.results, report.peers[0].resimulated, report.in_sync });
        try expect(report.peers[0].resimulated > 50 and seen.cards > 20 and seen.results > 20);
        try expect(report.in_sync);
        try expectEqual(seen.last[0], seen.last[1]);
    }
}
