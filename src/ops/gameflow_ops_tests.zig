//! **Levels, progress and the player's options, through a real Session**
//! (docs/PROJECT_FORMAT.md -> "Levels and progression").
//!
//! A game of three levels under a start scene that holds the `Levels` list, the
//! `Screens`, the `Variables` and a camera; each level a scene with one marker
//! entity. Driven the way a game host drives it — `startGame`, `tick`, the
//! requests a row or a script makes — and read back through the ops.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const components = @import("../components/mod.zig");
const reactions = @import("../components/reactions.zig");
const progress_mod = @import("../save/progress.zig");
const events_mod = @import("../harness/events.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The start scene: the game's singletons and a menu camera.
pub const main_scene =
    \\{"zigame_scene": 1, "entities": [
    \\  {"id": 0, "name": "Menu Camera", "parent": null, "components": {"Transform": {}, "Camera": {"priority": 0}}},
    \\  {"id": 1, "name": "Game", "parent": null, "components": {
    \\    "Variables": {"vars": [
    \\      {"name": "coins", "kind": "number", "number": 0, "description": "Coins this level"},
    \\      {"name": "lives", "kind": "number", "number": 3, "description": "Lives left"}]},
    \\    "Screens": {"pause_screen": "pause", "screens": [
    \\      {"name": "title", "path": "ui/title.json", "show_on_start": true},
    \\      {"name": "hud", "path": "ui/hud.json"},
    \\      {"name": "pause", "path": "ui/pause.json"},
    \\      {"name": "level_complete", "path": "ui/level_complete.json"},
    \\      {"name": "the_end", "path": "ui/the_end.json"},
    \\      {"name": "levels", "path": "ui/levels.json"},
    \\      {"name": "options", "path": "ui/options.json"},
    \\      {"name": "credits", "path": "ui/credits.json"}]},
    \\    "Levels": {"levels": [
    \\      {"name": "Meadow", "scene": "scenes/level1.json"},
    \\      {"name": "Canyon", "scene": "scenes/level2.json"},
    \\      {"name": "Summit", "scene": "scenes/level3.json"}],
    \\      "score_variable": "coins", "finished_screen": "the_end",
    \\      "reactions": [{"on": "custom", "event": "level_started", "do": "set_variable", "target": "coins", "value": "0"}]}}}
    \\]}
;

/// One level: a marker to find it by, and its own camera above the menu's.
pub fn levelScene(comptime name: []const u8) []const u8 {
    return "{\"zigame_scene\": 1, \"entities\": [" ++
        "{\"id\": 0, \"name\": \"" ++ name ++ "\", \"parent\": null, \"components\": {\"Transform\": {}}}," ++
        "{\"id\": 1, \"name\": \"" ++ name ++ " Camera\", \"parent\": null, \"components\": {\"Transform\": {}, \"Camera\": {\"priority\": 1}}}" ++
        "]}";
}

/// A screen with a root of this name and its flags.
pub fn screenFile(comptime name: []const u8, comptime flags: []const u8) []const u8 {
    return "{\"zigame_scene\": 1, \"entities\": [{\"id\": 0, \"name\": \"" ++ name ++ "\", \"parent\": null, \"components\": {\"Screen\": {\"name\": \"" ++ name ++ "\"" ++ flags ++ "}}}]}";
}

pub const Game = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    pub fn open() !*Game {
        const self = try allocator.create(Game);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "Levels", .{ .git = false });
        {
            defer project.deinit();
            try project.writeFile("scenes/main.json", main_scene);
            try project.writeFile("scenes/level1.json", levelScene("Meadow Marker"));
            try project.writeFile("scenes/level2.json", levelScene("Canyon Marker"));
            try project.writeFile("scenes/level3.json", levelScene("Summit Marker"));
            try project.writeFile("ui/title.json", screenFile("title", ""));
            try project.writeFile("ui/hud.json", screenFile("hud", ", \"pauses_world\": false, \"captures_input\": false"));
            try project.writeFile("ui/pause.json", screenFile("pause", ""));
            try project.writeFile("ui/level_complete.json", screenFile("level_complete", ""));
            try project.writeFile("ui/the_end.json", screenFile("the_end", ""));
            try project.writeFile("ui/levels.json",
                \\{"zigame_scene": 1, "entities": [
                \\  {"id": 0, "name": "Screen", "parent": null, "components": {"Screen": {"name": "levels", "order": 300}}},
                \\  {"id": 1, "name": "List", "parent": 0, "components": {"LevelSelect": {}}}]}
            );
            try project.writeFile("ui/options.json",
                \\{"zigame_scene": 1, "entities": [
                \\  {"id": 0, "name": "Screen", "parent": null, "components": {"Screen": {"name": "options", "order": 300}}},
                \\  {"id": 1, "name": "Music", "parent": 0, "components": {"Setting": {"setting": "volume.music", "label": "Music"}}},
                \\  {"id": 2, "name": "Fullscreen", "parent": 0, "components": {"Setting": {"setting": "fullscreen", "label": "Full screen", "offset": [0, 120]}}},
                \\  {"id": 3, "name": "Render scale", "parent": 0, "components": {"Setting": {"setting": "render_scale", "label": "Render scale", "offset": [0, 240]}}},
                \\  {"id": 4, "name": "Frame rate", "parent": 0, "components": {"Setting": {"setting": "frame_rate", "label": "Frame rate", "offset": [0, 360]}}}]}
            );
            try project.writeFile("ui/credits.json",
                \\{"zigame_scene": 1, "entities": [
                \\  {"id": 0, "name": "Screen", "parent": null, "components": {"Screen": {"name": "credits", "order": 300}}},
                \\  {"id": 1, "name": "List", "parent": 0, "components": {"Credits": {}}}]}
            );
            try project.writeFile("credits.json",
                \\{"credits": [{"path": "assets/coin.wav", "title": "Coin", "author": "Ada", "license": "CC0-1.0"},
                \\             {"path": "assets/fox.glb", "title": "Fox", "author": "PixelMannen", "license": "CC-BY-4.0", "attribution": "Fox by PixelMannen, CC BY 4.0"}]}
            );
        }
        self.* = .{ .tmp = tmp, .root = root, .session = undefined };
        self.session = try self.reopen();
        return self;
    }

    /// A fresh Session on the same project: what quitting and launching
    /// again is.
    pub fn reopen(self: *Game) !*Session {
        const session = try Session.open(allocator, std.testing.io, self.root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        session.ui_width = 1280;
        session.ui_height = 720;
        try session.startGame();
        return session;
    }

    pub fn close(self: *Game) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    pub fn frames(self: *Game, count: usize) void {
        for (0..count) |_| self.session.tick(Session.fixed_dt);
    }

    /// Ask for a level change the way a row does, and let the frame end.
    pub fn request(self: *Game, verb: reactions.LevelRequest.Verb, target: []const u8) void {
        gameflow_ops.queue(self.session, reactions.LevelRequest.init(verb, target));
        self.frames(1);
    }

    pub fn loaded(self: *Game, scene: []const u8) bool {
        return self.session.scene_set.indexOf(scene) != null;
    }

    pub fn shown(self: *Game, screen: []const u8) bool {
        return self.session.screens.isShown(screen);
    }

    pub fn levelRows(self: *Game, action: []const u8) usize {
        var records: [64]events_mod.Record = undefined;
        var count: usize = 0;
        for (self.session.event_log.collect(.{ .kind = .level, .max = 64 }, &records)) |*record| {
            var needle: [64]u8 = undefined;
            const text = std.fmt.bufPrint(&needle, "\"action\":\"{s}\"", .{action}) catch continue;
            if (std.mem.indexOf(u8, record.detail(), text) != null) count += 1;
        }
        return count;
    }

    pub fn progressFile(self: *Game) ?[]u8 {
        const path = std.fs.path.join(allocator, &.{ self.root, "saves", progress_mod.file_name }) catch return null;
        defer allocator.free(path);
        return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(1 << 20)) catch null;
    }

    pub fn binding(self: *Game, name: []const u8) []const u8 {
        const State = struct {
            var buffer: [64]u8 = undefined;
        };
        return gameflow_ops.bindingValue(self.session, name, &State.buffer) orelse "<none>";
    }
};

