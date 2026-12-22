//! **What a button does, in a running game** (docs/PROJECT_FORMAT.md -> "Input
//! map"): contexts, triggers and combos through a real project, scene, script
//! and network match, and a person's recording played back after the map
//! changed. The rules themselves are tested in `runtime/action_memory_tests.zig`.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const capture_ops = @import("capture_ops.zig");
const harness = @import("../harness/harness.zig");
const input_ops = @import("input_ops.zig");
const input_map = @import("../runtime/input_map.zig");
const replay_watch = @import("replay_watch.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Counts, a variable each, how often each action of the map went down and
/// how many frames it was down; `use` gets in the car and `out` gets out.
const script =
    \\local names = { "jump", "horn", "dodge", "aim", "special", "use", "out", "save", "ess", "close" }
    \\function on_update(self, dt)
    \\  for _, name in ipairs(names) do
    \\    if zigame.input.pressed(name) then zigame.vars.add("pressed_" .. name, 1) end
    \\  end
    \\  for _, name in ipairs({ "jump", "horn", "aim" }) do
    \\    if zigame.input.down(name) then zigame.vars.add("held_" .. name, 1) end
    \\  end
    \\  if zigame.input.pressed("use") then zigame.input.enter_context("driving") end
    \\  if zigame.input.pressed("out") then zigame.input.leave_context("driving") end
    \\  zigame.vars.set("move", zigame.input.axis("Horizontal"))
    \\end
;

const names = [_][]const u8{ "jump", "horn", "dodge", "aim", "special", "use", "out", "save", "ess", "close" };

pub const Game = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    /// A game whose `input` section is `input`, with the counting script.
    pub fn init(input: []const u8) !Game {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "buttons" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "Buttons", .{ .git = false });
        defer project.deinit();
        try writeInput(&project, input);
        try project.writeFile("scripts/count.lua", script);
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const ops = session.ops();
        var vars: std.Io.Writer.Allocating = .init(allocator);
        defer vars.deinit();
        try vars.writer.writeAll("{\"Variables\":{\"vars\":[{\"name\":\"move\",\"number\":0}");
        for (names) |name| try vars.writer.print(",{{\"name\":\"pressed_{s}\",\"number\":0}}", .{name});
        for ([_][]const u8{ "jump", "horn", "aim" }) |name| try vars.writer.print(",{{\"name\":\"held_{s}\",\"number\":0}}", .{name});
        try vars.writer.writeAll("]}}");
        _ = try ops.spawn(.{ .name = "Counts", .components_json = vars.written() });
        _ = try ops.spawn(.{ .name = "Body", .components_json = "{\"Transform\":{},\"PlayerSlot\":{\"slot\":1},\"Script\":{\"path\":\"scripts/count.lua\"}}" });
        try ops.saveScene("scenes/main.json");
        try ops.setPlayState(.playing);
        try ops.step(1);
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    pub fn deinit(self: *Game) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    pub fn writeInput(project: *Project, input: []const u8) !void {
        const text = try std.fmt.allocPrint(allocator, "{{\"name\":\"Buttons\",\"engine\":\"0.1.0\",\"default_scene\":\"scenes/main.json\",\"input\":{s}}}", .{input});
        defer allocator.free(text);
        try project.writeFile("project.json", text);
    }

    pub fn count(self: *Game, name: []const u8) f64 {
        const vars = components.variables_mod.tableConst(&self.session.world) orelse return -1;
        return (vars.get(name) orelse return -1).number;
    }

    /// `key` down for `frames`, then up for one.
    pub fn press(self: *Game, key: []const u8, frames: u32) !void {
        const ops = self.session.ops();
        try ops.injectInput(.{ .kind = .key, .name = key, .frames = frames });
        try ops.step(frames + 1);
    }
};

