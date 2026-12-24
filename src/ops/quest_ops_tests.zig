//! **Quests in a running game**: what `story/quest_runner.zig` does with a world of
//! its own is proved beside it; these are the things only a session has: the
//! tracker, a screen's `{quest.*}`, a row and a script that start one, a save, and
//! a run that is taken back or played again.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const harness = @import("../harness/harness.zig");
const engine_screens = @import("engine_screens.zig");
const math = @import("../math/vec.zig");
const quest_ops = @import("quest_ops.zig");
const scene_ops = @import("scene_ops.zig");
const quest_control = @import("../story/quest_control.zig");
const world_mod = @import("../ecs/world.zig");
const harbour = @import("../story/quest_file_tests.zig").harbour_json;
const StateSnapshot = @import("../net/state_snapshot.zig").StateSnapshot;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = world_mod.Entity;
const Talk = components.Talk;
const Timeline = components.Timeline;
const quests_mod = components.quests_mod;
const variables = components.variables_mod;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A game whose scene lists one quest, which starts when the guard was met.
const Stage = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    game: Entity,

    fn init() !Stage {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "Quests", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        session.ui_width = 1280;
        session.ui_height = 720;
        try session.project.writeFile("quests/harbour.quest.json", harbour);
        const world = &session.world;
        const game = try world.createNamedEntity("Game");
        var table: components.Variables = .{};
        table.declare("coins").?.number = 4;
        table.declare("met_guard").?.kind = .flag;
        table.declare("has_key").?.kind = .flag;
        try world.setComponent(game, components.Variables, table);
        var listed: components.Quests = .{};
        _ = listed.take("harbour").?;
        try world.setComponent(game, components.Quests, listed);
        return .{ .tmp = tmp, .root = root, .session = session, .game = game };
    }

    fn deinit(self: *Stage) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn play(self: *Stage) !void {
        try self.session.ops().setPlayState(.playing);
    }

    fn step(self: *Stage, frames: u32) !void {
        try self.session.ops().step(frames);
    }

    /// Play, and meet the guard: the quest is on.
    fn begin(self: *Stage) !void {
        try self.play();
        try self.step(1);
        self.set("met_guard", 1);
        try self.step(1);
    }

    fn set(self: *Stage, name: []const u8, number: f64) void {
        _ = variables.setNumber(&self.session.world, name, number);
    }

    fn quests(self: *Stage) *components.Quests {
        return quests_mod.tableMut(&self.session.world).?;
    }

    fn state(self: *Stage, name: []const u8) quests_mod.State {
        const rows = self.quests();
        return rows.quests[rows.find(name).?].state;
    }

    /// What is on the tracker: its title, how it ended, and the rows, each with its
    /// mark (`-` to do, `+` done, `x` failed) and its count.
    fn seen(self: *Stage, buffer: []u8) ![]const u8 {
        var writer: std.Io.Writer = .fixed(buffer);
        if (!self.session.screens.isShown("tracker")) return "";
        const laid = try self.session.ops().screenLayout(allocator, .{ .screen = "tracker", .width = 1280, .height = 720 });
        defer Session.freeScreenLayout(allocator, laid);
        for (laid.widgets) |widget| {
            const mark: ?u8 = if (std.mem.endsWith(u8, widget.name, "On")) '-' else if (std.mem.endsWith(u8, widget.name, "Done")) '+' else if (std.mem.endsWith(u8, widget.name, "Failed")) 'x' else null;
            if (mark) |sign| {
                try writer.print(" | {c}", .{sign});
                continue;
            }
            if (widget.text.len == 0) continue;
            if (writer.end > 0) try writer.writeAll(if (std.mem.eql(u8, widget.name, "QuestResult")) ": " else " ");
            try writer.writeAll(widget.text);
        }
        return writer.buffered();
    }

    fn expectSeen(self: *Stage, wanted: []const u8) !void {
        var buffer: [2048]u8 = undefined;
        try expectEqualStrings(wanted, try self.seen(&buffer));
    }

    fn expectBinding(self: *Stage, name: []const u8, wanted: ?[]const u8) !void {
        var buffer: [256]u8 = undefined;
        const found = gameflow_ops.bindingValue(self.session, name, &buffer);
        if (wanted) |text| try expectEqualStrings(text, found orelse return error.NoSuchBinding) else try expectEqual(null, found);
    }
};

