//! **Conversations in a running game**: what `story/talk_runner.zig` does with
//! a world of its own is proved beside it; these are the things only a session
//! has: what is pressed, with keys and with the mouse, the screen with the
//! words, and a run that is taken back or played again.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const harness = @import("../harness/harness.zig");
const giveScreens = @import("story_ops_skip_tests.zig").giveScreens;
const giveScript = @import("story_ops_skip_tests.zig").giveScript;
const input_ops = @import("input_ops.zig");
const quest_ops = @import("quest_ops.zig");
const screen_ops = @import("screen_ops.zig");
const subtitle_ops = @import("subtitle_ops.zig");
const talk_ops = @import("talk_ops.zig");
const ui = @import("../ui/mod.zig");
const talk_control = @import("../story/talk_control.zig");
const timeline_control = @import("../story/timeline_control.zig");
const math = @import("../math/vec.zig");
const wav = @import("../audio/wav.zig");
const world_mod = @import("../ecs/world.zig");
const StateSnapshot = @import("../net/state_snapshot.zig").StateSnapshot;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = world_mod.Entity;
const Talk = components.Talk;
const Transform = components.Transform;
const variables = components.variables_mod;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const path = "talks/gate.talk.json";

pub const gate =
    \\{ "speakers": [ { "id": "guard", "name": "Gatekeeper", "entity": "Guard", "color": [1, 0.8, 0.4] },
    \\                { "id": "hero", "name": "@hero", "entity": "Hero" } ],
    \\  "lines": [
    \\    { "who": "guard", "say": "Nobody goes through here after dark.", "voice": "assets/sfx/halt.wav" },
    \\    { "id": "ask", "who": "guard", "say": "What is it you want, with {coins} coins?", "choices": [
    \\      { "say": "To see the harbour.", "go": "harbour" },
    \\      { "say": "Here is the key.", "if": "has_key", "go": "open" },
    \\      { "say": "To sleep.", "go": "open" },
    \\      { "say": "Nothing.", "go": "end" } ] },
    \\    { "id": "harbour", "who": "hero", "say": "To see the harbour.", "do": "coins -= 1" },
    \\    { "id": "open", "who": "guard", "say": "Go through.", "do": "emit gate_open 3" } ] }
;

/// Steps until the words of a line are out and it may be answered.
const read: u32 = 45;

/// What is on the talk screen of this machine: every widget with words that is seen,
/// as "Name=words", the focused one with a star. An answer's words are on a widget of
/// their own beside its button, and unseen before that is there.
pub fn seenAt(session: *Session, buffer: []u8) ![]const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    if (!session.screens.isShown("talk")) return "";
    const laid = try session.ops().screenLayout(allocator, .{ .screen = "talk", .width = 1280, .height = 720 });
    defer Session.freeScreenLayout(allocator, laid);
    var focused = false;
    var button: []const u8 = "";
    for (laid.widgets) |widget| {
        if (widget.text.len == 0) {
            if (std.mem.startsWith(u8, widget.name, "TalkChoice")) {
                focused = widget.focused;
                button = widget.name;
            }
            continue;
        }
        const beside = std.mem.endsWith(u8, widget.name, "Words");
        const name = if (beside) widget.name[0 .. widget.name.len - "Words".len] else widget.name;
        if (beside and !std.mem.eql(u8, name, button)) continue;
        if (writer.end > 0) try writer.writeAll(" | ");
        try writer.print("{s}{s}={s}", .{ if (widget.focused or (beside and focused)) "*" else "", name, widget.text });
    }
    return writer.buffered();
}

