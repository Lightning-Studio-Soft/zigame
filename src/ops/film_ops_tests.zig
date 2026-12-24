//! **What a film has over the game's picture**: the widgets of a frame, in the
//! order they are painted, as the window, the browser and a screenshot get them.
const std = @import("std");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const film_ops = @import("film_ops.zig");
const input_ops = @import("input_ops.zig");
const quest_control = @import("../story/quest_control.zig");
const timeline_control = @import("../story/timeline_control.zig");
const tick_ops = @import("tick_ops.zig");
const ui = @import("../ui/mod.zig");
const ui_frame = @import("../web/ui_frame.zig");
const FilmStage = @import("story_ops_tests.zig").Stage;
const talk_tests = @import("talk_ops_tests.zig");
const TalkStage = talk_tests.Stage;

const Session = ops_mod.Session;
const Timeline = components.Timeline;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Everything a window has on it, first the lowest.
const Painted = struct {
    nodes: std.ArrayList(ui.layout.Node) = .empty,

    fn of(session: *Session, width: u32, height: u32) !Painted {
        var self: Painted = .{};
        errdefer self.deinit();
        try session.presentationNodes(width, height, &self.nodes);
        return self;
    }

    fn deinit(self: *Painted) void {
        self.nodes.deinit(allocator);
    }

    fn find(self: *const Painted, name: []const u8) ?usize {
        for (self.nodes.items, 0..) |node, index| if (std.mem.eql(u8, node.name, name)) return index;
        return null;
    }

    fn count(self: *const Painted, name: []const u8) usize {
        var found: usize = 0;
        for (self.nodes.items) |node| found += @intFromBool(std.mem.eql(u8, node.name, name));
        return found;
    }
};

/// Whether a widget called `name` is on a window of 1280 by 720.
fn isSeen(session: *Session, name: []const u8) !bool {
    var painted = try Painted.of(session, 1280, 720);
    defer painted.deinit();
    return painted.find(name) != null;
}

/// How thick the two bars are, across the window or down its sides.
fn barsOf(session: *Session, width: u32, height: u32) !struct { rows: f32 = 0, columns: f32 = 0 } {
    var painted = try Painted.of(session, width, height);
    defer painted.deinit();
    const first = painted.find("film bar") orelse return .{};
    try expectEqual(@as(usize, 2), painted.count("film bar"));
    const near = painted.nodes.items[first].rect;
    const far = painted.nodes.items[first + 1].rect;
    try expectEqual(near.w, far.w);
    try expectEqual(near.h, far.h);
    try expectEqual([2]f32{ 0, 0 }, .{ near.x, near.y });
    try expectEqual([2]f32{ @floatFromInt(width), @floatFromInt(height) }, .{ far.x + far.w, far.y + far.h });
    try expectEqual([4]f32{ 0, 0, 0, 1 }, painted.nodes.items[first].color);
    return if (near.w == @as(f32, @floatFromInt(width))) .{ .rows = near.h } else .{ .columns = near.w };
}

/// A `Screens` of the scene with these names, their files in `ui/`.
fn list(session: *Session, names: []const []const u8) !void {
    var screens: components.Screens = .{ .screen_count = @intCast(names.len) };
    for (names, 0..) |name, index| screens.screens[index].setName(name);
    const entity = try session.world.createNamedEntity("Screens");
    try session.world.setComponent(entity, components.Screens, screens);
}

/// Four seconds with bars: in shot, then at three the glide back to the player's
/// camera begins.
const with_bars =
    \\{ "length": 4, "bars": 2.39, "shots": [ { "at": 0, "position": [0, 2, 9], "look_at": "Gate" }, { "at": 3, "camera": "game", "blend": 0.8 } ] }
;

test "the bars give the picture the shape its file asks for in a window of any shape; they come in and go again" {
    var stage = try FilmStage.init(with_bars);
    defer stage.deinit();
    const session = stage.session;
    try stage.play();
    try stage.step(15);
    // A quarter of a second: half in.
    try expectEqual(@as(f32, 69), (try barsOf(session, 1920, 1080)).rows);
    try stage.step(45);
    try expectEqual(@as(f32, 138), (try barsOf(session, 1920, 1080)).rows);
    // Taller than wide, and wider than the film.
    try expectEqual(@as(f32, 489), (try barsOf(session, 720, 1280)).rows);
    try expectEqual(@as(f32, 261), (try barsOf(session, 1000, 200)).columns);
    // The camera is on its way to the player's, and the bars on theirs out.
    try stage.step(135);
    try expectEqual(@as(f32, 69), (try barsOf(session, 1920, 1080)).rows);
    try stage.step(20);
    try expectEqual(@as(f32, 0), (try barsOf(session, 1920, 1080)).rows);
}