test "the tracker comes with the quest, says what there is to do and how far it is, and goes a while after it" {
    var stage = try Stage.init();
    defer stage.deinit();
    const session = stage.session;
    try stage.play();
    try stage.step(5);
    try stage.expectSeen("");
    stage.set("met_guard", 1);
    try stage.step(1);
    try expectEqual(.on, stage.state("harbour"));
    try expectEqualStrings("harbour", stage.quests().getTracked());
    try stage.expectSeen("The way to the harbour | - Find the key | - Wake nobody (optional)");
    stage.set("has_key", 1);
    try stage.step(1);
    // One over stays in its place, and the next is there to do.
    try stage.expectSeen("The way to the harbour | + Find the key | - Pick up three coins 0/3 | - Wake nobody (optional)");
    stage.quests().quests[0].setStep(1, 2);
    try stage.step(1);
    try stage.expectSeen("The way to the harbour | + Find the key | - Pick up three coins 2/3 | - Wake nobody (optional)");
    try expect(quest_control.endStep(&session.world, "harbour", 1, .done));
    try stage.step(1);
    try stage.expectSeen("The way to the harbour | + Find the key | + Pick up three coins | - Open the gate | - Wake nobody (optional)");
    try expect(quest_control.endStep(&session.world, "harbour", 2, .done));
    try stage.step(1);
    try expectEqual(.done, stage.state("harbour"));
    try expectEqual(@as(f64, 1), variables.getNumber(&session.world, "coins").?);
    try stage.expectSeen("The way to the harbour: Done | + Find the key | + Pick up three coins | + Open the gate | + Wake nobody");
    try stage.step(200);
    try expect(session.screens.isShown("tracker"));
    try stage.step(60);
    try stage.expectSeen("");
    try expect(!session.screens.isShown("tracker"));
}

test "what the game says in another language is what the tracker says" {
    var stage = try Stage.init();
    defer stage.deinit();
    const session = stage.session;
    try session.project.writeFile("quests/lamp.quest.json",
        \\{ "title": "@lamp", "steps": [ { "id": "oil", "text": "@lamp.oil", "when": "coins > 90", "fail_on": "alarm", "optional": true },
        \\  { "id": "light", "text": "Light it for {coins} coins" } ] }
    );
    for ([_][2][]const u8{ .{ "lamp", "Die Lampe" }, .{ "lamp.oil", "Öl" }, .{ "quest.optional", "(wenn du willst)" }, .{ "quest.failed", "Verloren" } }) |line| {
        try session.ops().setString(.{ .key = line[0], .value = line[1] });
    }
    try quest_control.start(&session.world, "lamp", false);
    try stage.play();
    try stage.step(2);
    try stage.expectSeen("Die Lampe | - Öl (wenn du willst) | - Light it for 4 coins");
    try stage.expectBinding("quest.title", "Die Lampe");
    try stage.expectBinding("quest.steps.2", "Light it for 4 coins");
    try expect(try quest_control.end(&session.world, "lamp", .fail));
    try stage.step(1);
    // What was still to do is lost with it.
    try stage.expectSeen("Die Lampe: Verloren | x Öl | x Light it for 4 coins");
}

test "the tracker gives way to a menu, a film and a conversation, and the game may do without it" {
    var stage = try Stage.init();
    defer stage.deinit();
    const session = stage.session;
    const world = &session.world;
    try session.project.writeFile("ui/pause.json",
        \\{ "zigame_scene": 1, "entities": [
        \\  { "id": 0, "name": "Screen", "parent": null, "components": { "Screen": { "name": "pause", "pauses_world": false, "captures_input": true } } },
        \\  { "id": 1, "name": "Back", "parent": 0, "components": { "Button": { "label": "Back", "size": [200, 40] } } } ] }
    );
    try session.project.writeFile("ui/hud.json",
        \\{ "zigame_scene": 1, "entities": [
        \\  { "id": 0, "name": "Screen", "parent": null, "components": { "Screen": { "name": "hud", "pauses_world": false, "captures_input": false } } } ] }
    );
    var screens: components.Screens = .{ .screen_count = 5 };
    for ([_][]const u8{ "pause", "map", "one", "two", "three" }, 0..) |name, row| {
        screens.screens[row].setName(name);
        screens.screens[row].setPath(if (row == 0) "ui/pause.json" else "ui/hud.json");
    }
    try world.setComponent(try world.createNamedEntity("Screens"), components.Screens, screens);
    try session.project.writeFile("timelines/sea.timeline.json",
        \\{ "length": 2, "shots": [ { "at": 0, "position": [0, 2, 9] } ] }
    );
    try session.project.writeFile("talks/guard.talk.json",
        \\{ "speakers": [ { "id": "guard", "name": "Guard" } ], "lines": [ { "who": "guard", "say": "Halt!" } ] }
    );
    const film = try world.createNamedEntity("Film");
    var line: Timeline = .{ .takes_input = false };
    line.setFile("timelines/sea.timeline.json");
    try world.setComponent(film, Timeline, line);
    const guard = try world.createNamedEntity("Guard");
    var talk: Talk = .{};
    talk.setFile("talks/guard.talk.json");
    try world.setComponent(guard, Talk, talk);
    try stage.begin();
    try expect(session.screens.isShown("tracker"));

    try session.ops().showScreen(.{ .name = "pause" });
    try stage.step(1);
    try expect(!session.screens.isShown("tracker"));
    try session.ops().hideScreen(.{ .name = "pause" });
    try stage.step(1);
    try expect(session.screens.isShown("tracker"));

    world.getComponentMut(film, Timeline).?.state = .playing;
    try stage.step(2);
    try expect(!session.screens.isShown("tracker"));
    try stage.step(130);
    try expect(session.screens.isShown("tracker"));

    world.getComponentMut(guard, Talk).?.state = .on;
    try stage.step(2);
    try expect(session.screens.isShown("talk") and !session.screens.isShown("tracker"));
    world.getComponentMut(guard, Talk).?.state = .off;
    try stage.step(2);
    try expect(session.screens.isShown("tracker"));

    // It holds no place another screen needs, and comes up when all of those are taken.
    const all_four = [_][]const u8{ "map", "one", "two", "three" };
    for (all_four) |name| try session.ops().showScreen(.{ .name = name });
    try stage.step(1);
    for (all_four) |name| try expect(session.screens.isShown(name));
    try expect(session.screens.isShown("tracker"));
    // "The front one" is the game's.
    for (all_four) |_| try session.ops().hideScreen(.{});
    try std.testing.expectError(error.NotFound, session.ops().hideScreen(.{}));

    try stage.step(1);
    try expect(session.screens.isShown("tracker"));
    stage.quests().tracker = false;
    try stage.step(1);
    try expect(!session.screens.isShown("tracker"));
    // Nobody else puts it up by its name.
    try std.testing.expectError(error.InvalidField, session.ops().showScreen(.{ .name = "tracker" }));
    stage.quests().tracker = true;
    quest_control.track(world, "");
    try stage.step(1);
    try expect(!session.screens.isShown("tracker"));
}