/// A guard and a hero, two variables, a camera, and an entity that speaks the
/// file.
pub const Stage = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    guard: Entity,
    talk: Entity,

    pub fn init(text: []const u8) !Stage {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "Talk", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        session.ui_width = 1280;
        session.ui_height = 720;
        const clip = try wav.blip(allocator, .{}, 0.05, 440, 0.5);
        defer allocator.free(clip);
        try session.project.writeFile("assets/sfx/halt.wav", clip);
        try session.project.writeFile(path, text);
        const world = &session.world;
        const guard = try put(world, "Guard", .{ 0, 0, 0 });
        _ = try put(world, "Hero", .{ 0, 0, 3 });
        const game = try world.createNamedEntity("Game");
        var table: components.Variables = .{};
        table.declare("coins").?.number = 4;
        table.declare("has_key").?.kind = .flag;
        try world.setComponent(game, components.Variables, table);
        const speaking = try world.createNamedEntity("Gate");
        var talk: Talk = .{ .state = .on };
        talk.setFile(path);
        try world.setComponent(speaking, Talk, talk);
        return .{ .tmp = tmp, .root = root, .session = session, .guard = guard, .talk = speaking };
    }

    pub fn put(world: *world_mod.World, name: []const u8, at: [3]f32) !Entity {
        const entity = try world.createNamedEntity(name);
        try world.setComponent(entity, Transform, .{ .position = math.vec3(at[0], at[1], at[2]) });
        return entity;
    }

    pub fn deinit(self: *Stage) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    pub fn play(self: *Stage) !void {
        try self.session.ops().setPlayState(.playing);
    }

    pub fn step(self: *Stage, frames: u32) !void {
        try self.session.ops().step(frames);
    }

    /// A person's tap of `action`, and the step that lets it go.
    pub fn tap(self: *Stage, action: []const u8) !void {
        try self.session.ops().injectInput(.{ .kind = .action, .name = action, .phase = .press, .frames = 4 });
        try self.step(5);
    }

    /// Wait until the line can be answered, and go on.
    pub fn goOn(self: *Stage) !void {
        try self.step(read);
        try self.tap("ui_accept");
    }

    pub fn state(self: *Stage) *Talk {
        return self.session.world.getComponentMut(self.talk, Talk).?;
    }

    pub fn coins(self: *Stage) f64 {
        return variables.getNumber(&self.session.world, "coins").?;
    }

    pub fn seen(self: *Stage, buffer: []u8) ![]const u8 {
        return seenAt(self.session, buffer);
    }

    pub fn expectSeen(self: *Stage, wanted: []const u8) !void {
        var buffer: [2048]u8 = undefined;
        try expectEqualStrings(wanted, try self.seen(&buffer));
    }

    /// The words over the picture, a box a line, their speaker before them.
    pub fn over(self: *Stage, buffer: []u8) ![]const u8 {
        var nodes: std.ArrayList(ui.layout.Node) = .empty;
        defer nodes.deinit(allocator);
        try self.session.presentationNodes(1280, 720, &nodes);
        var writer: std.Io.Writer = .fixed(buffer);
        for (nodes.items) |*node| {
            if (std.mem.eql(u8, node.name, "Subtitle.speaker")) try writer.print("{s}: ", .{node.text});
            if (!std.mem.eql(u8, node.name, "Subtitle.words")) continue;
            // Where its lines break is not what is asked.
            for (node.text) |byte| try writer.writeByte(if (byte == '\n') ' ' else byte);
            try writer.writeByte('\n');
        }
        return writer.buffered();
    }

    pub fn expectOver(self: *Stage, wanted: []const u8) !void {
        var buffer: [2048]u8 = undefined;
        try expectEqualStrings(wanted, try self.over(&buffer));
    }

    pub fn option(self: *Stage, name: []const u8, value: []const u8) !void {
        const settings = try self.session.ops().playerSettings(allocator, .{ .option = name, .value = value });
        defer settings.deinit();
        try expectEqualStrings("", settings.refused);
    }

    /// The middle of a widget of the talk screen, in the window's pixels.
    pub fn middleOf(self: *Stage, name: []const u8) ![2]f32 {
        const laid = try self.session.ops().screenLayout(allocator, .{ .screen = "talk", .width = 1280, .height = 720 });
        defer Session.freeScreenLayout(allocator, laid);
        for (laid.widgets) |widget| {
            if (std.mem.eql(u8, widget.name, name)) return .{ widget.x + widget.w / 2, widget.y + widget.h / 2 };
        }
        return error.NoSuchWidget;
    }

    pub fn mouseTo(self: *Stage, at: [2]f32) !void {
        try self.session.ops().injectInput(.{ .kind = .mouse_move, .x = at[0], .y = at[1] });
    }

    pub fn click(self: *Stage, at: [2]f32) !void {
        try self.session.ops().injectInput(.{ .kind = .mouse_button, .name = "left", .x = at[0], .y = at[1], .phase = .press, .frames = 4 });
    }

    /// How many events of `kind` the trace has that mention `word`.
    pub fn count(self: *Stage, kind: []const u8, word: []const u8) !usize {
        const rows = try self.session.ops().events(allocator, .{ .kind = kind, .max = 500 });
        defer Session.freeEventRecords(allocator, rows);
        var found: usize = 0;
        for (rows) |row| {
            if (std.mem.indexOf(u8, row.detail_json, word) != null) found += 1;
        }
        return found;
    }
};

test "the words come up in the game's own theme, a press goes on, answers are picked with the keys, and the screen goes" {
    var stage = try Stage.init(gate);
    defer stage.deinit();
    try stage.session.ops().setString(.{ .key = "hero", .value = "Mira" });
    try stage.play();
    try stage.step(1);
    try stage.expectSeen("TalkName=Gatekeeper | TalkText=Nobody goes through here after dark. | TalkHint=[Enter]: go on");
    try expectEqual(@as(usize, 1), try stage.count("audio_play", "halt.wav"));
    // It waits for as long as nobody presses.
    try stage.step(200);
    try expectEqual(@as(?usize, 0), stage.state().current());
    try stage.tap("ui_accept");
    // The answers are there once the words are, so nobody picks one unread. The
    // key is not among them.
    try stage.expectSeen("TalkName=Gatekeeper | TalkText=What is it you want, with 4 coins?");
    try stage.step(read);
    try stage.expectSeen("TalkName=Gatekeeper | TalkText=What is it you want, with 4 coins? | *TalkChoice1=To see the harbour. | TalkChoice2=To sleep. | TalkChoice3=Nothing.");
    try stage.tap("ui_down");
    try stage.expectSeen("TalkName=Gatekeeper | TalkText=What is it you want, with 4 coins? | TalkChoice1=To see the harbour. | *TalkChoice2=To sleep. | TalkChoice3=Nothing.");
    try stage.tap("ui_up");
    try stage.tap("ui_accept");
    // The button of what is in hand: an action is pressed on a controller here.
    try stage.expectSeen("TalkName=Mira | TalkText=To see the harbour. | TalkHint=[A]: go on");
    try expectEqual(@as(f64, 3), stage.coins());
    try stage.goOn();
    try stage.goOn();
    try stage.expectSeen("");
    try expectEqual(@as(usize, 1), try stage.count("script_event", "gate_open"));
    try stage.step(60);
    try expectEqual(.off, stage.state().state);
    try expect(!stage.session.screens.isShown("talk"));
    // It is the engine's: the game hears of the conversation, not of its screen.
    try expectEqual(@as(usize, 0), try stage.count("script_event", "screen_"));
}

