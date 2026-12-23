//! **A pause screen that doesn't freeze its own scripts** (docs/UI.md ->
//! "Pausing and capturing", docs/SCRIPTING.md -> "While the world is paused").
//!
//! A screen that `pauses_world` stops physics, the behaviours and the game's
//! scripts. Until 2026-12-09 it stopped every script, so a pause or options
//! menu could not animate, play its own sounds or run its own logic: Run 8's
//! agent left Afterimage's pause screen unpausing and held the fight itself
//! with time scale and a `paused` flag every script checked. A `Script` with
//! `runs_while_paused` now keeps running behind such a screen (its
//! `on_update`, timers and coroutines); every other script's wait as before.
//! Every script's listeners hear an event during the pause on the next frame,
//! as at any time.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const harness = @import("../harness/harness.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// The game's variables the scripts below count in (a declared variable
/// nobody wrote reads 0).
const variables_json = blk: {
    const names = [_][]const u8{ "menu_frames", "menu_paused", "menu_ticks", "menu_waits", "menu_heard", "world_frames", "world_paused", "world_ticks", "world_heard" };
    var rows: []const u8 = "";
    for (names, 0..) |name, index| {
        rows = rows ++ (if (index == 0) "" else ",") ++ "{\"name\":\"" ++ name ++ "\",\"kind\":\"number\",\"number\":0}";
    }
    break :blk "{\"vars\":[" ++ rows ++ "]}";
};

/// The platformer (its `pause` screen pauses the world), playing, with no
/// screen up: what `zigame run` is once the title has gone.
const Game = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn open() !Game {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "platformer", "Pause", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        session.ui_width = 1280;
        session.ui_height = 720;
        // The scripts below keep their counts in the game's variables.
        const game = session.findEntityByName("Game") orelse return error.NoGameEntity;
        try session.ops().setComponent(.{ .entity = game, .component = "Variables", .fields_json = variables_json });
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn close(self: *Game) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// An entity named `name` carrying `path`, written from `source`; `live`
    /// sets `runs_while_paused`.
    fn script(self: *Game, name: []const u8, path: []const u8, source: []const u8, live: bool) !void {
        try self.session.project.writeFile(path, source);
        var json_buffer: [256]u8 = undefined;
        const json = try std.fmt.bufPrint(&json_buffer, "{{\"Script\":{{\"path\":\"{s}\",\"runs_while_paused\":{}}}}}", .{ path, live });
        _ = try self.session.ops().spawn(.{ .name = name, .components_json = json });
    }

    fn play(self: *Game) !void {
        try self.session.ops().setPlayState(.playing);
    }

    fn frames(self: *Game, count: usize) void {
        for (0..count) |_| self.session.tick(Session.fixed_dt);
    }

    fn pause(self: *Game) !void {
        try self.session.ops().showScreen(.{ .name = "pause" });
        try expect(self.session.screens.pausesWorld());
    }

    fn resumeGame(self: *Game) !void {
        try self.session.ops().hideScreen(.{ .name = "pause" });
        try expect(!self.session.screens.pausesWorld());
    }

    fn variable(self: *Game, name: []const u8) f64 {
        return components.variables_mod.getNumber(&self.session.world, name) orelse -1;
    }
};