test "a level start loads it under the start scene, takes the menus down and puts the HUD up" {
    const game = try Game.open();
    defer game.close();
    try expect(game.shown("title"));
    try expect(!game.loaded("scenes/level1.json"));

    // An empty target is "continue": with nothing earned, the first level.
    game.request(.start, "");
    try expect(game.loaded("scenes/level1.json"));
    try expectEqual(@as(?u8, 0), game.session.gameflow.current);
    try expect(!game.shown("title"));
    try expect(game.shown("hud"));
    try expectEqual(@as(usize, 1), game.levelRows("start"));
    try expect(components.levels_mod.find(&game.session.world) != null);
    try expectEqualStrings("Meadow", game.binding("level.name"));
    try expectEqualStrings("1", game.binding("level.number"));
    try expectEqualStrings("3", game.binding("level.count"));
    try expectEqualStrings("Canyon", game.binding("level.next"));
    // The level is played, still: the HUD does not pause it.
    try expectEqual(api.PlayState.playing, game.session.play_state);
}

test "level_started reaches the Levels list's own rows: a level starts with no coins" {
    const game = try Game.open();
    defer game.close();
    game.request(.start, "Meadow");
    _ = components.variables_mod.setNumber(&game.session.world, "coins", 7);
    game.frames(1);
    // The row runs on the frame after the start (the event is the next
    // frame's) — set it again and restart, which runs the row once more.
    game.request(.start, "current");
    game.frames(2);
    try expectEqual(@as(?f64, 0), components.variables_mod.getNumber(&game.session.world, "coins"));
}