test "a game that has a tracker of its own gets that one filled" {
    var stage = try Stage.init();
    defer stage.deinit();
    const session = stage.session;
    try session.project.writeFile("ui/mine.json",
        \\{ "zigame_scene": 1, "entities": [
        \\  { "id": 0, "name": "Screen", "parent": null, "components": { "Screen": { "name": "tracker", "pauses_world": false, "captures_input": false } } },
        \\  { "id": 1, "name": "QuestTracker", "parent": 0, "components": { "Panel": { "size": [400, 300] } } },
        \\  { "id": 2, "name": "QuestTitle", "parent": 1, "components": { "Text": { "text": "", "size": [380, 40] } } },
        \\  { "id": 3, "name": "QuestStep1", "parent": 1, "components": { "Text": { "text": "", "size": [380, 40], "offset": [0, 60], "color": "danger" } } } ] }
    );
    var screens: components.Screens = .{ .screen_count = 1 };
    screens.screens[0].setName("tracker");
    screens.screens[0].setPath("ui/mine.json");
    try session.world.setComponent(try session.world.createNamedEntity("Screens"), components.Screens, screens);
    try stage.begin();
    try stage.expectSeen("The way to the harbour Find the key");
    // The game may have it up all the time: it is empty while nothing is tracked,
    // and stays the game's.
    quest_control.track(&session.world, "");
    try stage.step(1);
    try expect(!session.screens.isShown("tracker"));
    // It came and went as every screen of the game's does.
    for ([_][]const u8{ "screen_shown", "screen_hidden" }) |event| {
        const rows = try session.ops().events(allocator, .{ .kind = "script_event", .max = 200 });
        defer Session.freeEventRecords(allocator, rows);
        var count: usize = 0;
        for (rows) |row| count += @intFromBool(std.mem.find(u8, row.detail_json, event) != null);
        try expectEqual(@as(usize, 1), count);
    }
    try session.ops().showScreen(.{ .name = "tracker" });
    try stage.step(1);
    try stage.expectSeen("");
    try expect(session.screens.isShown("tracker"));
    quest_control.track(&session.world, "harbour");
    try stage.step(1);
    try stage.expectSeen("The way to the harbour Find the key");
    quest_control.track(&session.world, "");
    try stage.step(1);
    try stage.expectSeen("");
    try expect(session.screens.isShown("tracker"));
}