test "the mouse picks an answer as the keys do, and goes on with a click anywhere" {
    var stage = try Stage.init(gate);
    defer stage.deinit();
    try stage.play();
    try stage.step(read);
    // With nothing to answer, a click is the press that goes on.
    try stage.click(.{ 40, 40 });
    try stage.step(5);
    try expectEqual(@as(?usize, 1), stage.state().current());
    try stage.step(read);
    // Over the third answer the focus walks there, a press a step.
    const third = try stage.middleOf("TalkChoice3");
    try stage.mouseTo(third);
    try stage.step(5);
    try expectEqual(@as(?u8, 3), stage.state().focusOf(0));
    // At rest it leaves the choice to the keys.
    try stage.tap("ui_up");
    try expectEqual(@as(?u8, 2), stage.state().focusOf(0));
    try stage.step(20);
    try expectEqual(@as(?u8, 2), stage.state().focusOf(0));
    // A click beside the answers is none of them.
    try stage.click(.{ 40, 40 });
    try stage.step(20);
    try expectEqual(@as(?usize, 1), stage.state().current());
    // One on an answer is that one, wherever the focus was.
    try stage.click(try stage.middleOf("TalkChoice1"));
    try stage.step(8);
    try expectEqual(@as(?usize, 2), stage.state().current());
    try expectEqual(@as(f64, 3), stage.coins());
}

test "a game that keeps the cursor to itself gives it back while there is something to answer, and no longer" {
    var stage = try Stage.init(gate);
    defer stage.deinit();
    const session = stage.session;
    try stage.play();
    session.cursor_locked = true;
    try stage.step(read);
    try expect(!session.screens.wantsCursor());
    try stage.tap("ui_accept");
    // The answers are not out before the words are read.
    try expect(!session.screens.wantsCursor());
    try stage.step(read);
    try expect(session.screens.wantsCursor());
    try stage.click(try stage.middleOf("TalkChoice1"));
    try stage.step(8);
    try expectEqual(@as(?usize, 2), stage.state().current());
    try expect(!session.screens.wantsCursor());
}

test "a conversation has the players' actions while it is on; words in passing leave them" {
    {
        var stage = try Stage.init(gate);
        defer stage.deinit();
        try stage.play();
        try stage.session.ops().injectInput(.{ .kind = .action, .name = "fire", .phase = .press, .frames = 200 });
        try stage.step(10);
        try expect(!input_ops.actionIsDown(stage.session, "fire"));
        talk_control.stop(&stage.session.world, stage.talk);
        try stage.step(300);
        try expect(!stage.session.screens.isShown("talk"));
        try stage.session.ops().injectInput(.{ .kind = .action, .name = "fire", .phase = .press, .frames = 5 });
        try stage.step(2);
        try expect(input_ops.actionIsDown(stage.session, "fire"));
    }
    var stage = try Stage.init(
        \\{ "aside": true, "speakers": [ { "id": "guard", "name": "Gatekeeper" } ],
        \\  "lines": [ { "who": "guard", "say": "Cold tonight.", "for": 2 }, { "who": "guard", "say": "And wet.", "for": 2 } ] }
    );
    defer stage.deinit();
    try stage.play();
    try stage.session.ops().injectInput(.{ .kind = .action, .name = "fire", .phase = .press, .frames = 30 });
    try stage.step(10);
    try expect(input_ops.actionIsDown(stage.session, "fire"));
    try stage.expectOver("Gatekeeper: Cold tonight.\n");
    // Nobody's press moves it on.
    try stage.tap("ui_accept");
    try stage.expectOver("Gatekeeper: Cold tonight.\n");
    try stage.step(120);
    try stage.expectOver("Gatekeeper: And wet.\n");
    try stage.step(120);
    try stage.expectOver("");
    try stage.expectSeen("");
}