const car_input =
    \\{ "contexts": [{ "name": "on_foot", "on": true }, { "name": "driving", "priority": 1, "alone": true }],
    \\  "Horizontal": { "kind": "axis", "keys": ["D"], "negative_keys": ["A"], "axes": ["leftx"] },
    \\  "use":  { "keys": ["E"], "contexts": ["on_foot"] },
    \\  "jump": { "keys": ["Space"], "contexts": ["on_foot"] },
    \\  "out":  { "keys": ["E"], "contexts": ["driving"] },
    \\  "horn": { "keys": ["Space"], "contexts": ["driving"] } }
;

test "Space jumps on foot and honks in the car, and the E that gets in does not get out" {
    var game = try Game.init(car_input);
    defer game.deinit();
    try game.press("Space", 3);
    try expectEqual(@as(f64, 1), game.count("pressed_jump"));
    try expectEqual(@as(f64, 0), game.count("pressed_horn"));

    // E is held for a third of a second: it gets in, and stays in.
    try game.press("E", 20);
    try expectEqual(@as(f64, 1), game.count("pressed_use"));
    try expectEqual(@as(f64, 0), game.count("pressed_out"));
    const body = game.session.findEntityByName("Body").?;
    try std.testing.expectEqualStrings("driving", game.session.world.getComponent(body, components.InputContext).?.getOn());

    try game.press("Space", 3);
    try expectEqual(@as(f64, 1), game.count("pressed_jump"));
    try expectEqual(@as(f64, 1), game.count("pressed_horn"));

    try game.press("E", 3);
    try expectEqual(@as(f64, 1), game.count("pressed_out"));
    try expectEqual(@as(f64, 1), game.count("pressed_use"));
    try game.press("Space", 3);
    try expectEqual(@as(f64, 2), game.count("pressed_jump"));
    try expectEqual(@as(f64, 1), game.count("pressed_horn"));
}

test "Stop puts the player back on foot, and a second Play begins there" {
    var game = try Game.init(car_input);
    defer game.deinit();
    const ops = game.session.ops();
    try game.press("E", 3);
    try expect(input_ops.contextsOn(game.session, 1) == 0b10);
    try ops.setPlayState(.stopped);
    try ops.setPlayState(.playing);
    try ops.step(1);
    try expect(input_ops.contextsOn(game.session, 1) == 0b01);
    try game.press("Space", 3);
    try expectEqual(@as(f64, 1), game.count("pressed_jump"));
}

test "one button taps and holds, a second tap is another action, and a chord leaves its last key alone" {
    var game = try Game.init(
        \\{ "dodge":   { "keys": ["Left Shift"], "trigger": "tap", "seconds": 0.2 },
        \\  "aim":     { "keys": ["Left Shift"], "trigger": "hold", "seconds": 0.2 },
        \\  "special": { "keys": ["Q"], "trigger": "double_tap" },
        \\  "save":    { "keys": ["Left Ctrl+S"] },
        \\  "ess":     { "keys": ["S"] } }
    );
    defer game.deinit();
    try game.press("Left Shift", 5);
    try expectEqual(@as(f64, 1), game.count("pressed_dodge"));
    try expectEqual(@as(f64, 0), game.count("pressed_aim"));
    try game.press("Left Shift", 30);
    try expectEqual(@as(f64, 1), game.count("pressed_dodge"));
    try expectEqual(@as(f64, 1), game.count("pressed_aim"));
    try expectEqual(@as(f64, 18), game.count("held_aim"));

    try game.press("Q", 2);
    try expectEqual(@as(f64, 0), game.count("pressed_special"));
    try game.press("Q", 2);
    try expectEqual(@as(f64, 1), game.count("pressed_special"));

    const ops = game.session.ops();
    try ops.injectInput(.{ .kind = .key, .name = "Left Ctrl", .phase = .hold });
    try ops.step(3);
    try game.press("S", 3);
    try expectEqual(@as(f64, 1), game.count("pressed_save"));
    try expectEqual(@as(f64, 0), game.count("pressed_ess"));
    try ops.injectInput(.{ .kind = .key, .name = "Left Ctrl", .phase = .release });
    try ops.step(1);
    try game.press("S", 3);
    try expectEqual(@as(f64, 1), game.count("pressed_ess"));
}