test "a screen's own words name any quest, and a bar shows how much of it is done" {
    var stage = try Stage.init();
    defer stage.deinit();
    const session = stage.session;
    try session.project.writeFile("quests/lamp.quest.json",
        \\{ "title": "The lamp", "text": "It is dark, and you have {coins} coins.", "any_order": true, "steps": [
        \\  { "id": "oil", "text": "Buy oil", "count": "coins", "to": 8 }, { "id": "wick", "text": "Find a wick" },
        \\  { "id": "secret", "text": "Hear the whisper", "hidden": true, "optional": true } ] }
    );
    try stage.begin();
    for ([_][2]?[]const u8{
        .{ "quest.title", "The way to the harbour" },
        .{ "quest.text", "The gate is shut after dark. Somebody has the key." },
        .{ "quest.state", "on" },
        .{ "quest.progress", "0/3" },
        .{ "quest.step", "Find the key" },
        .{ "quest.steps.2", "Wake nobody" },
        .{ "quest.steps.3", "" },
        .{ "quest.steps.1.state", "on" },
        .{ "quest.1.title", "The way to the harbour" },
        .{ "quest.2.title", "" },
        .{ "quest.lamp.title", "" },
        .{ "quest.harbour.progress", "0/3" },
        .{ "quest.titel", null },
        .{ "quest.steps", null },
        .{ "quest.steps.0", null },
        .{ "quest.title.more", null },
        .{ "quest.", null },
        .{ "quest", null },
    }) |pair| {
        try stage.expectBinding(pair[0].?, pair[1]);
        try expectEqual(pair[1] != null, gameflow_ops.isBindingName(pair[0].?));
    }
    try quest_control.start(&session.world, "lamp", false);
    try expect(quest_control.endStep(&session.world, "lamp", 1, .done));
    try stage.step(1);
    for ([_][2][]const u8{
        .{ "quest.title", "The lamp" },
        .{ "quest.2.text", "It is dark, and you have 4 coins." },
        .{ "quest.step", "Buy oil" },
        .{ "quest.step.progress", "4/8" },
        .{ "quest.step.count", "4" },
        .{ "quest.step.to", "8" },
        .{ "quest.steps.2.state", "done" },
        .{ "quest.steps.3", "" },
        .{ "quest.progress", "1/2" },
        .{ "quest.harbour.step", "Find the key" },
    }) |pair| try stage.expectBinding(pair[0], pair[1]);
    try expectEqual(@as(?f64, 0.5), gameflow_ops.bindingNumber(session, "quest.progress"));
    try expectEqual(@as(?f64, 0.5), gameflow_ops.bindingNumber(session, "quest.step.progress"));
    try expectEqual(@as(?f64, 1), gameflow_ops.bindingNumber(session, "quest.steps.2.progress"));
    try expectEqual(@as(?f64, 0), gameflow_ops.bindingNumber(session, "quest.harbour.progress"));
    try expectEqual(null, gameflow_ops.bindingNumber(session, "quest.titel"));
}

test "a variable the game has by a name of the quests' is the game's, on a screen and on a bar" {
    var stage = try Stage.init();
    defer stage.deinit();
    const session = stage.session;
    const table = session.world.getComponentMut(stage.game, components.Variables).?;
    table.declare("quest.progress").?.number = 3;
    table.declare("quest.gold").?.number = 5;
    try session.project.writeFile("ui/hud.json",
        \\{ "zigame_scene": 1, "entities": [
        \\  { "id": 0, "name": "Screen", "parent": null, "components": { "Screen": { "name": "hud", "pauses_world": false, "captures_input": false } } },
        \\  { "id": 1, "name": "Words", "parent": 0, "components": { "Text": { "text": "{quest.title}: {quest.progress} of {quest.gold}" } } },
        \\  { "id": 2, "name": "Share", "parent": 0, "components": { "Bar": { "source": "{quest.progress}", "min": 0, "max": 5 } } } ] }
    );
    var screens: components.Screens = .{ .screen_count = 1 };
    screens.screens[0].setName("hud");
    screens.screens[0].setPath("ui/hud.json");
    try session.world.setComponent(try session.world.createNamedEntity("Screens"), components.Screens, screens);
    try stage.begin();
    try session.ops().showScreen(.{ .name = "hud" });
    try stage.step(1);
    const hud = &session.screens.find("hud").?.world;
    const bar = hud.getComponent(engine_screens.find(hud, "Share").?, components.Bar).?;
    try expectEqual(@as(f32, 3), bar.value);
    const laid = try session.ops().screenLayout(allocator, .{ .screen = "hud", .width = 1280, .height = 720 });
    defer Session.freeScreenLayout(allocator, laid);
    // A name the game does not have is the quests' still.
    for (laid.widgets) |widget| {
        if (std.mem.eql(u8, widget.name, "Words")) return expectEqualStrings("The way to the harbour: 3 of 5", widget.text);
    }
    return error.NoWords;
}