test "one key pauses and hurries: a tap of it pauses under the words, held it goes to the question" {
    var stage = try Stage.init(gate);
    defer stage.deinit();
    const session = stage.session;
    var screens: components.Screens = .{ .screen_count = 1 };
    screens.screens[0].setName("pause");
    components.ui_common.setString(&screens.pause_screen, &screens.pause_screen_len, "pause");
    try session.world.setComponent(try session.world.createNamedEntity("Screens"), components.Screens, screens);
    try stage.play();
    try stage.step(read);
    try session.ops().injectInput(.{ .kind = .key, .name = "Escape", .phase = .press, .frames = 5 });
    try stage.step(7);
    try expect(session.screens.isShown("pause") and session.screens.isShown("talk"));
    // Under a menu the conversation stands, and the press that closes the menu
    // is not one of its own.
    const stood = stage.state().time;
    try stage.step(20);
    try expectEqual(stood, stage.state().time);
    try stage.tap("ui_accept");
    try expect(!session.screens.isShown("pause"));
    try stage.step(2);
    try expect(stage.state().time > stood);
    try expectEqual(@as(?usize, 0), stage.state().current());
    // Held, it goes to the question, where it stands, and nothing pauses.
    try session.ops().injectInput(.{ .kind = .key, .name = "Escape", .phase = .press, .frames = 60 });
    try stage.step(20);
    var buffer: [2048]u8 = undefined;
    try expect(std.mem.indexOf(u8, try stage.seen(&buffer), "SkipText=Hold [Esc] to skip") != null);
    try stage.step(70);
    try expectEqual(@as(?usize, 1), stage.state().current());
    try expect(!session.screens.isShown("pause"));
}

test "a game that lists a talk screen of its own has that one filled, whatever its widgets are" {
    var stage = try Stage.init(gate);
    defer stage.deinit();
    const session = stage.session;
    try session.project.writeFile("ui/words.json",
        \\{ "zigame_scene": 1, "entities": [
        \\  { "id": 0, "name": "Screen", "parent": null, "components": { "Screen": { "name": "talk", "pauses_world": false, "captures_input": false } } },
        \\  { "id": 1, "name": "TalkText", "parent": 0, "components": { "Button": { "label": "", "size": [400, 40] } } },
        \\  { "id": 2, "name": "TalkChoice1", "parent": 0, "components": { "Text": { "text": "", "size": [400, 40], "offset": [0, 60] } } },
        \\  { "id": 3, "name": "TalkChoice2", "parent": 0, "components": { "Text": { "text": "", "size": [400, 40], "offset": [0, 120] } } } ] }
    );
    var screens: components.Screens = .{ .screen_count = 1 };
    screens.screens[0].setName("talk");
    screens.screens[0].setPath("ui/words.json");
    try session.world.setComponent(try session.world.createNamedEntity("Screens"), components.Screens, screens);
    try stage.play();
    try stage.step(1);
    try stage.expectSeen("TalkText=Nobody goes through here after dark.");
    try stage.goOn();
    try stage.step(read);
    try stage.expectSeen("TalkText=What is it you want, with 4 coins? | TalkChoice1=To see the harbour. | TalkChoice2=To sleep.");
    // The game took it down itself: it is put up again for the next words, and
    // when the conversation ends it is taken down once.
    talk_control.stop(&session.world, stage.talk);
    try stage.step(60);
    try expect(!session.screens.isShown("talk"));
    try expectEqual(@as(usize, 1), try stage.count("script_event", "screen_shown"));
    try expectEqual(@as(usize, 1), try stage.count("script_event", "screen_hidden"));
}

test "a game's own screen called talk keeps its words until somebody says something on it" {
    var stage = try Stage.init(gate);
    defer stage.deinit();
    const session = stage.session;
    try session.project.writeFile("ui/words.json",
        \\{ "zigame_scene": 1, "entities": [
        \\  { "id": 0, "name": "Screen", "parent": null, "components": { "Screen": { "name": "talk", "pauses_world": false, "captures_input": false } } },
        \\  { "id": 1, "name": "TalkText", "parent": 0, "components": { "Text": { "text": "The mayor speaks at noon.", "size": [400, 40] } } } ] }
    );
    var screens: components.Screens = .{ .screen_count = 1 };
    screens.screens[0].setName("talk");
    screens.screens[0].setPath("ui/words.json");
    screens.screens[0].show_on_start = true;
    try session.world.setComponent(try session.world.createNamedEntity("Screens"), components.Screens, screens);
    stage.state().state = .off;
    try session.ops().saveScene("scenes/main.json");
    try session.startGame();
    try stage.step(5);
    try stage.expectSeen("TalkText=The mayor speaks at noon.");
    // A level that begins again has it as it was, too.
    try session.ops().loadScene("scenes/main.json");
    session.resumeGameAfterLoad();
    try stage.step(5);
    try stage.expectSeen("TalkText=The mayor speaks at noon.");
    // Somebody speaks: it is theirs from then on, and empty when nobody does.
    const speaking = @import("engine_screens.zig").find(&session.world, "Gate").?;
    talk_control.start(&session.world, speaking, null);
    try stage.step(1);
    try stage.expectSeen("TalkText=Nobody goes through here after dark.");
    talk_control.stop(&session.world, speaking);
    try stage.step(5);
    try stage.expectSeen("");
}