test "a completion records the time and the score, opens the next level, writes the file and shows the complete screen" {
    const game = try Game.open();
    defer game.close();
    game.request(.start, "1");
    game.frames(30);
    _ = components.variables_mod.setNumber(&game.session.world, "coins", 5);
    game.request(.complete, "");

    try expect(game.shown("level_complete"));
    try expect(game.session.gameflow.finished);
    const record = game.session.gameflow.progress.level("scenes/level1.json").?;
    try expect(record.completed);
    // 31 stepped frames: the one the start was performed at the end of does
    // not count, every frame after it does, up to the one that completed.
    try std.testing.expectApproxEqAbs(@as(f64, 31.0 / 60.0), record.best_time.?, 1e-4);
    try expectEqual(@as(?f64, 5), record.best_score);
    try expectEqual(@as(usize, 1), game.levelRows("complete"));

    const file = game.progressFile() orelse return error.TestUnexpectedResult;
    defer allocator.free(file);
    try expect(std.mem.indexOf(u8, file, "\"scene\": \"scenes/level1.json\"") != null);
    try expect(std.mem.indexOf(u8, file, "\"best_score\": 5") != null);

    // The complete screen pauses nothing by itself here (the fixture's flags
    // are the defaults: it does), so the clock stands still either way.
    const time_after = game.session.gameflow.time;
    game.frames(10);
    try expectEqual(time_after, game.session.gameflow.time);
    try expectEqualStrings("0:00", game.binding("level.time"));
    try expectEqualStrings("0:00", game.binding("level.best_time"));
    try expectEqualStrings("5", game.binding("level.best_score"));

    // Next: level 2, open now.
    game.request(.start, "next");
    try expect(!game.loaded("scenes/level1.json"));
    try expect(game.loaded("scenes/level2.json"));
    try expect(!game.shown("level_complete"));
    try expectEqualStrings("Canyon", game.binding("level.name"));
}

test "a locked level is refused, and next from the last level goes back to the menu" {
    const game = try Game.open();
    defer game.close();
    game.request(.start, "Summit");
    try expect(!game.loaded("scenes/level3.json"));
    try expectEqual(@as(?u8, null), game.session.gameflow.current);
    try std.testing.expectError(error.InvalidField, game.session.ops().startLevel("3"));
    try std.testing.expectError(error.NotFound, game.session.ops().startLevel("Desert"));

    // Earn the first two, then the last one is open.
    for ([_][]const u8{ "1", "2" }) |level| {
        game.request(.start, level);
        game.request(.complete, "");
    }
    game.request(.start, "3");
    try expect(game.loaded("scenes/level3.json"));
    game.request(.complete, "");
    // The last level shows the finished screen, not the complete one.
    try expect(game.shown("the_end"));
    try expect(!game.shown("level_complete"));
    game.request(.start, "next");
    try expectEqual(@as(?u8, null), game.session.gameflow.current);
    try expect(!game.loaded("scenes/level3.json"));
    try expect(game.shown("title"));
    try expect(!game.shown("the_end"));
    try expect(!game.shown("hud"));
}

test "leaving a level unloads it, takes every screen down and shows the menu" {
    const game = try Game.open();
    defer game.close();
    game.request(.start, "");
    try game.session.showScreenNamed("pause", false);
    try expect(game.shown("pause"));
    game.request(.leave, "");
    try expect(!game.loaded("scenes/level1.json"));
    try expect(!game.shown("pause"));
    try expect(!game.shown("hud"));
    try expect(game.shown("title"));
    try expectEqual(@as(?u8, null), game.session.gameflow.current);
    try expectEqual(@as(usize, 1), game.levelRows("leave"));
    try expectEqualStrings("", game.binding("level.name"));
}

test "progress survives quitting: a new Session continues where the player left off" {
    const game = try Game.open();
    defer game.close();
    game.request(.start, "");
    game.request(.complete, "");
    game.session.deinit();
    game.session = try game.reopen();

    const progress = gameflow_ops.progressOf(game.session);
    try expect(progress.completed("scenes/level1.json"));
    game.request(.start, "");
    try expect(game.loaded("scenes/level2.json"));

    const json = try game.session.ops().getProgress(allocator);
    defer allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    const levels = parsed.value.object.get("levels").?.array.items;
    try expectEqual(@as(usize, 3), levels.len);
    try expect(levels[0].object.get("completed").?.bool);
    try expect(levels[1].object.get("unlocked").?.bool);
    try expect(!levels[2].object.get("unlocked").?.bool);
    try expectEqual(@as(i64, 2), parsed.value.object.get("current").?.integer);

    // Reset: a first launch again, and the file is gone.
    try game.session.ops().resetProgress();
    try expect(!gameflow_ops.progressOf(game.session).completed("scenes/level1.json"));
    try expect(game.progressFile() == null);
}

test "progress a newer zigame kept: the play goes on from nothing earned, and the file stays as it is" {
    const game = try Game.open();
    defer game.close();
    const kept = "{\"zigame_progress\": 2, \"levels\": [{\"scene\": \"scenes/level1.json\", \"stars\": 3}, {\"scene\": \"scenes/level2.json\", \"stars\": 1}]}";
    try game.session.project.writeFile("saves/progress.json", kept);
    game.session.deinit();
    game.session = try game.reopen();

    // A level is won and an option chosen: both hold for as long as it runs.
    game.request(.start, "scenes/level1.json");
    game.request(.complete, "");
    gameflow_ops.setFullscreen(game.session, true);
    game.request(.start, "scenes/level2.json");
    try expect(game.loaded("scenes/level2.json"));
    const progress = gameflow_ops.progressOf(game.session);
    try expect(progress.completed("scenes/level1.json"));
    try expectEqual(@as(?bool, true), progress.fullscreen);

    const file = game.progressFile() orelse return error.TestUnexpectedResult;
    defer allocator.free(file);
    try expectEqualStrings(kept, file);
    // With that file out of the way, what was earned meanwhile is kept.
    const path = try std.fs.path.join(allocator, &.{ game.root, "saves", "progress.json" });
    defer allocator.free(path);
    try std.Io.Dir.cwd().deleteFile(std.testing.io, path);
    game.request(.complete, "");
    const own = game.progressFile() orelse return error.TestUnexpectedResult;
    defer allocator.free(own);
    const read = try progress_mod.parse(allocator, own);
    try expect(read.completed("scenes/level1.json"));
    try expect(read.completed("scenes/level2.json"));
}