test "injecting an action that takes time is the action, not the keys behind it" {
    var game = try Game.init(
        \\{ "jump":    { "keys": ["Space"] },
        \\  "aim":     { "keys": ["Left Shift"], "trigger": "hold", "seconds": 1 },
        \\  "Horizontal": { "kind": "axis", "axes": ["leftx"] },
        \\  "special": { "combo": ["jump", "aim"] } }
    );
    defer game.deinit();
    const ops = game.session.ops();
    for ([_][]const u8{ "aim", "special" }) |name| {
        try ops.injectInput(.{ .kind = .action, .name = name, .frames = 4 });
        try ops.step(6);
    }
    try expectEqual(@as(f64, 1), game.count("pressed_aim"));
    try expectEqual(@as(f64, 4), game.count("held_aim"));
    try expectEqual(@as(f64, 1), game.count("pressed_special"));
    // An axis by its action's name, whatever stick is behind it.
    try ops.injectInput(.{ .kind = .action_axis, .name = "Horizontal", .value = -0.5 });
    try ops.step(2);
    try expectEqual(@as(f64, -0.5), game.count("move"));
    try ops.injectInput(.{ .kind = .action_axis, .name = "Horizontal", .value = 0 });
    try ops.step(1);
    try expectEqual(@as(f64, 0), game.count("move"));
    // One the map has not is said, not swallowed.
    try std.testing.expectError(error.InvalidField, ops.injectInput(.{ .kind = .action_state, .name = "fly" }));
}

test "a menu's own context is on while a screen has the input, and its action still answers there" {
    var game = try Game.init(
        \\{ "contexts": [{ "name": "menu", "menus": true, "priority": 9 }],
        \\  "jump":  { "keys": ["Q"] },
        \\  "close": { "keys": ["Q"], "contexts": ["menu"] } }
    );
    defer game.deinit();
    try game.press("Q", 3);
    try expectEqual(@as(f64, 1), game.count("pressed_jump"));
    try expectEqual(@as(f64, 0), game.count("pressed_close"));

    // A shop that is up while the world goes on: Q closes it, and jumps no more.
    const session = game.session;
    const ops = session.ops();
    try session.project.writeFile("ui/shop.json",
        \\{"zigame_scene":1,"entities":[{"id":0,"name":"Screen","parent":null,"components":{"Screen":{"name":"shop","pauses_world":false,"captures_input":true}}}]}
    );
    try ops.setComponent(.{ .entity = session.findEntityByName("Counts").?, .component = "Screens", .fields_json = "{\"screens\":[{\"name\":\"shop\",\"path\":\"ui/shop.json\"}]}" });
    try ops.showScreen(.{ .name = "shop" });
    try ops.step(1);
    try expect(session.screens.capturesInput());
    try game.press("Q", 3);
    try expectEqual(@as(f64, 1), game.count("pressed_close"));
    try expectEqual(@as(f64, 1), game.count("pressed_jump"));
    // A component that reads the action sees what the script saw.
    try ops.injectInput(.{ .kind = .key, .name = "Q", .frames = 5 });
    try ops.step(1);
    try expect(input_ops.actionIsDownSlot(session, 1, "close"));
    try expect(!input_ops.actionIsDownSlot(session, 1, "jump"));
}