test "a subtitle is whole in the dark below the picture, or whole on the picture, in a window of any shape" {
    var stage = try FilmStage.init(
        \\{ "length": 9, "bars": 2.39, "shots": [ { "at": 0, "position": [0, 2, 9], "look_at": "Gate" } ],
        \\  "lines": [ { "at": 1, "for": 1, "who": "Keeper", "text": "Halt!" }, { "at": 3, "for": 1, "text": "Halt!" },
        \\             { "at": 5, "for": 1, "who": "Keeper", "text": "NOBODY GOES THROUGH HERE AFTER DARK, NOT WITH A COIN AND NOT WITH A GOOD WORD, UNLESS THEY HAVE THE KEY MY BROTHER LET FALL INTO THE WELL BEHIND THE MILL, AND I DO NOT SEE ONE ON YOU." } ] }
    );
    defer stage.deinit();
    const session = stage.session;
    try stage.play();
    var steps: u32 = 0;
    for ([_]u32{ 90, 210, 330 }) |step| {
        try stage.step(step - steps);
        steps = step;
        for ([_][2]u32{ .{ 1920, 1080 }, .{ 1280, 720 }, .{ 800, 600 }, .{ 720, 1280 } }) |window| {
            const high: f32 = @floatFromInt(window[1]);
            const edge = high - (try barsOf(session, window[0], window[1])).rows;
            var painted = try Painted.of(session, window[0], window[1]);
            defer painted.deinit();
            const box = painted.nodes.items[painted.find("Subtitle").?].rect;
            const top = box.y;
            const bottom = box.bottom();
            errdefer std.debug.print("{d}x{d} at step {d}: the words from {d:.1} to {d:.1}, the bar from {d:.1}\n", .{ window[0], window[1], step, top, bottom, edge });
            try expect(edge < high and box.h > 0 and box.w > 0);
            const is_in_the_dark = top >= edge and bottom <= high;
            try expect(is_in_the_dark or (bottom <= edge and top > 0));
            // One line goes into the dark, and more have no room there in a wide window.
            if (step < 330) try expect(is_in_the_dark) else if (window[0] >= 1280) try expect(!is_in_the_dark);
        }
    }
}

test "a film has the picture for itself: the game's HUD and labels are gone from its first picture, and back when the players have the game back" {
    var stage = try FilmStage.init(with_bars);
    defer stage.deinit();
    const session = stage.session;
    try list(session, &.{"hud"});
    var sign: components.Label = .{ .world = true };
    sign.setText("Gate 7");
    try session.world.setComponent(stage.gate, components.Label, sign);
    try session.ops().showScreen(.{ .name = "hud" });
    stage.timeline().state = .stopped;
    try stage.play();
    try stage.step(5);
    try expect(try isSeen(session, "Counter") and !session.hidesLabels());

    stage.timeline().state = .playing;
    try stage.step(1);
    try expect(!try isSeen(session, "Counter") and session.hidesLabels());
    // It is up all the same, for the game that asks.
    try expect(session.screens.isShown("hud"));
    var page: std.Io.Writer.Allocating = .init(allocator);
    defer page.deinit();
    try ui_frame.write(allocator, session, 1280, 720, &page);
    try expect(std.mem.indexOf(u8, page.written(), "Gate 7") == null);

    try stage.step(177);
    try expect(stage.timeline().time < 3 and !try isSeen(session, "Counter") and session.hidesLabels());
    try stage.step(3);
    try expect(try isSeen(session, "Counter") and !session.hidesLabels());
    // The camera is still on its way.
    try expect(stage.timeline().pictured >= 0);
}

test "a film that stays on its last picture has the players' input and no HUD until it is stopped" {
    var stage = try FilmStage.init(
        \\{ "length": 1, "bars": 2.39, "shots": [ { "at": 0, "position": [0, 2, 9], "look_at": "Gate" } ] }
    );
    defer stage.deinit();
    const session = stage.session;
    try list(session, &.{"hud"});
    try session.ops().showScreen(.{ .name = "hud" });
    stage.timeline().hold = true;
    try stage.play();
    try stage.step(120);
    try stage.hold("fire", 200);
    try stage.step(2);
    try expect(stage.timeline().isOn() and stage.timeline().time == 1);
    try expect(!input_ops.actionIsDown(session, "fire") and !try isSeen(session, "Counter"));
    try expectEqual(@as(f32, 138), (try barsOf(session, 1920, 1080)).rows);
    timeline_control.stop(&session.world, stage.film);
    try stage.step(2);
    try expect(try isSeen(session, "Counter"));
    try expectEqual(@as(f32, 0), (try barsOf(session, 1920, 1080)).rows);
    // What was down all along is let go first, as after a menu.
    try stage.step(200);
    try stage.hold("fire", 5);
    try stage.step(1);
    try expect(input_ops.actionIsDown(session, "fire"));
}