test "a pause does not count towards the level's time" {
    const game = try Game.open();
    defer game.close();
    game.request(.start, "");
    game.frames(20);
    const before = game.session.gameflow.time;
    try game.session.showScreenNamed("pause", false);
    game.frames(60);
    try expectEqual(before, game.session.gameflow.time);
    _ = game.session.hideScreenNamed("pause");
    game.frames(6);
    try std.testing.expectApproxEqAbs(before + 6.0 / 60.0, game.session.gameflow.time, 1e-4);
}

test "Stop forgets the level being played and keeps the progress" {
    const game = try Game.open();
    defer game.close();
    game.request(.start, "");
    game.request(.complete, "");
    try game.session.ops().setPlayState(.stopped);
    try expectEqual(@as(?u8, null), game.session.gameflow.current);
    try expect(gameflow_ops.progressOf(game.session).completed("scenes/level1.json"));
}

test "a script starts, completes and lists levels through zigame.levels" {
    const game = try Game.open();
    defer game.close();
    var out = try game.session.ops().runLua(allocator, .{ .source = "return zigame.levels.start(2)" });
    out.deinit();
    game.frames(1);
    // Level 2 is locked: nothing loads.
    try expectEqual(@as(?u8, null), game.session.gameflow.current);
    out = try game.session.ops().runLua(allocator, .{ .source = "return zigame.levels.start()" });
    out.deinit();
    game.frames(1);
    try expectEqual(@as(?u8, 0), game.session.gameflow.current);
    out = try game.session.ops().runLua(allocator, .{ .source = "return zigame.levels.complete()" });
    out.deinit();
    game.frames(1);
    try expect(game.session.gameflow.finished);
    out = try game.session.ops().runLua(allocator, .{ .source = "local list = zigame.levels.list(); return list[2].unlocked and not list[3].unlocked and list[1].completed and zigame.levels.current().name == 'Meadow'" });
    defer out.deinit();
    try expectEqualStrings("true", out.value_json);
}

test "a volume the player sets plays at once and is kept; the game starts with it" {
    const game = try Game.open();
    defer game.close();
    try expect(gameflow_ops.setVolume(game.session, "music", 0.4));
    try expect(!gameflow_ops.setVolume(game.session, "no_such_bus", 0.4));
    const buses = try game.session.ops().getBuses(allocator);
    defer Session.freeBuses(allocator, buses);
    for (buses) |bus| {
        if (std.mem.eql(u8, bus.name, "music")) try std.testing.expectApproxEqAbs(@as(f32, 0.4), bus.volume, 1e-6);
    }
    gameflow_ops.setFullscreen(game.session, true);

    game.session.deinit();
    game.session = try game.reopen();
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), gameflow_ops.volumeShare(game.session, "music"), 1e-6);
    const again = try game.session.ops().getBuses(allocator);
    defer Session.freeBuses(allocator, again);
    for (again) |bus| {
        if (std.mem.eql(u8, bus.name, "music")) try std.testing.expectApproxEqAbs(@as(f32, 0.4), bus.volume, 1e-6);
    }
    try expect(gameflow_ops.fullscreen(game.session));
}

test "a volume the player sets in a tick of a rollback match stands when the tick is taken back; a script's goes with it" {
    const game = try Game.open();
    defer game.close();
    const session = game.session;
    const sound = session.audio.?;
    const starts = sound.busVolume("sfx").?;
    defer sound.endMatch();
    sound.beginTick(0);
    try expect(gameflow_ops.moveVolume(session, "music", 0.4));
    try expect(sound.setBusVolume("sfx", 0.1));
    sound.endTick(&session.world);
    sound.goBack(0, &session.world);
    // The rows of a screen leave the player's options alone in a tick that runs again.
    sound.beginTick(0);
    sound.endTick(&session.world);
    sound.caughtUp();
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), sound.busVolume("music").?, 1e-6);
    try std.testing.expectEqual(starts, sound.busVolume("sfx").?);
}