test "aim that one press keeps on is there again after a menu, and its recording is the same game" {
    const maps = [_][]const u8{
        "{ \"aim\": { \"keys\": [\"F\"], \"trigger\": \"toggle\" }, \"pause\": { \"keys\": [\"Escape\"] } }",
        "{ \"aim\": { \"keys\": [\"F\"] }, \"pause\": { \"keys\": [\"Escape\"] } }",
    };
    // The project's own toggle and the player's "press once instead of
    // holding", behind a menu that stops the world and one that does not.
    for (maps, [_]bool{ false, true }) |map, once| for ([_]bool{ true, false }) |stops| {
        errdefer std.debug.print("{s}, {s}\n", .{ if (once) "pressed once" else "a toggle", if (stops) "the world waits" else "the world goes on" });
        var game = try Game.init(map);
        defer game.deinit();
        const session = game.session;
        const ops = session.ops();
        try ops.setPlayState(.stopped);
        try session.project.writeFile("ui/shop.json", if (stops)
            "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Screen\",\"parent\":null,\"components\":{\"Screen\":{\"name\":\"shop\",\"pauses_world\":true,\"captures_input\":true}}}]}"
        else
            "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Screen\",\"parent\":null,\"components\":{\"Screen\":{\"name\":\"shop\",\"pauses_world\":false,\"captures_input\":true}}}]}");
        try ops.setComponent(.{ .entity = session.findEntityByName("Counts").?, .component = "Screens", .fields_json = "{\"pause_screen\":\"shop\",\"screens\":[{\"name\":\"shop\",\"path\":\"ui/shop.json\"}]}" });
        try ops.saveScene("scenes/main.json");
        try ops.setPlayState(.playing);
        if (once) (try ops.playerSettings(allocator, .{ .control = "aim", .once = true })).deinit();
        var recording = try harness.Replay.init(allocator, .{ .project = "Buttons", .scene = "scenes/main.json", .seed = session.seed, .actions = true });
        defer recording.deinit();
        session.recorder = &recording;
        defer session.recorder = null;
        var keys: HostKeys = .{ .session = session };
        var at: [160]f64 = undefined;
        for (&at, 0..) |*held, frame| {
            keys.held.clear();
            // On, the menu, a press in it, back to the game, off, on.
            for ([_]usize{ 10, 50, 100, 120 }) |down| if (frame >= down and frame < down + 4) keys.held.add("F");
            for ([_]usize{ 40, 70 }) |down| if (frame >= down and frame < down + 4) keys.held.add("Escape");
            try keys.feed(&recording);
            try recording.addDigest(session.frame, session.stateDigest());
            try ops.step(1);
            held.* = game.count("held_aim");
            try expectEqual(frame >= 40 and frame < 70, session.screens.isShown("shop"));
        }
        errdefer std.debug.print("aim was down for {d} frames before the menu, {d} in it, {d} after it, {d} once off, {d} once on again\n", .{ at[39], at[69] - at[39], at[99] - at[69], at[119] - at[99], at[159] - at[119] });
        try expectEqual(@as(f64, 30), at[39]);
        // A menu takes the input once it is up, so what goes on while it opens
        // reads one more tick, as of every action.
        try expectEqual(at[39] + @as(f64, if (stops) 0 else 1), at[70]);
        try expectEqual(@as(f64, 29), at[99] - at[70]);
        try expectEqual(at[99], at[119]);
        try expectEqual(@as(f64, 40), at[159] - at[119]);

        try recording.addDigest(session.frame, session.stateDigest());
        session.recorder = null;
        const text = try recording.toOwnedText(allocator);
        defer allocator.free(text);
        try session.project.writeFile("replays/menu.replay", text);
        const again = try ops.replay(allocator, .{ .path = "replays/menu.replay" });
        defer Session.freeReplayResult(allocator, again);
        try expectEqual(@as(?u64, null), again.diverged_frame);
        try ops.setPlayState(.stopped);
        try ops.loadScene("scenes/main.json");
        try expectSameSeen(session, "replays/menu.replay", again.final_digest);
    };
}

test "a map of plain actions remembers nothing and lends nothing" {
    var game = try Game.init("{ \"jump\": { \"keys\": [\"Space\"] }, \"Horizontal\": { \"kind\": \"axis\", \"axes\": [\"leftx\"] } }");
    defer game.deinit();
    try game.press("Space", 10);
    try expectEqual(@as(f64, 1), game.count("pressed_jump"));
    for (&game.session.action_memory) |*memory| {
        try expectEqual(@as(usize, 0), memory.rows.len);
        try expect(memory.allocator == null);
    }
}