test "a row starts a quest, and what a script tells is heard by its steps" {
    var stage = try Stage.init();
    defer stage.deinit();
    const session = stage.session;
    const world = &session.world;
    const bell = try world.createNamedEntity("Bell");
    try world.setComponent(bell, components.Transform, .{});
    var timer: components.Timer = .{ .duration = 0.1, .reaction_count = 1 };
    timer.reactions[0] = .{ .on = .timer, .do = .start_quest };
    components.ui_common.setString(&timer.reactions[0].target, &timer.reactions[0].target_len, "harbour");
    try world.setComponent(bell, components.Timer, timer);
    try session.project.writeFile("scripts/ring.lua",
        \\local frame = 0
        \\function on_update(self)
        \\  frame = frame + 1
        \\  if frame == 20 then zigame.vars.set("has_key", 1) end
        \\  if frame == 30 then zigame.emit("collect") end
        \\  if frame == 40 then zigame.emit("gate_open") end
        \\end
        \\zigame.on("quest_done", function(event)
        \\  zigame.vars.set("coins", 100 + event.value)
        \\  assert(zigame.quest.get(event.value).name == "harbour")
        \\end)
    );
    var script: components.ScriptComponent = .{};
    script.setPath("scripts/ring.lua");
    try world.setComponent(bell, components.ScriptComponent, script);
    try stage.play();
    try stage.step(12);
    try expectEqual(.on, stage.state("harbour"));
    try stage.step(24);
    // The bell collected something, and it is no coin.
    const quest = &stage.quests().quests[0];
    try expect(quest.step(0) == quests_mod.step_done and quest.step(1) == 0);
    try expect(quest_control.endStep(world, "harbour", 1, .done));
    try stage.step(20);
    try expectEqual(.done, stage.state("harbour"));
    try expectEqual(@as(f64, 101), variables.getNumber(world, "coins").?);
}

test "a save holds how far the quests are, and nothing is told or paid again when it is loaded" {
    var stage = try Stage.init();
    defer stage.deinit();
    const session = stage.session;
    const world = &session.world;
    try session.ops().saveScene(session.scene_path.?);
    try stage.begin();
    stage.set("has_key", 1);
    try stage.step(1);
    stage.quests().quests[0].setStep(1, 2);
    try session.ops().saveGame(.{ .slot = "one" });
    const saved = stage.quests().*;
    // On to its end, and another begun.
    for ([_]usize{ 1, 2 }) |index| {
        try expect(quest_control.endStep(world, "harbour", index, .done));
        try stage.step(1);
    }
    try expectEqual(.done, stage.state("harbour"));
    try session.project.writeFile("quests/lamp.quest.json", "{ \"title\": \"The lamp\", \"steps\": [ { \"text\": \"Light it\" } ] }");
    try quest_control.start(world, "lamp", false);
    try stage.step(300);
    try stage.expectSeen("The lamp | - Light it");
    try session.ops().loadGame("one");
    try expectEqual(.on, stage.state("harbour"));
    try expectEqual(.off, stage.state("lamp"));
    try expectEqual(@as(f64, 4), variables.getNumber(world, "coins").?);
    try std.testing.expectEqualDeep(saved.quests[0], stage.quests().quests[0]);
    try stage.step(1);
    try stage.expectSeen("The way to the harbour | + Find the key | - Pick up three coins 2/3 | - Wake nobody (optional)");
    // The quest that is done here was on when the save was made: loading a later
    // one is no news either.
    try expect(try quest_control.end(world, "harbour", .done));
    try stage.step(300);
    try session.ops().saveGame(.{ .slot = "two" });
    try session.ops().loadGame("one");
    try stage.step(1);
    try session.ops().loadGame("two");
    try stage.step(1);
    try stage.expectSeen("");
}

test "a quest that an update has on from the start is on in a save from before it" {
    var stage = try Stage.init();
    defer stage.deinit();
    const session = stage.session;
    _ = session.world.removeComponent(stage.game, components.Quests);
    try session.ops().saveScene(session.scene_path.?);
    try stage.play();
    try stage.step(5);
    try session.ops().saveGame(.{ .slot = "old" });
    try session.ops().setPlayState(.stopped);
    // The next version of the game.
    var listed: components.Quests = .{};
    listed.quests[listed.take("harbour").?].state = .on;
    listed.setTracked("harbour");
    try session.world.setComponent(session.findEntityByName("Game").?, components.Quests, listed);
    try session.ops().saveScene(session.scene_path.?);
    try stage.play();
    try stage.step(5);
    // Over in this run, which is nothing to the save.
    try expect(try quest_control.end(&session.world, "harbour", .fail));
    try stage.step(1);
    try session.ops().loadGame("old");
    try stage.step(60);
    try expectEqual(.on, stage.state("harbour"));
    try stage.expectSeen("The way to the harbour | - Find the key | - Wake nobody (optional)");
}