test "a play test plays from no progress and leaves the player's alone" {
    const game = try Game.open();
    defer game.close();
    // The player has earned level 1.
    game.request(.start, "");
    game.request(.complete, "");
    try game.session.ops().setPlayState(.stopped);
    {
        var project = try Project.open(allocator, game.root);
        defer project.deinit();
        try project.writeFile("tests/levels.lua",
            \\test("a fresh player starts at the first level", function(t)
            \\  t.load("scenes/main.json")
            \\  t.start_game()
            \\  local progress = t.progress()
            \\  t.expect(not progress.levels[1].completed, "a play test starts with nothing earned")
            \\  t.expect(not progress.levels[2].unlocked, "so the second level is locked")
            \\  t.expect(t.screen("title") ~= nil, "the game starts at its title")
            \\end)
        );
    }
    const before = game.progressFile() orelse return error.TestUnexpectedResult;
    defer allocator.free(before);
    const result = try game.session.ops().runTests(allocator, .{});
    defer Session.freeTestRunResult(allocator, result);
    try expectEqual(@as(u32, 1), result.passed);
    // The player's file and the session's copy are as they were.
    const after = game.progressFile() orelse return error.TestUnexpectedResult;
    defer allocator.free(after);
    try expectEqualStrings(before, after);
    try expect(gameflow_ops.progressOf(game.session).completed("scenes/level1.json"));
    try expect(!game.session.gameflow.scratch);
}

test "check: a Levels list naming a missing scene, a duplicate and an unknown score variable are errors" {
    const game = try Game.open();
    defer game.close();
    {
        var project = try Project.open(allocator, game.root);
        defer project.deinit();
        const broken = try std.mem.replaceOwned(u8, allocator, main_scene, "scenes/level3.json", "scenes/level9.json");
        defer allocator.free(broken);
        const twice = try std.mem.replaceOwned(u8, allocator, broken, "\"name\": \"Canyon\"", "\"name\": \"Meadow\"");
        defer allocator.free(twice);
        const scored = try std.mem.replaceOwned(u8, allocator, twice, "\"score_variable\": \"coins\"", "\"score_variable\": \"gems\"");
        defer allocator.free(scored);
        try project.writeFile("scenes/main.json", scored);
    }
    const result = try game.session.ops().check(allocator);
    defer Session.freeCheckResult(allocator, result);
    var missing = false;
    var duplicate = false;
    var score = false;
    for (result.diagnostics) |item| {
        if (item.severity != .err) continue;
        if (std.mem.indexOf(u8, item.message, "loads \"scenes/level9.json\", which does not exist") != null) missing = true;
        if (std.mem.indexOf(u8, item.message, "are both called \"Meadow\"") != null) duplicate = true;
        if (std.mem.indexOf(u8, item.message, "score_variable is \"gems\"") != null) score = true;
    }
    try expect(missing);
    try expect(duplicate);
    try expect(score);
}

test "check: a start_level row naming no level is an error; a level's rows read the game's variables" {
    const game = try Game.open();
    defer game.close();
    {
        var project = try Project.open(allocator, game.root);
        defer project.deinit();
        // A level whose pickup adds to the GAME's `coins` (it declares no
        // Variables of its own), and a door that names a level by a typo.
        try project.writeFile("scenes/level1.json",
            \\{"zigame_scene": 1, "entities": [
            \\  {"id": 0, "name": "Coin", "parent": null, "components": {"Transform": {}, "Trigger": {"reactions": [
            \\    {"on": "enter", "do": "add_to_variable", "target": "coins", "value": "1"},
            \\    {"on": "enter", "do": "start_level", "target": "Canyonn"}]}}},
            \\  {"id": 1, "name": "Cam", "parent": null, "components": {"Transform": {}, "Camera": {}}}
            \\]}
        );
    }
    const result = try game.session.ops().check(allocator);
    defer Session.freeCheckResult(allocator, result);
    var unknown_level = false;
    for (result.diagnostics) |item| {
        if (item.severity == .err and std.mem.indexOf(u8, item.message, "no variable") != null) {
            std.debug.print("unexpected: {s}\n", .{item.message});
            return error.TestUnexpectedResult;
        }
        if (item.severity == .err and std.mem.indexOf(u8, item.message, "starts \"Canyonn\"") != null) unknown_level = true;
    }
    try expect(unknown_level);
}

fn screenInstance(game: *Game, name: []const u8) *@import("../ui/mod.zig").Instance {
    return game.session.screens.find(name).?;
}

test "the level select lists the levels with what the player earned, and a press starts one" {
    const game = try Game.open();
    defer game.close();
    game.request(.start, "");
    game.request(.complete, "");
    game.request(.leave, "");
    try game.session.showScreenNamed("levels", false);
    game.frames(1);
    const levels = screenInstance(game, "levels");
    const list = levels.world.getComponent(1, components.LevelSelect).?;
    try expectEqual(@as(usize, 3), list.shownRows().len);
    const first = levels.world.getComponent(list.shownRows()[0].button, components.Button).?;
    try expect(std.mem.startsWith(u8, first.getLabel(), "1. Meadow - best 0:0"));
    try expect(levels.world.getComponent(list.shownRows()[1].button, components.Button).?.enabled);
    try expect(!levels.world.getComponent(list.shownRows()[2].button, components.Button).?.enabled);

    // A press on the second row: Canyon starts, every menu comes down.
    levels.bus.emitNextFrame(.{ .kind = .click, .source = list.shownRows()[1].button });
    game.frames(1);
    try expect(game.loaded("scenes/level2.json"));
    try expect(!game.shown("levels"));
    try expect(!game.shown("title"));
    try expect(game.shown("hud"));
}