test "words are seen, and the quests' tracker with them, however many screens the game has up" {
    for ([_][]const u8{
        "{ \"hud\": true, \"speakers\": [ { \"id\": \"guard\", \"name\": \"Guard\" } ], \"lines\": [ { \"who\": \"guard\", \"say\": \"Halt!\" } ] }",
        "{ \"aside\": true, \"speakers\": [ { \"id\": \"guard\", \"name\": \"Guard\" } ], \"lines\": [ { \"who\": \"guard\", \"say\": \"Halt!\" } ] }",
    }, [_]bool{ false, true }) |text, in_passing| {
        var stage = try Stage.init(text);
        defer stage.deinit();
        const session = stage.session;
        // As many as a game may have up.
        var name_buffers: [ui.stack.max_shown][8]u8 = undefined;
        var names: [ui.stack.max_shown][]const u8 = undefined;
        for (&names, &name_buffers, 1..) |*name, *buffer, number| name.* = try std.fmt.bufPrint(buffer, "s{d}", .{number});
        const last = names[names.len - 1];
        _ = try giveScreens(session, &names, false);
        try session.project.writeFile("quests/harbour.quest.json", "{ \"title\": \"The harbour\", \"steps\": [ { \"text\": \"Find the key\" } ] }");
        var quests: components.Quests = .{};
        quests.quests[quests.take("harbour").?].state = .on;
        quests.setTracked("harbour");
        try session.world.setComponent(try session.world.createNamedEntity("Quests"), components.Quests, quests);
        try stage.play();
        for (names[0 .. names.len - 1]) |name| try session.ops().showScreen(.{ .name = name });
        try stage.step(5);
        try expect(session.screens.isShown("tracker"));
        // They take none of the places the game's own have: the last one is still free.
        try session.ops().showScreen(.{ .name = last });
        for (names) |name| try expect(session.screens.isShown(name));
        try std.testing.expectError(error.TooManyScreens, session.screens.push("one_more", ""));
        // And with none left, what a story puts up by itself has its own.
        session.screens.clear();
        for (names) |name| try session.ops().showScreen(.{ .name = name });
        try stage.step(5);
        try expect(session.screens.isShown("tracker"));
        // Who speaks in passing does it in a subtitle.
        if (in_passing) try stage.expectOver("Guard: Halt!\n") else try stage.expectSeen("TalkName=Guard | TalkText=Halt! | TalkHint=[Enter]: go on");
    }
}

test "a game's own talk screen that does not load is no reason for silence: the engine's comes up" {
    var stage = try Stage.init(gate);
    defer stage.deinit();
    const session = stage.session;
    const listed = try giveScreens(session, &.{"talk"}, false);
    try session.project.writeFile(listed.screens[0].getPath(), "{ \"zigame_scene\": 1, \"entities\": [ ");
    try stage.play();
    try stage.step(1);
    try stage.expectSeen("TalkName=Gatekeeper | TalkText=Nobody goes through here after dark. | TalkHint=[Enter]: go on");
}

test "somebody is spoken to with a switch and a row: the press that starts it is no answer" {
    var stage = try Stage.init(gate);
    defer stage.deinit();
    const world = &stage.session.world;
    stage.state().state = .off;
    try world.setComponent(stage.session.findEntityByName("Hero").?, components.Tag, .init("player"));
    var spoken_to: components.Switch = .{ .trigger = .interact, .size = math.vec3(4, 4, 4), .reaction_count = 1 };
    spoken_to.reactions[0] = .{ .on = .enter, .do = .start_talk };
    components.ui_common.setString(&spoken_to.reactions[0].target, &spoken_to.reactions[0].target_len, "Gate");
    try world.setComponent(stage.guard, components.Switch, spoken_to);
    try stage.play();
    try stage.step(10);
    try expectEqual(.off, stage.state().state);
    try stage.tap("interact");
    try expectEqual(@as(?usize, 0), stage.state().current());
    // Pressed again it is the conversation's: it is not begun anew.
    const spoken = stage.state().time;
    try stage.tap("interact");
    try expect(stage.state().time > spoken);
}

/// Two seconds of a film in which a door is heard and somebody says something.
const sea_film =
    \\{ "length": 6, "shots": [ { "at": 0, "position": [0, 2, 9], "look_at": "Guard" } ],
    \\  "sounds": [ { "at": 1, "sound": "assets/door.wav" } ],
    \\  "lines": [ { "at": 1, "for": 2, "who": "Mira", "text": "There it is, the sea." },
    \\             { "at": 4, "for": 1, "text": "Nobody speaks." } ] }
;

/// The scene of `stage` with this film in it, playing, and nobody asking anything.
fn withFilm(stage: *Stage, film: []const u8) !void {
    const session = stage.session;
    stage.state().state = .off;
    try session.project.writeFile("timelines/sea.timeline.json", film);
    const entity = try session.world.createNamedEntity("Film");
    var line: components.Timeline = .{ .state = .playing };
    line.setFile("timelines/sea.timeline.json");
    try session.world.setComponent(entity, components.Timeline, line);
}