test "what comes up during a film is shown, over its bars; what a time line itself has up is, too" {
    var stage = try FilmStage.init(
        \\{ "length": 4, "bars": 2.39, "shots": [ { "at": 0, "position": [0, 2, 9], "look_at": "Gate" } ],
        \\  "screens": [ { "at": 1, "for": 1, "screen": "card" } ] }
    );
    defer stage.deinit();
    const session = stage.session;
    const card = try session.project.readFile(allocator, "ui/hud.json", 1 << 16);
    defer allocator.free(card);
    for ([_][2][]const u8{ .{ "ui/card.json", "Chapter" }, .{ "ui/note.json", "Note" } }) |file| {
        const text = try std.mem.replaceOwned(u8, allocator, card, "Counter", file[1]);
        defer allocator.free(text);
        try session.project.writeFile(file[0], text);
    }
    try list(session, &.{ "hud", "card", "note", "pause" });
    try session.ops().showScreen(.{ .name = "hud" });
    // The game has the card up already, from before the film.
    try session.ops().showScreen(.{ .name = "card" });
    try stage.play();
    try stage.step(40);
    try expect(!try isSeen(session, "Chapter") and !try isSeen(session, "Counter"));
    try stage.step(30);
    try expect(!try isSeen(session, "Counter"));
    {
        var painted = try Painted.of(session, 1280, 720);
        defer painted.deinit();
        try expect(painted.find("Chapter").? > painted.find("film bar").?);
    }
    try stage.step(60);
    try expect(!try isSeen(session, "Chapter"));

    try session.ops().showScreen(.{ .name = "note" });
    try session.ops().showScreen(.{ .name = "pause" });
    var painted = try Painted.of(session, 1280, 720);
    defer painted.deinit();
    // A second HUD goes under the bars, a menu over them.
    try expect(painted.find("Note").? < painted.find("film bar").?);
    const last = painted.nodes.items[painted.nodes.items.len - 1];
    try expect(last.kind != .screen and painted.find(last.name).? > painted.find("film bar").?);
    try expect(painted.find("Counter") == null);
}

test "a film that keeps the HUD has it under its bars, the quests' tracker with it" {
    var stage = try FilmStage.init(
        \\{ "length": 4, "bars": 2.39, "hud": true, "shots": [ { "at": 0, "position": [0, 2, 9], "look_at": "Gate" } ] }
    );
    defer stage.deinit();
    try list(stage.session, &.{"hud"});
    try stage.session.ops().showScreen(.{ .name = "hud" });
    try stage.session.project.writeFile("quests/gate.quest.json", gate_quest);
    try stage.play();
    try quest_control.start(&stage.session.world, "gate", false);
    try stage.step(60);
    var painted = try Painted.of(stage.session, 1280, 720);
    defer painted.deinit();
    try expect(painted.find("Counter").? < painted.find("film bar").?);
    try expect(painted.find("QuestTitle").? < painted.find("film bar").?);
    try expect(!stage.session.hidesLabels());
}

const gate_quest =
    \\{ "title": "Open the gate", "steps": [ { "id": "open", "text": "Find who has the key", "when": "frames > 100000" } ] }
;

test "a conversation that films hides the HUD while it is on, and one that leaves the camera alone doesn't" {
    for ([_]bool{ true, false }) |films| {
        const text = try std.mem.replaceOwned(u8, allocator, talk_tests.gate, "{ \"speakers\"", if (films) "{ \"speakers\"" else "{ \"camera\": false, \"speakers\"");
        defer allocator.free(text);
        var stage = try TalkStage.init(text);
        defer stage.deinit();
        const session = stage.session;
        try list(session, &.{"hud"});
        try session.ops().showScreen(.{ .name = "hud" });
        try stage.play();
        try stage.step(10);
        try expect(try isSeen(session, "TalkText"));
        try expectEqual(!films, try isSeen(session, "Counter"));
        stage.state().state = .off;
        try stage.step(2);
        try expect(!try isSeen(session, "TalkText") and try isSeen(session, "Counter"));
    }
}