test "an update's quest that is on from the start is on the tracker of a save whose quests are over or were not begun" {
    // Which one the next version of the game tracks: the new one, or the old.
    for ([_]bool{ true, true, false }, [_][]const u8{ "cellar", "harbour", "cellar" }) |over, tracked| {
        var stage = try Stage.init();
        defer stage.deinit();
        const session = stage.session;
        errdefer std.debug.print("harbour {s}, {s} is tracked\n", .{ if (over) "over" else "not begun", tracked });
        try session.project.writeFile("quests/cellar.quest.json",
            \\{ "title": "The cellar", "steps": [ { "id": "down", "text": "Go down", "on": "cellar_open" } ] }
        );
        try session.project.writeFile("quests/attic.quest.json",
            \\{ "title": "The attic", "steps": [ { "id": "up", "text": "Go up", "on": "attic_open" } ] }
        );
        try session.ops().saveScene(session.scene_path.?);
        if (over) {
            try stage.begin();
            try expect(try quest_control.end(&session.world, "harbour", .done));
        } else try stage.play();
        try stage.step(1);
        try session.ops().saveGame(.{ .slot = "old" });
        try session.ops().setPlayState(.stopped);
        var listed: components.Quests = .{};
        listed.quests[listed.take("harbour").?].state = if (tracked[0] == 'h') .on else .off;
        for ([_][]const u8{ "cellar", "attic" }) |name| listed.quests[listed.take(name).?].state = .on;
        listed.setTracked(tracked);
        try session.world.setComponent(session.findEntityByName("Game").?, components.Quests, listed);
        try session.ops().saveScene(session.scene_path.?);
        try stage.play();
        try stage.step(5);
        try session.ops().loadGame("old");
        // What had just ended is on the tracker for a while.
        try stage.step(60 * 10);
        try expectEqual(@as(quests_mod.State, if (over) .done else .off), stage.state("harbour"));
        for ([_][]const u8{ "cellar", "attic" }) |name| try expectEqual(.on, stage.state(name));
        // Else the last one, as when a quest ends in play.
        try stage.expectSeen(if (tracked[0] == 'c') "The cellar | - Go down" else "The attic | - Go up");
    }
}

test "an update's quest that is on from the start is on in an older save of a level that came while the game was on" {
    var stage = try Stage.init();
    defer stage.deinit();
    const session = stage.session;
    const first = try allocator.dupe(u8, session.scene_path.?);
    defer allocator.free(first);
    _ = session.world.removeComponent(stage.game, components.Quests);
    try session.ops().saveScene(first);
    const head = "{ \"zigame_scene\": 1, \"entities\": [ { \"id\": 0, \"name\": \"Level\", \"parent\": null, \"components\": { \"Transform\": {}";
    const versions = [_][]const u8{
        head ++ " } } ] }",
        head ++ ", \"Quests\": { \"quests\": [ { \"name\": \"harbour\", \"state\": \"on\" } ], \"tracked\": \"harbour\" } } } ] }",
    };
    for (versions, 0..) |level, version| {
        try session.project.writeFile("scenes/level2.json", level);
        try stage.play();
        try stage.step(2);
        _ = try scene_ops.loadAdditive(session, "scenes/level2.json");
        try scene_ops.unload(session, first);
        try stage.step(2);
        if (version == 0) try session.ops().saveGame(.{ .slot = "old" }) else {
            try expectEqual(.on, stage.state("harbour"));
            try expect(try quest_control.end(&session.world, "harbour", .fail));
            try stage.step(1);
            try session.ops().loadGame("old");
            try stage.step(60 * 10);
            try expectEqual(.on, stage.state("harbour"));
            try stage.expectSeen("The way to the harbour | - Find the key | - Wake nobody (optional)");
        }
        try session.ops().setPlayState(.stopped);
    }
}

test "a quest that a script started since is off again in a save from before it" {
    var stage = try Stage.init();
    defer stage.deinit();
    const session = stage.session;
    _ = session.world.removeComponent(stage.game, components.Quests);
    try stage.play();
    try stage.step(5);
    try session.ops().saveGame(.{ .slot = "old" });
    try quest_control.start(&session.world, "harbour", false);
    try stage.step(2);
    try expectEqual(.on, stage.state("harbour"));
    try session.ops().loadGame("old");
    try stage.step(5);
    try expectEqual(.off, stage.state("harbour"));
    try stage.expectSeen("");
}