/// What a person did, recorded as a window host records it, then played back
/// with the map `after`: the digests of both runs must agree frame by frame.
fn expectSameAfter(after: []const u8, before_input: []const u8, drive: *const fn (held: *HostKeys, frame: u32) void, frames: u32) !void {
    var game = try Game.init(before_input);
    defer game.deinit();
    const session = game.session;
    const ops = session.ops();
    try ops.setPlayState(.stopped);
    try ops.setPlayState(.playing);
    var recording = try harness.Replay.init(allocator, .{ .project = "Buttons", .scene = "scenes/main.json", .seed = session.seed, .actions = true });
    defer recording.deinit();
    session.recorder = &recording;
    defer session.recorder = null;
    var keys: HostKeys = .{ .session = session };
    for (0..frames) |frame| {
        drive(&keys, @intCast(frame));
        try keys.feed(&recording);
        try recording.addDigest(session.frame, session.stateDigest());
        try ops.step(1);
    }
    try recording.addDigest(session.frame, session.stateDigest());
    const played = game.count("held_jump") + game.count("held_horn") + game.count("pressed_dodge");
    try expect(played > 0);
    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try session.project.writeFile("replays/mine.replay", text);
    session.recorder = null;

    const same = try ops.replay(allocator, .{ .path = "replays/mine.replay" });
    defer Session.freeReplayResult(allocator, same);
    try expectEqual(@as(?u64, null), same.diverged_frame);
    try expectEqual(@as(u32, 0), same.skipped_inputs);

    try Game.writeInput(&session.project, after);
    const rebound = try ops.replay(allocator, .{ .path = "replays/mine.replay" });
    defer Session.freeReplayResult(allocator, rebound);
    if (rebound.diverged_frame) |frame| std.debug.print("with the new map the recording goes its own way at frame {d}\n", .{frame});
    try expectEqual(@as(?u64, null), rebound.diverged_frame);
    try expectEqual(@as(u32, 0), rebound.skipped_inputs);
    try expectEqual(same.final_digest, rebound.final_digest);
    // The open project has the new map too from here on.
    try ops.setPlayState(.stopped);
    try ops.loadScene("scenes/main.json");
    try expectSameSeen(session, "replays/mine.replay", same.final_digest);
}

/// **A recording is the same game wherever it is looked at**: run again for its
/// pictures (`zigame capture --replay`), and watched in the open project (the
/// editor's Watch), which then has the person's own controls again.
pub fn expectSameSeen(session: *Session, path: []const u8, final_digest: u64) !void {
    {
        var run: capture_ops.Run = try .open(session, allocator, .{ .out = "pictures", .fps = 60 }, path);
        defer run.close();
        for (0..run.last_frame + 1) |frame| {
            _ = run.feed(frame);
            try run.step();
        }
        if (run.diverged_frame) |frame| std.debug.print("its pictures are another game's from frame {d}\n", .{frame});
        try expectEqual(@as(?u64, null), run.diverged_frame);
        try expectEqual(final_digest, run.runner.stateDigest());
    }
    try replay_watch.start(session, path);
    while (session.frame <= session.watching.?.last_frame) {
        // What is plugged in is told every frame, as the preview does it.
        if (session.haptics) |device| session.controllers.sync(device);
        session.tick(Session.fixed_dt);
    }
    const watched = session.stateDigest();
    if (watched != final_digest) std.debug.print("watched, it ends as another game\n", .{});
    try expectEqual(final_digest, watched);
    try session.ops().setPlayState(.stopped);
    try expect(session.watching == null);
    try expect(!session.replayed_actions);
}