/// Counts the frames it updates in `<prefix>_frames`, and says whether the
/// world was frozen on its last one.
fn counter(comptime prefix: []const u8) []const u8 {
    return
    \\local frames = 0
    \\function on_update(self, dt)
    \\  frames = frames + 1
    \\  zigame.vars.set("
    ++ prefix ++
        \\_frames", frames)
        \\  zigame.vars.set("
    ++ prefix ++
        \\_paused", zigame.time.paused() and 1 or 0)
        \\end
    ;
}

test "a script that runs while paused counts the frames a pause screen is up" {
    var game = try Game.open();
    defer game.close();
    try game.script("Menu", "scripts/menu.lua", counter("menu"), true);
    try game.play();
    game.frames(5);
    try expectEqual(@as(f64, 5), game.variable("menu_frames"));
    try expectEqual(@as(f64, 0), game.variable("menu_paused"));

    try game.pause();
    game.frames(20);
    try expectEqual(@as(f64, 25), game.variable("menu_frames"));
    try expectEqual(@as(f64, 1), game.variable("menu_paused"));

    try game.resumeGame();
    game.frames(3);
    try expectEqual(@as(f64, 28), game.variable("menu_frames"));
    try expectEqual(@as(f64, 0), game.variable("menu_paused"));
}

test "the world's own scripts and timers still wait behind a pause screen" {
    var game = try Game.open();
    defer game.close();
    try game.script("Menu", "scripts/menu.lua", counter("menu"), true);
    try game.script("Player", "scripts/world.lua", counter("world"), false);
    try game.script("Clock", "scripts/clock.lua",
        \\function on_start(self)
        \\  zigame.every(0.1, function() zigame.vars.set("world_ticks", (zigame.vars.get("world_ticks") or 0) + 1) end)
        \\end
    , false);
    try game.script("Blink", "scripts/blink.lua",
        \\function on_start(self)
        \\  zigame.every(0.1, function() zigame.vars.set("menu_ticks", (zigame.vars.get("menu_ticks") or 0) + 1) end)
        \\  zigame.spawn(function()
        \\    while true do
        \\      zigame.wait(0.25)
        \\      zigame.vars.set("menu_waits", (zigame.vars.get("menu_waits") or 0) + 1)
        \\    end
        \\  end)
        \\end
    , true);
    try game.play();
    try game.pause();
    game.frames(60);
    try expectEqual(@as(f64, 0), game.variable("world_frames"));
    try expectEqual(@as(f64, 0), game.variable("world_ticks"));
    try expectEqual(@as(f64, 60), game.variable("menu_frames"));
    // Sixty steps are one second of the menu's own time: ten 0.1 s ticks
    // (the last can land a step late on float sums), and three 0.25 s waits
    // ended: the first resume, on the first frame, only reaches the first.
    try expect(game.variable("menu_ticks") >= 9 and game.variable("menu_ticks") <= 10);
    try expectEqual(@as(f64, 3), game.variable("menu_waits"));

    try game.resumeGame();
    game.frames(6);
    try expectEqual(@as(f64, 6), game.variable("world_frames"));
    try expectEqual(@as(f64, 66), game.variable("menu_frames"));
}

test "an event sent behind a pause screen reaches every listener on the next frame, the paused script's too, once each" {
    var game = try Game.open();
    defer game.close();
    try game.script("Menu", "scripts/menu.lua",
        \\local frames, heard = 0, 0
        \\function on_start(self)
        \\  zigame.on("menu_pick", function(event) heard = heard + 1; zigame.vars.set("menu_heard", heard) end)
        \\end
        \\function on_update(self, dt)
        \\  frames = frames + 1
        \\  if zigame.time.paused() and frames == 10 then zigame.emit("menu_pick", { value = 3 }) end
        \\end
    , true);
    try game.script("Player", "scripts/world.lua",
        \\local frames, heard = 0, 0
        \\function on_start(self)
        \\  zigame.on("menu_pick", function(event) heard = heard + 1; zigame.vars.set("world_heard", event.value) end)
        \\end
        \\function on_update(self, dt)
        \\  frames = frames + 1
        \\  zigame.vars.set("world_frames", frames)
        \\end
    , false);
    try game.play();
    game.frames(2);
    try game.pause();
    // The menu sends it on its tenth frame (the eighth behind the screen)...
    game.frames(8);
    try expectEqual(@as(f64, 0), game.variable("menu_heard"));
    try expectEqual(@as(f64, 0), game.variable("world_heard"));
    // ...and both listeners hear it on the next, as on any frame; the paused
    // script's `on_update` still waits.
    game.frames(1);
    try expectEqual(@as(f64, 1), game.variable("menu_heard"));
    try expectEqual(@as(f64, 3), game.variable("world_heard"));
    try expectEqual(@as(f64, 2), game.variable("world_frames"));
    game.frames(10);
    try game.resumeGame();
    game.frames(3);
    try expectEqual(@as(f64, 1), game.variable("menu_heard"));
    try expectEqual(@as(f64, 3), game.variable("world_heard"));
    try expectEqual(@as(f64, 5), game.variable("world_frames"));
}

test "a game with no live script hears its pause screen open while it is paused" {
    var game = try Game.open();
    defer game.close();
    try game.script("Player", "scripts/world.lua",
        \\local frames = 0
        \\function on_start(self)
        \\  zigame.on("screen_shown", function(event)
        \\    if event.screen == "pause" then zigame.vars.set("world_heard", frames + 1) end
        \\  end)
        \\end
        \\function on_update(self, dt)
        \\  frames = frames + 1
        \\  zigame.vars.set("world_frames", frames)
        \\end
    , false);
    try game.play();
    game.frames(4);
    try game.pause();
    game.frames(1);
    // Heard on the first frame behind the screen, before its fifth update,
    // which waits for the screen to close.
    try expectEqual(@as(f64, 5), game.variable("world_heard"));
    try expectEqual(@as(f64, 4), game.variable("world_frames"));
}

test "a pause screen answers at the person's speed under slow motion" {
    var game = try Game.open();
    defer game.close();
    try game.script("Menu", "scripts/menu.lua", counter("menu"), true);
    try game.play();
    try game.session.ops().setTimeControls(.{ .scale = 0.25 });
    // A real second in slow motion is fifteen steps…
    var steps: u32 = 0;
    for (0..60) |_| steps += game.session.advance(1.0 / 60.0);
    try expectEqual(@as(u32, 15), steps);
    // …and with the pause screen up it is sixty: nothing the time scale
    // slows is moving, and the menu is the person's.
    try game.pause();
    steps = 0;
    for (0..60) |_| steps += game.session.advance(1.0 / 60.0);
    try expectEqual(@as(u32, 60), steps);
    try expectEqual(@as(f32, 0.25), game.session.time_scale);
    try expectEqual(@as(f32, 1), game.session.stepScale());
    try game.resumeGame();
    try expectEqual(@as(f32, 0.25), game.session.stepScale());
}

test "a player who wants more time gets fewer steps a second, with the pause screen at its own speed" {
    var game = try Game.open();
    defer game.close();
    const session = game.session;
    try game.play();
    const half = try session.ops().playerSettings(allocator, .{ .option = "game.speed", .value = "0.5" });
    defer half.deinit();
    try std.testing.expectEqualStrings("", half.refused);
    var steps: u32 = 0;
    for (0..60) |_| steps += session.advance(1.0 / 60.0);
    try expectEqual(@as(u32, 30), steps);
    // It is a share of the game's own slow motion, which stays the game's.
    try session.ops().setTimeControls(.{ .scale = 0.5 });
    steps = 0;
    for (0..60) |_| steps += session.advance(1.0 / 60.0);
    try expectEqual(@as(u32, 15), steps);
    try expectEqual(@as(f32, 0.5), session.time_scale);
    try game.pause();
    steps = 0;
    for (0..60) |_| steps += session.advance(1.0 / 60.0);
    try expectEqual(@as(u32, 60), steps);
    // Stopped, the editor's own clock is nobody's option.
    try session.ops().setPlayState(.stopped);
    try expectEqual(@as(f32, 1), session.stepScale());
}

test "a replay of a pause whose menu script runs reproduces every digest" {
    var game = try Game.open();
    defer game.close();
    const session = game.session;
    // The game puts the pause up on its tenth frame; the menu takes it down
    // after thirty frozen frames and leaves a mark in the world, and the
    // paused game hears what the menu sent halfway.
    try game.script("Director", "scripts/director.lua",
        \\local frames = 0
        \\function on_start(self)
        \\  zigame.on("menu_pick", function(event) zigame.vars.set("world_heard", event.value) end)
        \\end
        \\function on_update(self, dt)
        \\  frames = frames + 1
        \\  if frames == 10 then zigame.ui.show("pause") end
        \\end
    , false);
    try game.script("Menu", "scripts/menu.lua",
        \\local frozen = 0
        \\function on_update(self, dt)
        \\  if not zigame.time.paused() then return end
        \\  frozen = frozen + 1
        \\  zigame.vars.set("menu_frames", frozen)
        \\  if frozen == 15 then zigame.emit("menu_pick", { value = 7 }) end
        \\  if frozen == 30 then zigame.ui.hide("pause") end
        \\end
    , true);
    // The replay runs in a second session, from the scene file.
    try session.ops().saveScene("scenes/main.json");
    var recording = try harness.Replay.init(allocator, .{ .project = "Pause", .scene = "scenes/main.json", .seed = session.seed, .step = Session.fixed_dt });
    defer recording.deinit();
    try game.play();
    session.recorder = &recording;
    defer session.recorder = null;
    for (0..60) |index| {
        try session.ops().step(1);
        if (index % 5 == 4) try recording.addDigest(session.frame, session.stateDigest());
    }
    try expectEqual(@as(f64, 30), game.variable("menu_frames"));
    try expectEqual(@as(f64, 7), game.variable("world_heard"));
    try expect(!session.screens.isShown("pause"));

    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try session.project.writeFile("replays/pause.replay", text);
    const replayed = try session.ops().replay(allocator, .{ .path = "replays/pause.replay" });
    defer Session.freeReplayResult(allocator, replayed);
    if (replayed.diverged_frame) |at| std.debug.print("the replay diverged at frame {d}\n", .{at});
    try expect(replayed.reproduced());
}

test "a play test steps through a pause and sees the menu's script run" {
    var game = try Game.open();
    defer game.close();
    try game.script("Menu", "scripts/menu.lua", counter("menu"), true);
    try game.script("Player", "scripts/world.lua", counter("world"), false);
    try game.session.ops().saveScene("scenes/main.json");
    try game.session.project.writeFile("tests/pause.lua",
        \\test("the menu runs behind the pause", function(t)
        \\  t.load("scenes/main.json")
        \\  t.step(2)
        \\  t.press("pause")
        \\  t.expect(t.screen("pause"), "the pause is up")
        \\  local menu, world = t.var("menu_frames"), t.var("world_frames")
        \\  t.step(30)
        \\  t.expect(t.var("menu_frames") == menu + 30, "the menu ran: " .. tostring(t.var("menu_frames")))
        \\  t.expect(t.var("world_frames") == world, "the world waited: " .. tostring(t.var("world_frames")))
        \\  t.expect(t.var("menu_paused") == 1, "the menu saw the pause")
        \\end)
    );
    const result = try game.session.ops().runTests(allocator, .{ .dir = "tests", .filter = "pause" });
    defer Session.freeTestRunResult(allocator, result);
    try expectEqual(@as(usize, 1), result.cases.len);
    if (result.cases[0].outcome != .passed) {
        std.debug.print("play test failed: {s}\n", .{result.cases[0].message});
        return error.PlayTestFailed;
    }
}

test "Stop takes down the pause screen a play left up, and the next Play runs" {
    var game = try Game.open();
    defer game.close();
    try game.script("World", "scripts/world.lua", counter("world"), false);
    // As a script does it, in the third frame.
    try game.script("Pauser", "scripts/pauser.lua",
        \\local frames = 0
        \\function on_update(self)
        \\  frames = frames + 1
        \\  if frames == 3 then
        \\    zigame.ui.show("pause")
        \\    zigame.input.set_cursor_locked(true)
        \\    zigame.input.set_cursor_visible(false)
        \\  end
        \\end
    , false);
    try game.play();
    game.frames(10);
    try expect(game.session.screens.pausesWorld());
    try expect(game.session.cursor_locked);
    try game.session.ops().setPlayState(.stopped);
    try expectEqual(@as(usize, 0), game.session.screens.shown().len);
    try expect(!game.session.cursor_locked);
    try expect(game.session.cursor_visible);

    try game.play();
    game.frames(2);
    try expectEqual(@as(f64, 2), game.variable("world_frames"));
}

test "a screen that was up at Play is up after Stop, as its file has it" {
    var game = try Game.open();
    defer game.close();
    // Shown to work on it, and taken down by the game.
    try game.session.ops().showScreen(.{ .name = "title" });
    try game.play();
    game.frames(2);
    try game.session.ops().hideScreen(.{ .name = "title" });
    try game.pause();
    game.frames(2);
    try game.session.ops().setPlayState(.stopped);
    try expectEqual(@as(usize, 1), game.session.screens.shown().len);
    try expect(game.session.screens.isShown("title"));

    // Taken down while the game is stopped, it stays down.
    try game.session.ops().hideScreen(.{ .name = "title" });
    try game.play();
    game.frames(2);
    try game.session.ops().setPlayState(.stopped);
    try expectEqual(@as(usize, 0), game.session.screens.shown().len);
}