test "a film's flash is as strong as the person who looks wants it, and its dark is the film's" {
    var stage = try TalkStage.init(talk_tests.gate);
    defer stage.deinit();
    const session = stage.session;
    try session.project.writeFile("timelines/storm.timeline.json",
        \\{ "length": 9, "fades": [ { "at": 0.5, "for": 0.4, "from": 0.8, "to": 0.0, "color": [1, 1, 1] }, { "at": 1.5, "for": 0.2, "from": 0, "to": 1 } ] }
    );
    const film = try session.world.createNamedEntity("Film");
    var line: Timeline = .{ .state = .playing };
    line.setFile("timelines/storm.timeline.json");
    try session.world.setComponent(film, Timeline, line);
    try stage.play();
    try stage.step(36);
    session.world.viewer.flash = 1;
    const whole = film_ops.colour(session).alpha;
    try expect(whole > 0.4);
    session.world.viewer.flash = 0.25;
    try std.testing.expectApproxEqAbs(whole * 0.25, film_ops.colour(session).alpha, 1e-6);
    session.world.viewer.flash = 0;
    try expectEqual(@as(f32, 0), film_ops.colour(session).alpha);
    try stage.step(84);
    session.world.viewer.flash = 0;
    try expectEqual(@as(f32, 1), film_ops.colour(session).alpha);
}

test "words are read on black, and a scene that changes covers them too" {
    var stage = try TalkStage.init(talk_tests.gate);
    defer stage.deinit();
    const session = stage.session;
    try session.project.writeFile("timelines/dark.timeline.json",
        \\{ "length": 9, "fades": [ { "at": 0, "for": 0.5, "from": 0, "to": 0.8, "color": [0.1, 0, 0] } ] }
    );
    try list(session, &.{"hud"});
    try session.ops().showScreen(.{ .name = "hud" });
    const film = try session.world.createNamedEntity("Film");
    var line: Timeline = .{ .state = .playing };
    line.setFile("timelines/dark.timeline.json");
    try session.world.setComponent(film, Timeline, line);
    try stage.play();
    try stage.step(60);
    session.scene_fade.fadeTo(0.5, 0, null);
    var painted = try Painted.of(session, 1280, 720);
    defer painted.deinit();
    const dark = painted.find("film fade").?;
    try expectEqual([4]f32{ 0.1, 0, 0, 0.8 }, painted.nodes.items[dark].color);
    try expectEqual(@as(usize, 1), painted.count("film fade"));
    try expect(dark < painted.find("TalkText").?);
    const last = painted.nodes.items[painted.nodes.items.len - 1];
    try expectEqual(ui.layout.Rect{ .x = 0, .y = 0, .w = 1280, .h = 720 }, last.rect);
    try expectEqual(@as(f32, 0.5), last.color[3]);
    try expect(painted.find("TalkText").? < painted.nodes.items.len - 1);
}

test "the tracker of the quests is a HUD: a film is without it" {
    var stage = try FilmStage.init(with_bars);
    defer stage.deinit();
    const session = stage.session;
    try session.project.writeFile("quests/gate.quest.json", gate_quest);
    stage.timeline().state = .stopped;
    try stage.play();
    try stage.step(2);
    try quest_control.start(&session.world, "gate", false);
    try stage.step(3);
    try expect(try isSeen(session, "QuestTitle"));
    stage.timeline().state = .playing;
    try stage.step(1);
    try expect(!try isSeen(session, "QuestTitle"));
    try stage.step(177);
    try expect(stage.timeline().time < 3 and !try isSeen(session, "QuestTitle"));
    try stage.step(3);
    try expect(try isSeen(session, "QuestTitle"));
}

test "without a film a frame is what it always was, and a stopped game shows nothing of one" {
    var stage = try FilmStage.init(with_bars);
    defer stage.deinit();
    const session = stage.session;
    try list(session, &.{ "hud", "pause" });
    try session.ops().showScreen(.{ .name = "pause" });
    try session.ops().showScreen(.{ .name = "hud" });
    stage.timeline().state = .stopped;
    var plain: std.ArrayList(ui.layout.Node) = .empty;
    defer plain.deinit(allocator);
    for (session.screens.shown()) |instance| try session.layoutScreen(instance, 1280, 720, &plain);
    {
        var painted = try Painted.of(session, 1280, 720);
        defer painted.deinit();
        try expectEqual(plain.items.len, painted.nodes.items.len);
        for (plain.items, painted.nodes.items) |expected, found| {
            try expectEqualStrings(expected.name, found.name);
            try expectEqual(expected.rect, found.rect);
        }
    }
    _ = try session.ops().hideScreen(.{ .name = "pause" });
    // What the scene file says plays from the start is not on yet in the editor.
    stage.timeline().state = .playing;
    try expect(!film_ops.over(session, 1280, 720).is_on);
    try stage.play();
    try stage.step(60);
    try expect(film_ops.over(session, 1280, 720).is_on and !try isSeen(session, "Counter"));
    try session.ops().setPlayState(.stopped);
    try expect(!film_ops.over(session, 1280, 720).is_on and try isSeen(session, "Counter") and !session.hidesLabels());
    try expectEqual(@as(f32, 0), tick_ops.sceneFade(session).alpha);
}