/// A window's keyboard and stick, fed and recorded the way `zigame run
/// --record` does it.
pub const HostKeys = struct {
    session: *Session,
    held: input_map.HostInput = .{},
    before: input_map.HostInput = .{},

    pub fn feed(self: *HostKeys, recording: *harness.Replay) !void {
        const snapshot = self.session.scriptInput().?;
        for (0..self.before.count) |index| try snapshot.setKey(self.before.get(index), self.held.contains(self.before.get(index)));
        for (0..self.held.count) |index| try snapshot.setKey(self.held.get(index), true);
        try snapshot.setAxis("leftx", self.held.axis("leftx"));
        try recording.recordHostInput(self.session.frame, 1, &self.before, &self.held);
    }
};

test "a hundred actions down at once are all down again when their recording plays" {
    var map: std.Io.Writer.Allocating = .init(allocator);
    defer map.deinit();
    try map.writer.writeByte('{');
    for (1..100) |number| try map.writer.print("\"move_{d}\":{{\"keys\":[\"F\"]}},", .{number});
    try map.writer.writeAll("\"jump\":{\"keys\":[\"F\"]}}");
    var game = try Game.init(map.written());
    defer game.deinit();
    const session = game.session;
    const ops = session.ops();
    try ops.setPlayState(.stopped);
    try ops.setPlayState(.playing);
    var recording = try harness.Replay.init(allocator, .{ .project = "Buttons", .scene = "scenes/main.json", .seed = session.seed, .actions = true });
    defer recording.deinit();
    session.recorder = &recording;
    defer session.recorder = null;
    var keys: HostKeys = .{ .session = session };
    for (0..40) |frame| {
        keys.held.clear();
        if (frame >= 10 and frame < 20) keys.held.add("F");
        try keys.feed(&recording);
        try recording.addDigest(session.frame, session.stateDigest());
        try ops.step(1);
    }
    try expectEqual(@as(f64, 10), game.count("held_jump"));
    try recording.addDigest(session.frame, session.stateDigest());
    session.recorder = null;
    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try session.project.writeFile("replays/hundred.replay", text);
    const again = try ops.replay(allocator, .{ .path = "replays/hundred.replay" });
    defer Session.freeReplayResult(allocator, again);
    try expectEqual(@as(@TypeOf(again.skipped_inputs), 0), again.skipped_inputs);
    try expectEqual(@as(?u64, null), again.diverged_frame);
    try ops.setPlayState(.stopped);
    try ops.loadScene("scenes/main.json");
    try expectSameSeen(session, "replays/hundred.replay", again.final_digest);
}

test "a person's recording plays the same after every button of the map was changed" {
    try expectSameAfter(
        \\{ "jump": { "keys": ["J"], "trigger": "double_tap" }, "dodge": { "keys": ["K"] }, "aim": { "buttons": ["west"] },
        \\  "Horizontal": { "kind": "axis", "keys": ["Right"], "negative_keys": ["Left"], "invert": true } }
    ,
        \\{ "jump": { "keys": ["Space"] },
        \\  "dodge": { "keys": ["Left Shift"], "trigger": "tap" },
        \\  "aim": { "keys": ["Left Shift"], "trigger": "hold", "seconds": 0.3 },
        \\  "Horizontal": { "kind": "axis", "keys": ["D"], "negative_keys": ["A"], "axes": ["leftx"], "curve": 2 } }
    , struct {
        fn drive(keys: *HostKeys, frame: u32) void {
            keys.held.clear();
            if (frame >= 5 and frame < 12) keys.held.add("Space");
            if (frame >= 20 and frame < 26) keys.held.add("Left Shift");
            if (frame >= 30 and frame < 60) keys.held.add("Left Shift");
            if (frame >= 8 and frame < 40) keys.held.setAxis("leftx", 0.15 + @as(f32, @floatFromInt(frame % 7)) * 0.1);
            if (frame >= 44 and frame < 70) keys.held.add("A");
        }
    }.drive, 90);
}

