//! **What a person sees of a film that is skipped, and of the key that does it**
//! (`story_ops.playSkipped`, `film_ops.curtain`, docs/STORY.md → "Skipping"):
//! black is only what is played unseen, and only while it is.
const std = @import("std");
const api = @import("api.zig");
const components = @import("../components/mod.zig");
const film_ops = @import("film_ops.zig");
const ops_mod = @import("ops.zig");
const stage_mod = @import("story_ops_tests.zig");
const tick_ops = @import("tick_ops.zig");

const Session = ops_mod.Session;
const Stage = stage_mod.Stage;
const Timeline = components.Timeline;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const path = "timelines/intro.timeline.json";

const long_film =
    \\{ "length": 30,
    \\  "shots": [ { "at": 0, "position": [0, 2, 9], "look_at": "Gate" } ],
    \\  "keys": [ { "at": 1, "entity": "Gate", "field": "Transform.position", "value": [0, 1, 0] },
    \\            { "at": 29, "entity": "Gate", "field": "Transform.position", "value": [0, 4, 0] } ] }
;

/// A game's list of screens, each with a file that pauses the world or not.
pub fn giveScreens(session: *Session, names: []const []const u8, pauses: bool) !*components.Screens {
    var screens: components.Screens = .{ .screen_count = @intCast(names.len) };
    for (names, screens.screens[0..names.len]) |name, *row| {
        var path_buffer: [64]u8 = undefined;
        const file = try std.fmt.bufPrint(&path_buffer, "ui/{s}.json", .{name});
        const text = try std.fmt.allocPrint(allocator,
            \\{{ "zigame_scene": 1, "entities": [
            \\  {{ "id": 0, "name": "Screen", "parent": null, "components": {{ "Screen": {{ "name": "{s}", "pauses_world": {}, "captures_input": {} }} }} }},
            \\  {{ "id": 1, "name": "Back", "parent": 0, "components": {{ "Button": {{ "label": "Back", "size": [200, 40] }} }} }} ] }}
        , .{ name, pauses, pauses });
        defer allocator.free(text);
        try session.project.writeFile(file, text);
        row.setName(name);
        row.setPath(file);
    }
    const lists = try session.world.createNamedEntity("Screens");
    try session.world.setComponent(lists, components.Screens, screens);
    return session.world.getComponentMut(lists, components.Screens).?;
}

pub fn giveScript(session: *Session, file: []const u8, text: []const u8) !void {
    try session.project.writeFile(file, text);
    const entity = try session.world.createNamedEntity("Script");
    var script: components.ScriptComponent = .{};
    script.setPath(file);
    try session.world.setComponent(entity, components.ScriptComponent, script);
}

/// Host frames, and how many of them are black.
fn blackFrames(session: *Session, frames: usize) usize {
    var black: usize = 0;
    for (0..frames) |_| {
        _ = tick_ops.advance(session, 1.0 / 60.0);
        if (film_ops.curtain(session).alpha > 0) black += 1;
    }
    return black;
}

/// A clock that stands: how much of a rest fits in a host's frame is then a
/// number of steps, on any machine.
pub fn standStill(session: *Session) void {
    const still = struct {
        fn read(_: *anyopaque) i96 {
            return 0;
        }
    };
    session.setPerfClock(.{ .virtual = .{ .ctx = session, .read = still.read } });
}

test "a screen that pauses the world comes up in the unseen rest of a skipped film: it is seen" {
    var stage = try Stage.init(
        \\{ "length": 10, "shots": [ { "at": 0, "position": [0, 2, 9], "look_at": "Gate" } ],
        \\  "events": [ { "at": 5, "event": "boss_hits" } ] }
    );
    defer stage.deinit();
    const session = stage.session;
    standStill(session);
    _ = try giveScreens(session, &.{"gameover"}, true);
    try giveScript(session, "scripts/boss.lua",
        \\function on_start(self)
        \\  zigame.on("boss_hits", function() zigame.ui.show("gameover") end)
        \\end
        \\
    );
    try stage.play();
    try stage.step(30);
    try stage.hold("ui_back", 45);
    _ = blackFrames(session, 60);
    try expect(session.screens.isShown("gameover"));
    try expectEqual(@as(usize, 0), blackFrames(session, 60));
    // The menu is left: what was skipped goes on, unseen.
    _ = try session.ops().hideScreen(.{ .name = "gameover" });
    _ = blackFrames(session, 60);
    try expectEqual(components.timeline_mod.State.done, stage.timeline().state);
    try expectEqual(@as(usize, 0), blackFrames(session, 1));
}

test "a film that stands still can be skipped like any other" {
    for ([_]components.timeline_mod.Skip{ .run, .jump }) |how| {
        var stage = try Stage.init(long_film);
        defer stage.deinit();
        standStill(stage.session);
        stage.timeline().skip = how;
        try stage.play();
        try stage.step(30);
        stage.timeline().speed = 0;
        try stage.hold("ui_back", 45);
        _ = blackFrames(stage.session, 60);
        try expectEqual(components.timeline_mod.State.done, stage.timeline().state);
        try expectEqual(@as(usize, 0), blackFrames(stage.session, 30));
        try expectEqual(@as(f32, 4), stage.placeOf(stage.gate)[1]);
    }
}

test "a mistake in the unseen rest that pauses the game is seen" {
    var stage = try Stage.init(long_film);
    defer stage.deinit();
    const session = stage.session;
    standStill(session);
    session.pause_on_error = true;
    try giveScript(session, "scripts/late.lua",
        \\function on_start(self)
        \\  zigame.after(5, function() error("boom") end)
        \\end
        \\
    );
    try stage.play();
    try stage.step(30);
    try stage.hold("ui_back", 45);
    _ = blackFrames(session, 60);
    try expectEqual(api.PlayState.paused, session.play_state);
    try expectEqual(@as(usize, 0), blackFrames(session, 30));
}

test "the pause key still held when a film ends by itself pauses nothing" {
    var stage = try Stage.init(
        \\{ "length": 1, "shots": [ { "at": 0, "position": [0, 2, 9], "look_at": "Gate" } ] }
    );
    defer stage.deinit();
    const session = stage.session;
    const lists = try giveScreens(session, &.{"pause"}, true);
    const pause = "pause";
    @memcpy(lists.pause_screen[0..pause.len], pause);
    lists.pause_screen_len = pause.len;
    try stage.play();
    try stage.step(45);
    // Fifteen steps are left of it, and the hold needs thirty-six.
    try session.ops().injectInput(.{ .kind = .key, .name = "Escape", .phase = .press, .frames = 50 });
    for (0..90) |_| {
        try stage.step(1);
        try expect(!session.screens.isShown("pause"));
    }
    // The next press is one like any other.
    try session.ops().injectInput(.{ .kind = .key, .name = "Escape", .phase = .press, .frames = 5 });
    try stage.step(6);
    try expect(session.screens.isShown("pause"));
}