test "what a film says is a subtitle like any other: the player has them as they like, and the trace has a row for each" {
    var stage = try Stage.init(gate);
    defer stage.deinit();
    try withFilm(&stage, sea_film);
    try stage.play();
    try stage.step(90);
    try stage.expectOver("Mira: There it is, the sea.\n");
    try stage.option("subtitles.speaker", "off");
    try stage.expectOver("There it is, the sea.\n");
    try stage.option("subtitles", "off");
    try stage.expectOver("");
    try stage.option("subtitles", "on");
    try stage.option("subtitles.speaker", "on");
    try stage.step(180);
    try stage.expectOver("Nobody speaks.\n");
    // On or off, whoever reads the run reads each of them once.
    try expectEqual(@as(usize, 1), try stage.count("subtitle", "There it is, the sea."));
    try expectEqual(@as(usize, 1), try stage.count("subtitle", "Nobody speaks."));
    try expect(stage.session.subtitles.isUsed());
}

test "a film's sound has the words the project gives it, and they go with the film" {
    var stage = try Stage.init(gate);
    defer stage.deinit();
    try stage.session.project.writeFile("subtitles.json", "{ \"sounds\": { \"assets/door.wav\": { \"text\": \"[a door slams]\", \"seconds\": 9 } } }");
    subtitle_ops.load(stage.session);
    try withFilm(&stage, sea_film);
    try stage.play();
    try stage.step(90);
    // What is said is nearest to the edge, where the newest words are.
    try stage.expectOver("[a door slams]\nMira: There it is, the sea.\n");
    timeline_control.stop(&stage.session.world, stage.session.findEntityByName("Film").?);
    try stage.step(2);
    try stage.expectOver("");
}

test "other words stand over the box of whoever speaks, never behind it" {
    var stage = try Stage.init(gate);
    defer stage.deinit();
    const session = stage.session;
    try stage.play();
    try stage.step(read);
    subtitle_ops.say(session, .{ .text = "[thunder]" });
    for ([_][2]u32{ .{ 1920, 1080 }, .{ 1280, 720 }, .{ 800, 600 }, .{ 390, 844 } }) |size| {
        var nodes: std.ArrayList(ui.layout.Node) = .empty;
        defer nodes.deinit(allocator);
        try session.presentationNodes(size[0], size[1], &nodes);
        var box: ?ui.layout.Rect = null;
        var thunder: ?ui.layout.Rect = null;
        for (nodes.items) |*node| {
            if (std.mem.eql(u8, node.name, "TalkBox")) box = node.rect;
            if (std.mem.eql(u8, node.name, "Subtitle")) thunder = node.rect;
        }
        try expect(thunder.?.y >= 0 and thunder.?.bottom() <= box.?.y);
    }
}

test "the way to skip a film is asked for with any press, and is there for a while" {
    var stage = try Stage.init(gate);
    defer stage.deinit();
    try withFilm(&stage, "{ \"length\": 6, \"shots\": [ { \"at\": 0, \"position\": [0, 2, 9], \"look_at\": \"Guard\" } ] }");
    try stage.play();
    try stage.step(30);
    try stage.expectSeen("");
    try stage.tap("jump");
    try stage.expectSeen("SkipText=Hold [B] to skip");
    try stage.step(200);
    try stage.expectSeen("");
}

test "Stop takes the words down, and Play begins the same conversation again" {
    var stage = try Stage.init(gate);
    defer stage.deinit();
    const before = stage.session.stateDigest();
    var digests: [2]u64 = undefined;
    for (&digests) |*digest| {
        try stage.play();
        try stage.goOn();
        try stage.step(read);
        try expect(stage.session.screens.isShown("talk"));
        digest.* = stage.session.stateDigest();
        try stage.session.ops().setPlayState(.stopped);
        try expect(!stage.session.screens.isShown("talk"));
        try expectEqual(before, stage.session.stateDigest());
    }
    try expectEqual(digests[0], digests[1]);
}

test "a script that names a line or an answer the file has not ends the conversation, and nothing else" {
    const cases = [_][]const u8{ "line = 99", "line = 2147483647", "line = -90", "offered = -1, focus = \"9999\"", "offered = 2147483647, ready = -1, time = 3599" };
    for (cases) |wrong| {
        errdefer std.debug.print("with {s}\n", .{wrong});
        var stage = try Stage.init(gate);
        defer stage.deinit();
        const session = stage.session;
        const text = try std.fmt.allocPrint(allocator,
            \\local left = 60
            \\function on_update(self)
            \\  left = left - 1
            \\  if left == 0 or left == 10 then zigame.world.find("Gate"):set("Talk", {{ {s} }}) end
            \\end
        , .{wrong});
        defer allocator.free(text);
        try giveScript(session, "scripts/wrong.lua", text);
        try stage.play();
        // It is drawn as well: the box is filled from what the script left.
        for (0..90) |_| {
            try stage.step(1);
            if (!session.screens.isShown("talk")) continue;
            const laid = try session.ops().screenLayout(allocator, .{ .screen = "talk", .width = 1280, .height = 720 });
            Session.freeScreenLayout(allocator, laid);
        }
        if (std.mem.startsWith(u8, wrong, "line")) {
            // Over, but for the picture on its way back.
            try expect(session.world.getComponent(stage.talk, Talk).?.state != .on);
            try expect(!session.screens.isShown("talk"));
        }
    }
}