test "ui_back closes a menu opened over another one, and only that" {
    const game = try Game.open();
    defer game.close();
    try game.session.showScreenNamed("options", false);
    try game.session.ops().injectInput(.{ .kind = .action, .name = "ui_back" });
    game.frames(2);
    try expect(!game.shown("options"));
    try expect(game.shown("title"));
    // The title has nothing behind it: back leaves it up.
    try game.session.ops().injectInput(.{ .kind = .action, .name = "ui_back" });
    game.frames(2);
    try expect(game.shown("title"));
}

test "a setting on a shown screen: left on the focused music lowers it, a click on the switch flips it, both kept" {
    const game = try Game.open();
    defer game.close();
    try game.session.showScreenNamed("options", false);
    game.frames(1);
    const options = screenInstance(game, "options");
    const music = options.world.getComponent(1, components.Setting).?;
    try expect(music.expanded);
    options.focus = music.value;
    try game.session.ops().injectInput(.{ .kind = .action, .name = "ui_left" });
    game.frames(2);
    try std.testing.expectApproxEqAbs(@as(f32, 0.9), gameflow_ops.volumeShare(game.session, "music"), 1e-5);
    // The focus stayed: left changed the volume instead of walking.
    try expectEqual(music.value, screenInstance(game, "options").focus);
    // What the button and the bar show is the player's choice.
    try expectEqualStrings("90%", game.binding("setting.volume.music"));
    try std.testing.expectApproxEqAbs(@as(f64, 0.9), gameflow_ops.bindingNumber(game.session, "setting.volume.music").?, 1e-5);
    try expectEqualStrings("Off", game.binding("setting.fullscreen"));

    const fullscreen = options.world.getComponent(2, components.Setting).?;
    screenInstance(game, "options").focus = fullscreen.value;
    try game.session.ops().injectInput(.{ .kind = .action, .name = "ui_accept" });
    game.frames(2);
    try expectEqualStrings("On", game.binding("setting.fullscreen"));
    const file = game.progressFile() orelse return error.TestUnexpectedResult;
    defer allocator.free(file);
    try expect(std.mem.indexOf(u8, file, "\"music\": 0.9") != null);
    try expect(std.mem.indexOf(u8, file, "\"fullscreen\": true") != null);
}

test "the player's render scale: a press moves it within the project's limits, the frame follows, and it is kept" {
    const game = try Game.open();
    defer game.close();
    // Nobody chose: the project draws as it always did.
    try expect(gameflow_ops.renderingSettings(game.session).resolution == null);
    try expectEqualStrings("100%", game.binding("setting.render_scale"));
    try game.session.ops().setRenderingSettings("{\"resolution\":{\"scale\":0.8,\"min_scale\":0.6}}");
    try expectEqualStrings("80%", game.binding("setting.render_scale"));
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), gameflow_ops.bindingNumber(game.session, "setting.render_scale").?, 1e-5);

    try game.session.showScreenNamed("options", false);
    game.frames(1);
    const options = screenInstance(game, "options");
    options.focus = options.world.getComponent(3, components.Setting).?.value;
    for ([_]f32{ 0.7, 0.6, 0.6 }) |expected| {
        try game.session.ops().injectInput(.{ .kind = .action, .name = "ui_left" });
        game.frames(2);
        try std.testing.expectApproxEqAbs(expected, gameflow_ops.renderingSettings(game.session).resolution.?.scale, 1e-5);
    }
    try expectEqualStrings("60%", game.binding("setting.render_scale"));
    const file = game.progressFile() orelse return error.TestUnexpectedResult;
    defer allocator.free(file);
    try expect(std.mem.indexOf(u8, file, "\"render_scale\": 0.6") != null);
    // The project's own file and what a screenshot draws are as they were.
    try expectEqual(@as(f32, 0.8), game.session.project.manifest().rendering.?.resolution.?.scale);
    // A choice from before the project moved its limits stays inside them.
    try game.session.ops().setRenderingSettings("{\"resolution\":{\"min_scale\":0.75}}");
    try expectEqual(@as(f32, 0.75), gameflow_ops.renderingSettings(game.session).resolution.?.scale);
    try game.session.ops().resetProgress();
    try expectEqual(@as(f32, 0.8), gameflow_ops.renderScale(game.session));
}

test "picture quality: the slider saves a fixed scale and detail, with Auto beyond fixed 100 percent" {
    const game = try Game.open();
    defer game.close();
    const session = game.session;
    try session.ops().setRenderingSettings(
        \\{"resolution":{"quality":"auto","quality_when":"menu","min_scale":0.33,"frame_rate":60}}
    );
    try expectEqualStrings("Auto", game.binding("setting.render_scale"));
    try expectEqual(@as(?f64, 1), gameflow_ops.bindingNumber(session, "setting.render_scale"));
    const Quality = @import("../project/rendering_settings.zig").Resolution.Quality;
    for ([_]f32{ 0.9, 0.8, 0.4, 0 }, [_]Quality{ .standard, .balanced, .low, .minimum }) |along, level| {
        try expect(gameflow_ops.moveRenderScale(session, along));
        const chosen = gameflow_ops.renderingSettings(session).resolution.?;
        try expectEqual(level, chosen.quality);
        try expectEqual(@as(f32, 0), chosen.frame_rate);
        try expectEqual(chosen.min_scale, chosen.max_scale);
        try std.testing.expectApproxEqAbs(@as(f64, along), gameflow_ops.bindingNumber(session, "setting.render_scale").?, 0.0001);
        if (along == 0.9) try expectEqualStrings("100%", game.binding("setting.render_scale"));
    }
    gameflow_ops.writeMoved(session);
    const file = game.progressFile() orelse return error.TestUnexpectedResult;
    defer allocator.free(file);
    try expect(std.mem.indexOf(u8, file, "\"render_scale\": 0.33") != null);
    try expect(gameflow_ops.moveRenderScale(session, 1));
    gameflow_ops.writeMoved(session);
    try expect(gameflow_ops.progressOf(session).render_scale == null);
    try expectEqualStrings("Auto", game.binding("setting.render_scale"));
    try expectEqual(@as(f32, 60), gameflow_ops.frameRate(session));
    try expectEqualStrings("menu", gameflow_ops.renderingSettings(session).resolution.?.quality_when);
}