test "what a hand of a split keyboard lends an axis, its recording lends too, whatever the hand's keys are by then" {
    const Hand = struct {
        /// The ticks the first player's own axis was pushed in as it was recorded.
        var pushed: u32 = 0;

        fn drive(keys: *HostKeys, frame: u32) void {
            const session = keys.session;
            if (frame == 0) {
                pushed = 0;
                std.debug.assert(session.controllers.putHand("p2_", 1));
                session.recorder.?.addInput(session.frame, .{ .kind = .controller, .name = "p2_", .phase = .hold }) catch unreachable;
            }
            if (session.scriptInput().?.axis("Horizontal") == 1) pushed += 1;
            keys.held.clear();
            if (frame >= 10 and frame < 20) keys.held.add("Right");
            if (frame >= 15 and frame < 25) keys.held.add("L");
        }
    };
    try expectSameAfter(
        \\{ "keyboard_hands": ["p1_", "p2_"], "jump": { "buttons": ["south"] }, "p2_jump": { "keys": ["K"] },
        \\  "Horizontal": { "kind": "axis", "axes": ["leftx"] }, "p2_Horizontal": { "kind": "axis", "keys": ["J"] } }
    ,
        \\{ "keyboard_hands": ["p1_", "p2_"], "jump": { "buttons": ["south"] }, "p2_jump": { "keys": ["L"] },
        \\  "Horizontal": { "kind": "axis", "axes": ["leftx"] }, "p2_Horizontal": { "kind": "axis", "keys": ["Right"] } }
    , Hand.drive, 40);
    try expectEqual(@as(u32, 10), Hand.pushed);
}

test "a recording made in the car plays the same after the contexts are gone from the map" {
    try expectSameAfter(
        \\{ "contexts": [{ "name": "driving" }], "jump": { "keys": ["Space"] }, "horn": { "keys": ["H"] }, "use": { "keys": ["U"] }, "out": { "keys": ["O"] } }
    , car_input, struct {
        fn drive(keys: *HostKeys, frame: u32) void {
            keys.held.clear();
            if (frame >= 2 and frame < 6) keys.held.add("Space");
            if (frame >= 10 and frame < 30) keys.held.add("E");
            if (frame >= 40 and frame < 50) keys.held.add("Space");
            if (frame >= 60 and frame < 64) keys.held.add("E");
        }
    }.drive, 80);
}

/// What the version before triggers and contexts wrote for the map and the
/// change of the test below, every byte of it.
const written_before =
    \\  "input": {
    \\    "jump": {
    \\      "kind": "digital",
    \\      "keys": [
    \\        "J",
    \\        "Space"
    \\      ],
    \\      "buttons": [
    \\        "south"
    \\      ],
    \\      "dead_zone": 0.15000000596046448
    \\    },
    \\    "Horizontal": {
    \\      "kind": "axis",
    \\      "keys": [
    \\        "D"
    \\      ],
    \\      "negative_keys": [
    \\        "A"
    \\      ],
    \\      "axes": [
    \\        "leftx"
    \\      ],
    \\      "dead_zone": 0.15000000596046448,
    \\      "invert": true,
    \\      "scale": 1.2999999523162842
    \\    },
    \\    "ui_up": {
    \\      "kind": "digital",
    \\      "keys": [
    \\        "Up",
    \\        "W"
    \\      ],
    \\      "buttons": [
    \\        "dpup"
    \\      ],
    \\      "axes": [
    \\        "-lefty"
    \\      ],
    \\      "dead_zone": 0.5,
    \\      "description": "Menu: move the focus up"
    \\    },
;

test "a map that says nothing of triggers, contexts or curves is written as it always was, byte for byte" {
    var game = try Game.init(
        \\{ "jump": { "keys": ["Space"], "buttons": ["south"] },
        \\  "Horizontal": { "kind": "axis", "keys": ["D"], "negative_keys": ["A"], "axes": ["leftx"], "scale": 1.3, "invert": true } }
    );
    defer game.deinit();
    try game.session.ops().setInputMap(.{ .action = "jump", .keys = &.{ "Space", "J" }, .buttons = &.{"south"} });
    const text = try game.session.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(text);
    const from = std.mem.indexOf(u8, text, "  \"input\": {") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(written_before, text[from..][0..@min(written_before.len, text.len - from)]);
}