test "a rollback puts a conversation back where it was, and the screen says what the world says" {
    var stage = try Stage.init(gate);
    defer stage.deinit();
    const session = stage.session;
    try stage.play();
    try stage.step(1);
    const kept = try StateSnapshot.capture(allocator, session);
    defer kept.destroy(session);
    const before = session.stateDigest();
    try stage.step(40);
    stage.state().hurried = true;
    try stage.step(20);
    const after = session.stateDigest();
    try expectEqual(@as(?usize, 1), stage.state().current());
    try kept.restore(session);
    try expectEqual(before, session.stateDigest());
    session.resimulating = true;
    try stage.step(40);
    stage.state().hurried = true;
    try stage.step(20);
    session.resimulating = false;
    try expectEqual(after, session.stateDigest());
    // Whatever was run again. A voice in one: `net/rollback_story_tests.zig`.
    try stage.step(read);
    var buffer: [2048]u8 = undefined;
    try expect(std.mem.indexOf(u8, try stage.seen(&buffer), "*TalkChoice1=To see the harbour.") != null);
}

test "a recorded run with keys and the mouse plays back to the same world" {
    var stage = try Stage.init(gate);
    defer stage.deinit();
    const session = stage.session;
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
    try stage.goOn();
    try stage.step(read);
    try recording.addDigest(session.frame, session.stateDigest());
    try stage.mouseTo(try stage.middleOf("TalkChoice3"));
    try stage.step(8);
    try stage.click(try stage.middleOf("TalkChoice2"));
    try stage.step(12);
    try recording.addDigest(session.frame, session.stateDigest());
    try expectEqual(@as(?usize, 3), stage.state().current());
    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try session.project.writeFile("replays/gate.replay", text);
    const result = try session.ops().replay(allocator, .{ .path = "replays/gate.replay" });
    defer Session.freeReplayResult(allocator, result);
    try expectEqual(@as(?u64, null), result.diverged_frame);
    // The replay op steps the last row's own frame too.
    try stage.step(1);
    try expectEqual(session.stateDigest(), result.final_digest);
}

test "the engine's talk screen fits its words and answers in windows of every shape" {
    var stage = try Stage.init(gate);
    defer stage.deinit();
    for ([_][2]u32{ .{ 1920, 1080 }, .{ 1280, 720 }, .{ 800, 600 }, .{ 2560, 1080 }, .{ 720, 1280 } }) |size| {
        const laid = try stage.session.ops().screenLayout(allocator, .{ .screen = "talk", .width = size[0], .height = size[1] });
        defer Session.freeScreenLayout(allocator, laid);
        for (laid.findings) |finding| {
            std.debug.print("{d}x{d}: {s} {s}: {s}\n", .{ size[0], size[1], finding.rule, finding.widget, finding.detail });
        }
        try expectEqual(@as(usize, 0), laid.findings.len);
        var box: ?api.ScreenWidget = null;
        for (laid.widgets) |widget| if (std.mem.eql(u8, widget.name, "TalkBox")) {
            box = widget;
        };
        const around = box orelse return error.NoBox;
        var answers: usize = 0;
        for (laid.widgets) |widget| {
            if (!std.mem.startsWith(u8, widget.name, "TalkChoice") or widget.text.len == 0) continue;
            answers += 1;
            try expect(widget.y >= around.y and widget.y + widget.h <= around.y + around.h);
            try expect(widget.x >= around.x and widget.x + widget.w <= around.x + around.w);
        }
        try expectEqual(@as(usize, 3), answers);
        try expect(around.x >= 0 and around.y >= 0);
        try expect(around.x + around.w <= @as(f32, @floatFromInt(size[0])) and around.y + around.h <= @as(f32, @floatFromInt(size[1])));
    }
    try expect(talk_ops.screen.isMeant(stage.session, "talk"));
}