test "picture quality: a fixed scale suspends timing but keeps the chosen rate on the row and for Auto" {
    const game = try Game.open();
    defer game.close();
    const session = game.session;
    try session.ops().setRenderingSettings(
        \\{"resolution":{"quality":"auto","min_scale":0.33,"frame_rate":60}}
    );
    try expect(gameflow_ops.moveRenderScale(session, 0.5));
    gameflow_ops.setFrameRate(session, 30);
    try expectEqualStrings("30", game.binding("setting.frame_rate"));
    try expectEqual(@as(?f64, 30), gameflow_ops.bindingNumber(session, "setting.frame_rate"));
    try expectEqual(0, gameflow_ops.renderingSettings(session).resolution.?.frame_rate);
    try expect(gameflow_ops.moveRenderScale(session, 1));
    try expectEqual(30, gameflow_ops.renderingSettings(session).resolution.?.frame_rate);
}

test "picture quality: the render scale row reaches Auto with fine and uneven steps and leaves it in one press" {
    const game = try Game.open();
    defer game.close();
    const session = game.session;
    try session.ops().setRenderingSettings(
        \\{"resolution":{"quality":"auto","min_scale":0.33,"frame_rate":60}}
    );
    try session.showScreenNamed("options", false);
    game.frames(1);
    const options = screenInstance(game, "options");
    options.focus = options.world.getComponent(3, components.Setting).?.value;
    for ([_]f32{ 0.1, 0.05, 0.02, 0.01, 0.07, 0.17, 1 }, [_]f32{ 0.5, 0.5, 0.5, 0, 0.37, 0.9, 0.2 }) |step, start| {
        options.world.getComponentMut(3, components.Setting).?.step = step;
        try expect(gameflow_ops.moveRenderScale(session, start));
        for (0..100) |_| {
            try session.ops().injectInput(.{ .kind = .action, .name = "ui_right" });
            game.frames(2);
            if (gameflow_ops.progressOf(session).render_scale == null) break;
        }
        try expectEqualStrings("Auto", game.binding("setting.render_scale"));
        try session.ops().injectInput(.{ .kind = .action, .name = "ui_left" });
        game.frames(2);
        try expectEqualStrings("100%", game.binding("setting.render_scale"));
    }

    // The smallest and largest sizes can be adjacent floats.
    try session.ops().setRenderingSettings(
        \\{"resolution":{"min_scale":0.99999994}}
    );
    options.world.getComponentMut(3, components.Setting).?.step = 0.01;
    try expect(gameflow_ops.moveRenderScale(session, 0));
    for (0..2) |_| {
        try session.ops().injectInput(.{ .kind = .action, .name = "ui_right" });
        game.frames(2);
    }
    try expectEqualStrings("Auto", game.binding("setting.render_scale"));
}

test "a player who turns the render scale or the frame rate off again has the picture the project draws" {
    const game = try Game.open();
    defer game.close();
    const session = game.session;
    const drawn = struct {
        fn drawn(of: *Session) ?@import("../project/rendering_settings.zig").Resolution {
            return gameflow_ops.renderingSettings(of).resolution;
        }
    }.drawn;
    try expect(drawn(session) == null);
    gameflow_ops.setFrameRate(session, 60);
    try expectEqual(@as(f32, 60), drawn(session).?.frame_rate);
    gameflow_ops.setFrameRate(session, 0);
    try expect(drawn(session) == null);
    gameflow_ops.setRenderScale(session, 0.8);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), drawn(session).?.scale, 1e-5);
    gameflow_ops.setRenderScale(session, 1);
    try expect(drawn(session) == null);
    // One the project asked for stays: its picture is rebuilt at every scale.
    try session.ops().setRenderingSettings("{\"resolution\":{}}");
    try expectEqual(@as(f32, 1), drawn(session).?.scale);
}