test "loading a game ends the film and the conversation that are on, not the mill that turns" {
    var stage = try Stage.init();
    defer stage.deinit();
    const session = stage.session;
    const world = &session.world;
    try session.project.writeFile("timelines/opening.timeline.json",
        \\{ "length": 20, "shots": [ { "at": 0, "position": [0, 2, 9] } ] }
    );
    try session.project.writeFile("timelines/mill.timeline.json",
        \\{ "length": 4, "keys": [ { "at": 0, "entity": "Mill", "field": "Transform.position", "value": [0, 0, 0] }, { "at": 4, "entity": "Mill", "field": "Transform.position", "value": [4, 0, 0] } ] }
    );
    try session.project.writeFile("talks/guard.talk.json",
        \\{ "speakers": [ { "id": "guard", "name": "Guard" } ], "lines": [ { "who": "guard", "say": "Halt!" } ] }
    );
    for ([_][]const u8{ "Opening", "Mill", "Kept" }) |name| {
        const entity = try world.createNamedEntity(name);
        try world.setComponent(entity, components.Transform, .{});
        var line: Timeline = .{ .state = .playing, .loop = std.mem.eql(u8, name, "Mill") };
        line.setFile(if (line.loop) "timelines/mill.timeline.json" else "timelines/opening.timeline.json");
        try world.setComponent(entity, Timeline, line);
        if (std.mem.eql(u8, name, "Kept")) try world.setComponent(entity, components.Persist, .{});
    }
    var talk: Talk = .{ .state = .on };
    talk.setFile("talks/guard.talk.json");
    try world.setComponent(stage.game, Talk, talk);
    try stage.play();
    try stage.step(30);
    try session.ops().saveGame(.{ .slot = "one" });
    try stage.step(30);
    try expect(session.hidesLabels());
    try session.ops().loadGame("one");
    const lineOf = struct {
        fn of(of_stage: *Stage, name: []const u8) *const Timeline {
            return of_stage.session.world.getComponent(of_stage.session.findEntityByName(name).?, Timeline).?;
        }
    }.of;
    try expectEqual(.stopped, lineOf(&stage, "Opening").state);
    try expectEqual(.playing, lineOf(&stage, "Mill").state);
    try expect(world.getComponent(session.findEntityByName("Mill").?, components.Transform).?.position[0] > 0);
    try expectEqual(.off, world.getComponent(stage.game, Talk).?.state);
    // This one is in the save, so it is where it was.
    try expectEqual(.playing, lineOf(&stage, "Kept").state);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), lineOf(&stage, "Kept").time, 1e-3);
}

test "Stop takes the tracker down, and Play begins the same quest again" {
    var stage = try Stage.init();
    defer stage.deinit();
    const session = stage.session;
    const before = session.stateDigest();
    var digests: [2]u64 = undefined;
    for (&digests) |*digest| {
        try stage.begin();
        stage.set("has_key", 1);
        try stage.step(3);
        try expect(session.screens.isShown("tracker"));
        digest.* = session.stateDigest();
        try session.ops().setPlayState(.stopped);
        try expect(!session.screens.isShown("tracker"));
        try expectEqual(before, session.stateDigest());
    }
    try expectEqual(digests[0], digests[1]);
}

test "a rollback puts the quests back where they were, and the tracker says what the world says" {
    var stage = try Stage.init();
    defer stage.deinit();
    const session = stage.session;
    try stage.begin();
    const kept = try StateSnapshot.capture(allocator, session);
    defer kept.destroy(session);
    stage.set("has_key", 1);
    try stage.step(4);
    const after = session.stateDigest();
    try kept.restore(session);
    session.resimulating = true;
    stage.set("has_key", 1);
    try stage.step(4);
    session.resimulating = false;
    try expectEqual(after, session.stateDigest());
    try kept.restore(session);
    try stage.step(1);
    try stage.expectSeen("The way to the harbour | - Find the key | - Wake nobody (optional)");
}

test "a quest whose end a rollback takes back is not told as over" {
    var stage = try Stage.init();
    defer stage.deinit();
    const session = stage.session;
    try stage.begin();
    const kept = try StateSnapshot.capture(allocator, session);
    defer kept.destroy(session);
    try expect(try quest_control.end(&session.world, "harbour", .done));
    try stage.step(1);
    var buffer: [2048]u8 = undefined;
    try expect(std.mem.indexOf(u8, try stage.seen(&buffer), ": Done") != null);
    try kept.restore(session);
    try stage.step(1);
    try expectEqual(.on, stage.state("harbour"));
    try stage.expectSeen("The way to the harbour | - Find the key | - Wake nobody (optional)");
}