test "a long question with eight long answers is all in the window, however narrow that is" {
    const long = "{ \"say\": \"I have walked all day from the other side of the island, over the bridge and through the wood, and I will not turn round now that I can see the light of the harbour.\", \"go\": \"end\" }, ";
    var stage = try Stage.init("{ \"speakers\": [ { \"id\": \"guard\", \"name\": \"Gatekeeper\" } ], \"lines\": [ { \"id\": \"ask\", \"who\": \"guard\", \"say\": \"" ++
        "What is it you want here after dark, when every honest man and woman of this town has been asleep behind a locked door for hours and the lamps are out? Speak, and speak the truth." ++
        "\", \"choices\": [ " ++ long ++ long ++ long ++ long ++ long ++ long ++ long ++ "{ \"say\": \"To sleep.\", \"go\": \"end\" } ] } ] }");
    defer stage.deinit();
    try stage.play();
    try stage.step(read);
    const plenty = [2]u32{ 1920, 1080 };
    for ([_][2]u32{ .{ 390, 844 }, .{ 360, 800 }, .{ 540, 1200 }, .{ 800, 600 }, .{ 1280, 720 }, plenty }) |size| {
        const laid = try stage.session.ops().screenLayout(allocator, .{ .screen = "talk", .width = size[0], .height = size[1] });
        defer Session.freeScreenLayout(allocator, laid);
        for (laid.findings) |finding| std.debug.print("{d}x{d}: {s} {s}: {s}\n", .{ size[0], size[1], finding.rule, finding.widget, finding.detail });
        try expectEqual(@as(usize, 0), laid.findings.len);
        var below: f32 = 0;
        var answers: usize = 0;
        for (laid.widgets) |widget| {
            if (!std.mem.startsWith(u8, widget.name, "Talk")) continue;
            try expect(widget.y >= 0 and widget.y + widget.h <= @as(f32, @floatFromInt(size[1])) + 0.5);
            try expect(widget.x >= 0 and widget.x + widget.w <= @as(f32, @floatFromInt(size[0])) + 0.5);
            if (!std.mem.startsWith(u8, widget.name, "TalkChoice") or widget.text.len > 0 or std.mem.eql(u8, widget.name, "TalkChoices")) continue;
            try expect(widget.y >= below - 0.5);
            below = widget.y + widget.h;
            answers += 1;
        }
        try expectEqual(@as(usize, 8), answers);
    }
    // The letters are smaller only where there is no room, and only for as long.
    const session = stage.session;
    for ([_][2]u32{ plenty, .{ 360, 800 } }, [_]bool{ true, false }) |size, is_plain| {
        session.ui_width = size[0];
        session.ui_height = size[1];
        const instance = session.screens.find("talk").?;
        _ = try screen_ops.screenNodes(session, instance, size[0], size[1]);
        try expectEqual(is_plain, instance.view.larger() == 1);
        try expect(instance.view.larger() >= 0.5);
    }
    const parts: @import("story_screen.zig").Parts = .{ .world = &session.screens.find("talk").?.world };
    for (2..9) |number| {
        var buffer: [16]u8 = undefined;
        @constCast(&parts).show(try std.fmt.bufPrint(&buffer, "TalkRow{d}", .{number}), false);
    }
    _ = try screen_ops.screenNodes(session, session.screens.find("talk").?, 360, 800);
    try expectEqual(@as(f32, 1), session.screens.find("talk").?.view.larger());
}

test "larger letters are the talk box's as well, as far as the window has room" {
    var stage = try Stage.init(gate);
    defer stage.deinit();
    const session = stage.session;
    try stage.play();
    try stage.step(read);
    session.ui_width = 1920;
    session.ui_height = 1080;
    const instance = session.screens.find("talk").?;
    try stage.option("text.size", "1.5");
    _ = try screen_ops.screenNodes(session, instance, 1920, 1080);
    try expectEqual(@as(f32, 1.5), instance.view.larger());
}

test "an answer that is too long for one line is a taller button, and the next one begins under it" {
    var stage = try Stage.init(
        \\{ "speakers": [ { "id": "guard", "name": "Gatekeeper", "entity": "Guard" } ],
        \\  "lines": [ { "id": "ask", "who": "guard", "say": "Well?", "choices": [
        \\    { "say": "I have walked all day from the other side of the island, and I will not turn round now.", "go": "end" },
        \\    { "say": "Nothing.", "go": "end" } ] } ] }
    );
    defer stage.deinit();
    stage.session.ui_width = 720;
    stage.session.ui_height = 1280;
    try stage.play();
    try stage.step(read);
    for ([_][2]u32{ .{ 720, 1280 }, .{ 1920, 1080 } }, [_]bool{ true, false }) |size, wraps| {
        const laid = try stage.session.ops().screenLayout(allocator, .{ .screen = "talk", .width = size[0], .height = size[1] });
        defer Session.freeScreenLayout(allocator, laid);
        for (laid.findings) |finding| std.debug.print("{d}x{d}: {s} {s}: {s}\n", .{ size[0], size[1], finding.rule, finding.widget, finding.detail });
        try expectEqual(@as(usize, 0), laid.findings.len);
        var buttons: [2]api.ScreenWidget = undefined;
        var found: usize = 0;
        for (laid.widgets) |widget| {
            if (!std.mem.eql(u8, widget.name, "TalkChoice1") and !std.mem.eql(u8, widget.name, "TalkChoice2")) continue;
            if (found == buttons.len) return error.TooManyAnswers;
            buttons[found] = widget;
            found += 1;
        }
        try expectEqual(buttons.len, found);
        try expect(buttons[1].y >= buttons[0].y + buttons[0].h);
        try expectEqual(wraps, buttons[0].h > buttons[1].h * 1.3);
    }
}