test "the player's frame rate: a press goes to the next one, the scale is held below what they chose, and it is kept" {
    const game = try Game.open();
    defer game.close();
    try expectEqualStrings("Off", game.binding("setting.frame_rate"));
    try game.session.ops().setRenderingSettings("{\"resolution\":{\"scale\":0.8,\"min_scale\":0.6,\"frame_rate\":40}}");
    try expectEqualStrings("40", game.binding("setting.frame_rate"));

    try game.session.showScreenNamed("options", false);
    game.frames(1);
    const options = screenInstance(game, "options");
    options.focus = options.world.getComponent(4, components.Setting).?.value;
    // From the project's own rate to its neighbour, up to the last, and round.
    for ([_][]const u8{ "ui_left", "ui_left", "ui_left", "ui_right", "ui_right", "ui_accept" }, [_]f32{ 30, 0, 0, 30, 60, 90 }) |press, expected| {
        try game.session.ops().injectInput(.{ .kind = .action, .name = press });
        game.frames(2);
        try expectEqual(expected, gameflow_ops.renderingSettings(game.session).resolution.?.frame_rate);
    }
    try expectEqualStrings("90", game.binding("setting.frame_rate"));
    try expectEqual(@as(?f64, 90), gameflow_ops.bindingNumber(game.session, "setting.frame_rate"));
    // The project's limits hold it, or the scale the player chose for the most.
    try expectEqual([2]f32{ 0.6, 1 }, gameflow_ops.renderingSettings(game.session).resolution.?.limits());
    gameflow_ops.setRenderScale(game.session, 0.7);
    try expectEqual([2]f32{ 0.6, 0.7 }, gameflow_ops.renderingSettings(game.session).resolution.?.limits());

    const file = game.progressFile() orelse return error.TestUnexpectedResult;
    defer allocator.free(file);
    try expect(std.mem.indexOf(u8, file, "\"frame_rate\": 90") != null);
    try expectEqual(@as(f32, 40), game.session.project.manifest().rendering.?.resolution.?.frame_rate);
    try game.session.ops().resetProgress();
    try expectEqual(@as(f32, 40), gameflow_ops.frameRate(game.session));
}

test "a window follows the player's full-screen choice at the start and when it moves" {
    const game = try Game.open();
    defer game.close();
    const Window = struct {
        var switched: usize = 0;
        var last: bool = false;
        fn apply(_: *anyopaque, on: bool) void {
            switched += 1;
            last = on;
        }
    };
    Window.switched = 0;
    var follower = gameflow_ops.DisplayFollower{};
    var dummy: u8 = 0;
    // The game started (`startGame` in `open`): the choice applies once.
    try expect(follower.follow(game.session, &dummy, Window.apply));
    try expect(!follower.follow(game.session, &dummy, Window.apply));
    try expect(!Window.last);
    gameflow_ops.setFullscreen(game.session, true);
    try expect(follower.follow(game.session, &dummy, Window.apply));
    try expect(Window.last);
    try expectEqual(@as(usize, 2), Window.switched);
}

test "the credits screen lists credits.json, its attribution when a record has one" {
    const game = try Game.open();
    defer game.close();
    try game.session.showScreenNamed("credits", false);
    game.frames(1);
    const credits = screenInstance(game, "credits");
    const lines = credits.world.getChildren(1).?;
    try expectEqual(@as(usize, 2), lines.len);
    try expectEqualStrings("Coin by Ada (CC0-1.0)", credits.world.getComponent(lines[0], components.Text).?.getTemplate());
    try expectEqualStrings("Fox by PixelMannen, CC BY 4.0", credits.world.getComponent(lines[1], components.Text).?.getTemplate());
}

test "rename_scene rewrites a Levels row and the player's progress" {
    const game = try Game.open();
    defer game.close();
    game.request(.start, "");
    game.request(.complete, "");
    try game.session.ops().setPlayState(.stopped);
    const result = try game.session.ops().renameScene(allocator, .{ .from = "scenes/level1.json", .to = "scenes/meadow.json" });
    defer Session.freeRenameResult(allocator, result);
    const list = components.levels_mod.find(&game.session.world).?;
    try expectEqualStrings("scenes/meadow.json", list.rows()[0].getScene());
    const file = game.progressFile() orelse return error.TestUnexpectedResult;
    defer allocator.free(file);
    try expect(std.mem.indexOf(u8, file, "\"scenes/meadow.json\"") != null);
    // Read again from disk, the level is still the player's.
    game.session.deinit();
    game.session = try game.reopen();
    try expect(gameflow_ops.progressOf(game.session).completed("scenes/meadow.json"));
}

test "a level played without a start (the editor's Play on a level under the start scene) still completes" {
    const game = try Game.open();
    defer game.close();
    _ = game.session.hideScreenNamed("title");
    _ = try @import("scene_ops.zig").loadAdditive(game.session, "scenes/level1.json");
    try expectEqual(@as(?u8, null), game.session.gameflow.current);
    game.frames(30);
    game.request(.complete, "");
    // Adopted: the first level of the list that is loaded, with the time it
    // has been played.
    try expectEqual(@as(?u8, 0), game.session.gameflow.current);
    try expect(game.session.gameflow.finished);
    try expect(game.shown("level_complete"));
    const record = gameflow_ops.progressOf(game.session).level("scenes/level1.json").?;
    try std.testing.expectApproxEqAbs(@as(f64, 31.0 / 60.0), record.best_time.?, 1e-4);
    // …and Next goes on from it.
    game.request(.start, "next");
    try expect(game.loaded("scenes/level2.json"));
    try expect(!game.loaded("scenes/level1.json"));
}