test "the engine's tracker fits its words in windows of every shape" {
    var stage = try Stage.init();
    defer stage.deinit();
    for ([_][2]u32{ .{ 1920, 1080 }, .{ 1280, 720 }, .{ 800, 600 }, .{ 2560, 1080 }, .{ 720, 1280 } }) |size| {
        const laid = try stage.session.ops().screenLayout(allocator, .{ .screen = "tracker", .width = size[0], .height = size[1] });
        defer Session.freeScreenLayout(allocator, laid);
        for (laid.findings) |finding| {
            std.debug.print("{d}x{d}: {s} {s}: {s}\n", .{ size[0], size[1], finding.rule, finding.widget, finding.detail });
        }
        try expectEqual(@as(usize, 0), laid.findings.len);
        var around: ?api.ScreenWidget = null;
        var rows: usize = 0;
        for (laid.widgets) |widget| {
            if (std.mem.eql(u8, widget.name, "QuestTracker")) around = widget;
            if (std.mem.endsWith(u8, widget.name, "Words")) rows += 1;
        }
        try expectEqual(@as(usize, 3), rows);
        const box = around orelse return error.NoTracker;
        // On the right, and out of the middle of the picture where it is wide.
        const window: f32 = @floatFromInt(size[0]);
        try expect(box.x + box.w <= window and box.x + box.w > window * 0.8);
        try expect(size[0] < size[1] or box.x > window * 0.6);
        for (laid.widgets) |widget| {
            if (widget.text.len == 0) continue;
            try expect(widget.y >= box.y and widget.y + widget.h <= box.y + box.h + 0.5);
        }
    }
    try expect(quest_ops.screen.isMeant(stage.session, "tracker"));
}

test "six long things to do are all in the window, however narrow that is" {
    var stage = try Stage.init();
    defer stage.deinit();
    const session = stage.session;
    const step = "{ \"text\": \"Walk all day to the other side of the island, over the bridge and through the wood, and be back before the lamps of the harbour go out.\" }";
    try session.project.writeFile("quests/walk.quest.json", "{ \"title\": \"The long way round, and back again before it is dark\", \"any_order\": true, \"steps\": [ " ++
        step ++ ", " ++ step ++ ", " ++ step ++ ", " ++ step ++ ", " ++ step ++ ", " ++ step ++ " ] }");
    try stage.begin();
    try quest_control.start(&session.world, "walk", false);
    try stage.step(1);
    for ([_][2]u32{ .{ 390, 844 }, .{ 360, 800 }, .{ 800, 600 }, .{ 1280, 720 }, .{ 1920, 1080 } }) |size| {
        const laid = try session.ops().screenLayout(allocator, .{ .screen = "tracker", .width = size[0], .height = size[1] });
        defer Session.freeScreenLayout(allocator, laid);
        for (laid.findings) |finding| std.debug.print("{d}x{d}: {s} {s}: {s}\n", .{ size[0], size[1], finding.rule, finding.widget, finding.detail });
        try expectEqual(@as(usize, 0), laid.findings.len);
        var rows: usize = 0;
        for (laid.widgets) |widget| {
            try expect(widget.y >= 0 and widget.y + widget.h <= @as(f32, @floatFromInt(size[1])) + 0.5);
            if (std.mem.endsWith(u8, widget.name, "Words")) rows += 1;
        }
        try expectEqual(@as(usize, 6), rows);
    }
}

test "a recorded run with a quest plays back to the same world" {
    var stage = try Stage.init();
    defer stage.deinit();
    const session = stage.session;
    // The key is found by standing on it, so the whole of it is in the world.
    var trigger: components.Timer = .{ .duration = 0.2, .reaction_count = 2 };
    trigger.reactions[0] = .{ .on = .timer, .do = .set_variable };
    components.ui_common.setString(&trigger.reactions[0].target, &trigger.reactions[0].target_len, "met_guard");
    components.ui_common.setString(&trigger.reactions[0].value, &trigger.reactions[0].value_len, "true");
    trigger.reactions[1] = .{ .on = .timer, .do = .set_variable };
    components.ui_common.setString(&trigger.reactions[1].target, &trigger.reactions[1].target_len, "has_key");
    components.ui_common.setString(&trigger.reactions[1].value, &trigger.reactions[1].value_len, "true");
    const bell = try session.world.createNamedEntity("Bell");
    try session.world.setComponent(bell, components.Transform, .{ .position = math.vec3(0, 0, 0) });
    try session.world.setComponent(bell, components.Timer, trigger);
    try session.ops().saveScene(session.scene_path.?);
    var recording = try harness.Replay.init(allocator, .{
        .project = session.project.manifest().name,
        .scene = session.scene_path.?,
        .seed = session.seed,
        .step = Session.fixed_dt,
        .viewport = .{ session.ui_width, session.ui_height },
    });
    defer recording.deinit();
    session.setRecorder(&recording);
    defer session.setRecorder(null);
    try stage.play();
    try stage.step(10);
    try recording.addDigest(session.frame, session.stateDigest());
    try stage.step(30);
    try recording.addDigest(session.frame, session.stateDigest());
    try stage.expectSeen("The way to the harbour | + Find the key | - Pick up three coins 0/3 | - Wake nobody (optional)");
    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try session.project.writeFile("replays/key.replay", text);
    const result = try session.ops().replay(allocator, .{ .path = "replays/key.replay" });
    defer Session.freeReplayResult(allocator, result);
    try expectEqual(@as(?u64, null), result.diverged_frame);
}
