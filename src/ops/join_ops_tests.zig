//! **The join screen, in a running game**: what `runtime/join.zig`'s
//! rules reach — the screen as play begins, the seats the game's players get,
//! a recording played back with no devices, and the games that never show it.
//! No SDL: a `haptics.RecordingDevice` is the host's controllers and a
//! `HostInput` its keyboard.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const harness = @import("../harness/harness.zig");
const haptics = @import("../runtime/haptics.zig");
const input_map = @import("../runtime/input_map.zig");
const local_players = @import("../runtime/local_players.zig");
const action_map = @import("../runtime/action_map.zig");
const join_ops = @import("join_ops.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

/// A throwaway project of `template`, played by a person at a window
/// (`Session.local_people`) with a keyboard and two controllers.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    pads: haptics.RecordingDevice = .{ .names = &.{ "Test Pad A", "Test Pad B" } },
    held: [2]input_map.HostInput = @splat(.{}),
    /// What is held on the keyboard.
    keys: input_map.HostInput = .{},
    first: input_map.HostInput = .{},
    others: local_players.OtherPlayers = .{},
    feed: input_map.KeyFeed = .{},
    recorded: local_players.Recorded = .{},

    fn init(template: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, template, "Seats", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        session.local_people = true;
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.setHaptics(null);
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    /// One frame of a host, in `zigame run`'s order: the keyboard, the
    /// controllers to their players, the keys to the keyboard's seat, the
    /// recording if one runs, a step.
    fn frame(self: *Fixture) !void {
        const session = self.session;
        const device = self.pads.device();
        self.first = self.keys;
        self.others.clear();
        session.controllers.sync(device);
        const players = local_players.Frame{
            .controllers = &session.controllers,
            .first = &self.first,
            .others = &self.others,
            .match = session.matchPlayer() != null,
        };
        for (0..device.count()) |index| players.deliver(device.id(index).handle, &self.held[index]);
        players.finish();
        if (session.scriptInput()) |snapshot| self.feed.apply(snapshot, &self.first);
        self.others.apply(session);
        if (session.recorder) |recording| try self.recorded.note(recording, session.frame, &self.first, &self.others, &session.controllers);
        try session.ops().step(1);
    }

    fn frames(self: *Fixture, count: usize) !void {
        for (0..count) |_| try self.frame();
    }

    /// A press and its release on controller `pad` (from 0).
    fn tap(self: *Fixture, pad: usize, button: []const u8) !void {
        self.held[pad].add(button);
        try self.frame();
        self.held[pad].clear();
        try self.frame();
    }

    fn tapKey(self: *Fixture, key: []const u8) !void {
        self.keys.add(key);
        try self.frame();
        self.keys.clear();
        try self.frame();
    }

    fn holderName(self: *Fixture, player: u8) []const u8 {
        const found = self.session.controllers.holder(player) orelse return "";
        return found.name;
    }

    fn joinShown(self: *Fixture) bool {
        return self.session.screens.isShown(join_ops.screen_name);
    }

    fn x(self: *Fixture, name: []const u8) f32 {
        const entity = self.session.findEntityByName(name).?;
        return self.session.world.getComponent(entity, @import("../math/transform.zig").Transform).?.position[0];
    }
};

test "the join screen: Afterimage shows it as play begins, and the first presses take seats 1 and 2 in the order they came" {
    var fixture = try Fixture.init("afterimage");
    defer fixture.deinit();
    const session = fixture.session;
    try fixture.ops().setPlayState(.playing);
    try fixture.frame();
    try expect(fixture.joinShown());
    try expect(session.controllers.joining);

    // The second controller first, then the keyboard: seats 1 and 2.
    try fixture.tap(1, "south");
    try expectEqualStrings("Test Pad B", fixture.holderName(1));
    try expect(fixture.joinShown());
    try fixture.tapKey("Space");
    try expectEqualStrings("Keyboard", fixture.holderName(2));
    try expectEqual(@as(u8, 2), session.controllers.keyboard);
    // Every seat taken: the screen goes, the fight begins, and the first
    // controller, which never pressed, drives nobody.
    try expect(!session.controllers.joining);
    try expect(!fixture.joinShown());
    try expectEqual(@as(u8, 0), session.controllers.rows[0].player);
    try expectEqual(@as(u8, 1), session.controllers.rows[1].player);
    try fixture.frames(62);

    // The keyboard's A walks Kai, player 2, in; the second controller's
    // d-pad walks Rei, player 1; the first controller moves no one.
    const rei = fixture.x("Rei");
    const kai = fixture.x("Kai");
    fixture.held[0].add("dpright");
    try fixture.frames(20);
    fixture.held[0].clear();
    try expectEqual(rei, fixture.x("Rei"));
    try expectEqual(kai, fixture.x("Kai"));
    fixture.keys.add("A");
    try fixture.frames(20);
    fixture.keys.clear();
    try expect(fixture.x("Kai") < kai - 0.2);
    try expectEqual(rei, fixture.x("Rei"));
    fixture.held[1].add("dpright");
    try fixture.frames(20);
    fixture.held[1].clear();
    try expect(fixture.x("Rei") > rei + 0.2);
}

test "the join screen's Start and leave are actions a game rebinds: the new keys and buttons work, the old ones no longer do" {
    var fixture = try Fixture.init("afterimage");
    defer fixture.deinit();
    const session = fixture.session;
    try fixture.ops().setInputMap(.{ .action = "ui_join_start", .keys = &.{"P"}, .buttons = &.{"north"} });
    try fixture.ops().setInputMap(.{ .action = "ui_join_leave", .keys = &.{"L"}, .buttons = &.{"west"} });
    try fixture.ops().setPlayState(.playing);
    try fixture.frame();
    try expect(fixture.joinShown());

    // A controller: Start and B are only presses now; its rebound X leaves.
    try fixture.tap(0, "south");
    try expectEqualStrings("Test Pad A", fixture.holderName(1));
    try fixture.tap(0, "start");
    try expect(session.controllers.joining);
    try fixture.tap(0, "east");
    try expectEqualStrings("Test Pad A", fixture.holderName(1));
    try fixture.tap(0, "west");
    try expectEqualStrings("", fixture.holderName(1));
    try expect(session.controllers.joining);

    // The keyboard: Enter and Esc are only presses; L leaves, P plays.
    try fixture.tapKey("Space");
    try expectEqualStrings("Keyboard", fixture.holderName(1));
    // The screen says the game's keys, not the defaults.
    try expectEqualStrings("[Y] or [P]: play", screenText(&fixture, "join", "Hint"));
    try expectEqualStrings("[X] or [L]: give your seat back", screenText(&fixture, "join", "Leave"));
    try fixture.tapKey("Return");
    try fixture.tapKey("Escape");
    try expect(session.controllers.joining);
    try expectEqualStrings("Keyboard", fixture.holderName(1));
    try fixture.tapKey("L");
    try expectEqualStrings("", fixture.holderName(1));
    try fixture.tapKey("Space");
    try fixture.tapKey("P");
    try expect(!session.controllers.joining);
    try expect(!fixture.joinShown());
    try expectEqual(@as(u8, 1), session.controllers.keyboard);
}

test "the join screen: a person with only a keyboard takes seat 1, plays with Enter, and drives both fighters as before" {
    var fixture = try Fixture.init("afterimage");
    defer fixture.deinit();
    const session = fixture.session;
    fixture.pads.names = &.{};
    try fixture.ops().setPlayState(.playing);
    try fixture.frame();
    try expect(fixture.joinShown());
    try fixture.tapKey("Space");
    try expectEqualStrings("Keyboard", fixture.holderName(1));
    try expect(fixture.joinShown());
    try fixture.tapKey("Return");
    try expect(!session.controllers.joining);
    try expect(!fixture.joinShown());
    try fixture.frames(62);
    const rei = fixture.x("Rei");
    const kai = fixture.x("Kai");
    fixture.keys.add("D");
    fixture.keys.add("Left");
    try fixture.frames(20);
    fixture.keys.clear();
    try expect(fixture.x("Rei") > rei + 0.2);
    try expect(fixture.x("Kai") < kai - 0.2);
}

test "a game that turns the join screen off deals its controllers as before" {
    var fixture = try Fixture.init("afterimage");
    defer fixture.deinit();
    const session = fixture.session;
    try fixture.ops().setInputMap(.{ .action = "", .join_screen = false });
    const text = try session.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "\"join_screen\": false") != null);
    try fixture.ops().setPlayState(.playing);
    try fixture.frames(62);
    try expect(!fixture.joinShown());
    try expect(!session.controllers.joining);
    try expectEqual(@as(u8, 1), session.controllers.keyboard);
    try expectEqual(@as(u8, 1), session.controllers.rows[0].player);
    try expectEqual(@as(u8, 2), session.controllers.rows[1].player);
    const kai = fixture.x("Kai");
    fixture.held[1].setAxis("leftx", -1);
    try fixture.frames(20);
    fixture.held[1].clear();
    try expect(fixture.x("Kai") < kai - 0.2);
}

test "a one-player game never shows the join screen" {
    var fixture = try Fixture.init("platformer");
    defer fixture.deinit();
    const session = fixture.session;
    try fixture.ops().setPlayState(.playing);
    try fixture.frames(3);
    try expect(!fixture.joinShown());
    try expect(!session.controllers.joining);
    try fixture.tap(1, "south");
    try expect(!fixture.joinShown());
    try expectEqual(@as(u8, 1), session.controllers.rows[1].player);
    try expectEqual(@as(u8, 1), session.controllers.keyboard);
}

test "the join screen in a recording: played back with no controllers and no keyboard, the same seats drive the same fight" {
    var fixture = try Fixture.init("afterimage");
    defer fixture.deinit();
    const session = fixture.session;
    var recording = try harness.Replay.init(allocator, .{ .project = "Seats", .scene = "scenes/main.json", .seed = session.seed, .step = Session.fixed_dt });
    defer recording.deinit();
    try fixture.ops().setPlayState(.playing);
    session.recorder = &recording;
    defer session.recorder = null;
    try fixture.frames(3);
    try expect(fixture.joinShown());
    try recording.addDigest(session.frame, session.stateDigest());
    // Seat 1 the keyboard, seat 2 the first controller; the second never presses.
    try fixture.tapKey("Space");
    try fixture.tap(0, "south");
    try expect(!fixture.joinShown());
    try fixture.frames(62);
    const kai = fixture.x("Kai");
    fixture.held[0].setAxis("leftx", -1);
    fixture.held[1].add("dpright");
    fixture.keys.add("D");
    try fixture.frames(20);
    fixture.held[0].clear();
    fixture.held[1].clear();
    fixture.keys.clear();
    try expect(fixture.x("Kai") < kai - 0.2);
    try recording.addDigest(session.frame, session.stateDigest());
    fixture.keys.add("J");
    try fixture.frames(2);
    fixture.keys.clear();
    try fixture.frames(30);
    try recording.addDigest(session.frame, session.stateDigest());

    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "\"kind\":\"join\"") != null);
    try session.project.writeFile("replays/seats.replay", text);
    const replayed = try fixture.ops().replay(allocator, .{ .path = "replays/seats.replay" });
    defer Session.freeReplayResult(allocator, replayed);
    if (replayed.diverged_frame) |at| std.debug.print("the replay diverged at frame {d}\n", .{at});
    try expect(replayed.reproduced());
    try expectEqual(@as(u32, 0), replayed.skipped_inputs);
}

/// Put `source` in a script on an entity of its own, beside the variables it
/// writes.
fn seatScript(fixture: *Fixture, source: []const u8) !void {
    try fixture.session.project.writeFile("scripts/seats.lua", source);
    _ = try fixture.ops().spawn(.{ .name = "Seats", .components_json =
        \\{"Script":{"path":"scripts/seats.lua"},"Variables":{"vars":[
        \\ {"name":"seat1"},{"name":"seat2"},{"name":"joining"},{"name":"joined"},{"name":"again"},{"name":"sat"}]}}
    });
    try fixture.ops().saveScene("scenes/main.json");
}

fn variable(fixture: *Fixture, name: []const u8) f64 {
    return components.variables_mod.getNumber(&fixture.session.world, name) orelse -1;
}

const seat_script =
    \\function on_start(self)
    \\  zigame.vars.set("joined", 0)
    \\  zigame.input.local_players(2)
    \\  zigame.on("players_joined", function(event) zigame.vars.set("joined", event.value) end)
    \\end
    \\function on_update(self, dt)
    \\  local seats = zigame.input.seats()
    \\  if #seats ~= 2 or seats[1].player ~= 1 or seats[2].player ~= 2 then error("two seats") end
    \\  zigame.vars.set("seat1", seats[1].device or -1)
    \\  zigame.vars.set("seat2", seats[2].device or -1)
    \\  zigame.vars.set("joining", zigame.input.joining() and 1 or 0)
    \\end
;

test "a title screen that makes it two players gets the join screen; the script reads the seats and hears players_joined, and so does the replay" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const session = fixture.session;
    try seatScript(&fixture, seat_script);
    var recording = try harness.Replay.init(allocator, .{ .project = "Seats", .scene = "scenes/main.json", .seed = session.seed, .step = Session.fixed_dt });
    defer recording.deinit();
    try fixture.ops().setPlayState(.playing);
    session.recorder = &recording;
    defer session.recorder = null;
    try fixture.frames(3);
    try expect(fixture.joinShown());
    try recording.addDigest(session.frame, session.stateDigest());
    // Seat 1 the second controller (number 2), seat 2 the keyboard (device 0).
    try fixture.tap(1, "south");
    try fixture.tapKey("Return");
    try expect(!fixture.joinShown());
    try fixture.frames(2);
    try expectEqual(@as(f64, 2), variable(&fixture, "seat1"));
    try expectEqual(@as(f64, 0), variable(&fixture, "seat2"));
    try expectEqual(@as(f64, 0), variable(&fixture, "joining"));
    try expectEqual(@as(f64, 2), variable(&fixture, "joined"));
    try recording.addDigest(session.frame, session.stateDigest());

    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try session.project.writeFile("replays/title.replay", text);
    const replayed = try fixture.ops().replay(allocator, .{ .path = "replays/title.replay" });
    defer Session.freeReplayResult(allocator, replayed);
    if (replayed.diverged_frame) |at| std.debug.print("the replay diverged at frame {d}\n", .{at});
    try expect(replayed.reproduced());
    try expectEqual(@as(u32, 0), replayed.skipped_inputs);
}

test "a play test and the agent are dealt their seats, and take them on a join screen they ask for" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const session = fixture.session;
    session.local_people = false;
    try seatScript(&fixture, seat_script);
    try session.project.writeFile("tests/seats.lua",
        \\test("seats by script", function(t)
        \\  t.load("scenes/main.json")
        \\  t.plug_in("A")
        \\  t.step(2)
        \\  t.expect(t.screen("join") == nil, "a play test is dealt its seats")
        \\  t.join_screen()
        \\  t.step(2)
        \\  t.expect(t.screen("join") ~= nil, "the join screen it asked for")
        \\  t.join_press(1)
        \\  t.step(1)
        \\  t.join_press(0)
        \\  t.step(2)
        \\  t.expect(t.screen("join") == nil, "every seat taken")
        \\  t.expect(t.var("seat1") == 1 and t.var("seat2") == 0, "seats in the order pressed")
        \\  t.expect(t.var("joined") == 2, "players_joined says how many")
        \\end)
    );
    const result = try fixture.ops().runTests(allocator, .{ .filter = "seats by script" });
    defer Session.freeTestRunResult(allocator, result);
    for (result.cases) |case| {
        if (case.outcome == .failed) std.debug.print("{s}: {s}\n", .{ case.name, case.message });
    }
    try expectEqual(@as(u32, 1), result.passed);

    // The agent's door: the same seats through the `controllers` op.
    try fixture.ops().setPlayState(.playing);
    try fixture.frames(2);
    try expect(!fixture.joinShown());
    var answer = try fixture.ops().controllers(allocator, .{ .join = .open });
    Session.freeControllers(allocator, answer);
    try fixture.frame();
    try expect(fixture.joinShown());
    answer = try fixture.ops().controllers(allocator, .{ .press = 0 });
    Session.freeControllers(allocator, answer);
    answer = try fixture.ops().controllers(allocator, .{ .press = 0, .button = "Return" });
    defer Session.freeControllers(allocator, answer);
    try expect(!answer.joining);
    try expectEqual(@as(u8, 1), answer.keyboard);
    try expect(answer.join_screen);
    try fixture.frames(2);
    try expect(!fixture.joinShown());
    try expectEqual(@as(f64, 1), variable(&fixture, "joined"));
    try expectError(error.NotFound, fixture.ops().controllers(allocator, .{ .press = 0 }));
}

/// The text of the widget called `name` on the screen called `screen`.
fn screenText(fixture: *Fixture, screen: []const u8, name: []const u8) []const u8 {
    const instance = fixture.session.screens.find(screen) orelse return "";
    var iterator = instance.world.entityIterator();
    while (iterator.next()) |entity| {
        const found = instance.world.getName(entity) orelse continue;
        if (!std.mem.eql(u8, found, name)) continue;
        const text = instance.world.getComponent(entity, components.Text) orelse return "";
        return inWords(text.getText());
    }
    return "";
}

/// A line with the buttons drawn in it by their names. Good until the next one.
fn inWords(line: []const u8) []const u8 {
    const Last = struct {
        var buffer: [512]u8 = undefined;
    };
    return @import("../ui/button_run.zig").plain(line, .{}, &Last.buffer);
}

test "the join screen shows each seat's holder by the device's name, and a game's own screen called join is shown instead and filled the same" {
    var fixture = try Fixture.init("afterimage");
    defer fixture.deinit();
    const session = fixture.session;
    try fixture.ops().setPlayState(.playing);
    try fixture.frame();
    try expectEqualStrings("Press [A] or [Enter]", screenText(&fixture, "join", "Seat1Name"));
    try expectEqualStrings("Waiting for 1 more to join", screenText(&fixture, "join", "Hint"));
    try fixture.tap(1, "south");
    try expectEqualStrings("Test Pad B", screenText(&fixture, "join", "Seat1Name"));
    try expectEqualStrings("[Menu] or [Enter]: play", screenText(&fixture, "join", "Hint"));
    try expectEqualStrings("[B] or [Esc]: give your seat back", screenText(&fixture, "join", "Leave"));
    try expectEqualStrings("Press [A] or [Enter]", screenText(&fixture, "join", "Seat2Name"));
    try fixture.ops().setPlayState(.stopped);

    // Its own: the engine's file with another heading, listed as `join`.
    const engine = @embedFile("../ui/join_screen.json");
    const own = try std.mem.replaceOwned(u8, allocator, engine, "Who's playing?", "Pick your fighter");
    defer allocator.free(own);
    try session.project.writeFile("ui/my_join.json", own);
    const scene = try session.project.readFile(allocator, "scenes/main.json", 1 << 22);
    defer allocator.free(scene);
    const listed = try std.mem.replaceOwned(u8, allocator, scene, "\"screens\": [", "\"screens\": [{\"name\": \"join\", \"path\": \"ui/my_join.json\", \"show_on_start\": false},");
    defer allocator.free(listed);
    try expect(listed.len > scene.len);
    try session.project.writeFile("scenes/main.json", listed);
    try session.loadDefaultScene();
    try fixture.ops().setInputMap(.{ .action = "", .join_minimum = 2 });
    try fixture.ops().setPlayState(.playing);
    try fixture.frame();
    try expectEqualStrings("ui/my_join.json", session.screens.find("join").?.path());
    try expectEqualStrings("Pick your fighter", screenText(&fixture, "join", "Heading"));
    try fixture.tapKey("Space");
    try expectEqualStrings("Keyboard", screenText(&fixture, "join", "Seat1Name"));
    try expectEqualStrings("Waiting for 1 more to join", screenText(&fixture, "join", "Hint"));
    // Start with one seat of the two it waits for does nothing.
    try fixture.tapKey("Return");
    try expect(session.controllers.joining);
    try fixture.tap(0, "south");
    try expect(!session.controllers.joining);
    try expect(session.screens.find("join") == null);
}

/// Whether the widget `name` on `screen` is shown, whatever kind it is.
fn widgetShown(fixture: *Fixture, screen: []const u8, name: []const u8) ?bool {
    const instance = fixture.session.screens.find(screen) orelse return null;
    const entity = findIn(&instance.world, name) orelse return null;
    inline for (.{ components.Panel, components.Text, components.Button, components.Image }) |Kind| {
        if (instance.world.getComponent(entity, Kind)) |widget| return widget.visible;
    }
    return null;
}

fn buttonOn(fixture: *Fixture, screen: []const u8, name: []const u8) ?*const components.Button {
    const instance = fixture.session.screens.find(screen) orelse return null;
    return instance.world.getComponent(findIn(&instance.world, name) orelse return null, components.Button);
}

fn findIn(world: anytype, name: []const u8) ?api.Entity {
    var iterator = world.entityIterator();
    while (iterator.next()) |entity| {
        const found = world.getName(entity) orelse continue;
        if (std.mem.eql(u8, found, name)) return entity;
    }
    return null;
}

/// A game's own join screen made of other widgets: picture cards, a button
/// for the name, and a mark for a taken seat and one for an empty one.
const art_join_screen =
    \\{"zigame_scene": 1, "entities": [
    \\ {"id": 0, "name": "Screen", "parent": null, "components": {"Screen": {"name": "join", "captures_input": true, "order": 900}}},
    \\ {"id": 1, "name": "Seat1", "parent": 0, "components": {"Image": {"texture": "ui/card.png", "size": [30, 40], "width_mode": "percent", "height_mode": "percent", "anchor": "left"}}},
    \\ {"id": 2, "name": "Seat1Name", "parent": 1, "components": {"Button": {"label": "-", "text_color": "#ff00ffff", "style": "neon"}}},
    \\ {"id": 3, "name": "Seat1Taken", "parent": 1, "components": {"Image": {"texture": "ui/ready.png"}}},
    \\ {"id": 4, "name": "Seat1Empty", "parent": 1, "components": {"Text": {"text": "?"}}},
    \\ {"id": 5, "name": "Seat2", "parent": 0, "components": {"Image": {"texture": "ui/card.png", "anchor": "center"}}},
    \\ {"id": 6, "name": "Seat3", "parent": 0, "components": {"Image": {"texture": "ui/card.png", "anchor": "right"}}},
    \\ {"id": 7, "name": "Hint", "parent": 0, "components": {"Button": {"label": "-", "focusable": false}}}
    \\]}
;

test "a game's own join screen can be pictures and buttons: cards of any kind show for the seats in play, a button carries the name, and taken and empty marks follow the seat" {
    var fixture = try Fixture.init("afterimage");
    defer fixture.deinit();
    const session = fixture.session;
    try session.project.writeFile("ui/art_join.json", art_join_screen);
    const scene = try session.project.readFile(allocator, "scenes/main.json", 1 << 22);
    defer allocator.free(scene);
    const listed = try std.mem.replaceOwned(u8, allocator, scene, "\"screens\": [", "\"screens\": [{\"name\": \"join\", \"path\": \"ui/art_join.json\", \"show_on_start\": false},");
    defer allocator.free(listed);
    try expect(listed.len > scene.len);
    try session.project.writeFile("scenes/main.json", listed);
    try session.loadDefaultScene();
    try fixture.ops().setPlayState(.playing);
    try fixture.frame();
    try expectEqualStrings("ui/art_join.json", session.screens.find("join").?.path());

    // Two players: the first two picture cards show, the third is put away.
    try expectEqual(@as(?bool, true), widgetShown(&fixture, "join", "Seat1"));
    try expectEqual(@as(?bool, true), widgetShown(&fixture, "join", "Seat2"));
    try expectEqual(@as(?bool, false), widgetShown(&fixture, "join", "Seat3"));
    try expectEqualStrings("Press [A] or [Enter]", inWords(buttonOn(&fixture, "join", "Seat1Name").?.getLabel()));
    try expectEqualStrings("Waiting for 1 more to join", inWords(buttonOn(&fixture, "join", "Hint").?.getLabel()));
    try expectEqual(@as(?bool, false), widgetShown(&fixture, "join", "Seat1Taken"));
    try expectEqual(@as(?bool, true), widgetShown(&fixture, "join", "Seat1Empty"));

    try fixture.tapKey("Space");
    try expectEqualStrings("Keyboard", inWords(buttonOn(&fixture, "join", "Seat1Name").?.getLabel()));
    try expectEqual(@as(?bool, true), widgetShown(&fixture, "join", "Seat1Taken"));
    try expectEqual(@as(?bool, false), widgetShown(&fixture, "join", "Seat1Empty"));
    // The game's own colour for the name stays: the engine recolours only
    // the roles its own screen uses.
    try expectEqualStrings("#ff00ffff", buttonOn(&fixture, "join", "Seat1Name").?.getTextColor());
    try expectEqualStrings("neon", buttonOn(&fixture, "join", "Seat1Name").?.getStyle());
}

/// Run 9's Afterimage (round-fixes10): one keyboard split in two hands — the
/// left WASD with F G H R, the right the arrows with J K L I; F and J take a
/// seat (`light` is a join action).
fn useHands(fixture: *Fixture) !void {
    try fixture.ops().setInputMap(.{ .action = "", .keyboard_hands = &.{ "p1_", "p2_" }, .join_actions = &.{ "ui_accept", "ui_join_start", "light" } });
    const rows = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "left", "A", "Left" }, .{ "right", "D", "Right" }, .{ "up", "W", "Up" },   .{ "down", "S", "Down" },
        .{ "light", "F", "J" },   .{ "medium", "G", "K" },    .{ "heavy", "H", "L" }, .{ "special", "R", "I" },
    };
    var buffer: [32]u8 = undefined;
    for (rows) |row| {
        // The plain names go: each hand's prefixed ones are all there is.
        fixture.ops().setInputMap(.{ .action = row[0], .remove = true }) catch {};
        try fixture.ops().setInputMap(.{ .action = try std.fmt.bufPrint(&buffer, "p1_{s}", .{row[0]}), .keys = &.{row[1]} });
        try fixture.ops().setInputMap(.{ .action = try std.fmt.bufPrint(&buffer, "p2_{s}", .{row[0]}), .keys = &.{row[2]} });
    }
}

test "set_input_map writes the hands and the join actions to project.json, a label alone renames a hand, and off and default put them back" {
    var fixture = try Fixture.init("afterimage");
    defer fixture.deinit();
    const session = fixture.session;
    try useHands(&fixture);
    try fixture.ops().setInputMap(.{ .action = "", .hand_names = &.{ "", "Arrows" } });
    try expectEqualStrings("Left hand", session.input_map.handName(0));
    try expectEqualStrings("Arrows", session.input_map.handName(1));
    try expectEqualStrings("J", session.input_map.handJoinKey(1).?);
    {
        const text = try session.project.readFile(allocator, "project.json", 1 << 20);
        defer allocator.free(text);
        var read = try action_map.fromManifestJson(allocator, text);
        defer read.deinit();
        try expectEqual(@as(usize, 2), read.hand_count);
        try expectEqualStrings("p2_", read.handPrefix(1));
        try expectEqualStrings("Arrows", read.handName(1));
        try expectEqual(@as(usize, 3), read.joinActionCount());
        try expectEqualStrings("light", read.joinAction(2));
    }
    try expectError(error.InvalidField, fixture.ops().setInputMap(.{ .action = "", .keyboard_hands = &.{ "p1_", "p1_" } }));
    try expectEqual(@as(usize, 2), session.input_map.hand_count);
    try fixture.ops().setInputMap(.{ .action = "", .keyboard_hands = &.{}, .join_actions = &.{} });
    const text = try session.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "keyboard_hands") == null);
    try expect(std.mem.indexOf(u8, text, "join_actions") == null);
    try expectEqual(@as(usize, 0), session.input_map.hand_count);
    try expectEqualStrings("ui_accept", session.input_map.joinAction(0));
}

test "one keyboard, two people: the right hand's J and the left hand's F take seats 1 and 2, each labelled, each hand moves its own seat's fighter, and a replay seats the same with no keyboard" {
    var fixture = try Fixture.init("afterimage");
    defer fixture.deinit();
    const session = fixture.session;
    fixture.pads.names = &.{};
    try useHands(&fixture);
    var recording = try harness.Replay.init(allocator, .{ .project = "Hands", .scene = "scenes/main.json", .seed = session.seed, .step = Session.fixed_dt });
    defer recording.deinit();
    try fixture.ops().setPlayState(.playing);
    session.recorder = &recording;
    defer session.recorder = null;
    try fixture.frame();
    try expect(fixture.joinShown());
    try expectEqualStrings("Press [A], [F] or [J]", screenText(&fixture, "join", "Seat1Name"));
    try expectEqualStrings("[B] or [Esc]: back", screenText(&fixture, "join", "Leave"));
    try recording.addDigest(session.frame, session.stateDigest());
    // A hand's other keys and the keyboard's common ones take no seat.
    try fixture.tapKey("K");
    try fixture.tapKey("Return");
    try expectEqual(@as(u8, 0), session.controllers.taken());
    try fixture.tapKey("J");
    try expectEqualStrings("Right hand", fixture.holderName(1));
    try expectEqualStrings("Right hand", screenText(&fixture, "join", "Seat1Name"));
    // A seated hand's key takes no second seat, so an empty one no longer offers it.
    try expectEqualStrings("Press [A] or [F]", screenText(&fixture, "join", "Seat2Name"));
    try expectEqualStrings("[B] or [Esc]: give your seat back", screenText(&fixture, "join", "Leave"));
    try fixture.tapKey("F");
    try expectEqualStrings("Left hand", fixture.holderName(2));
    try expect(!fixture.joinShown());
    try fixture.frames(62);
    try recording.addDigest(session.frame, session.stateDigest());

    // Seat 1 (Rei) is the right hand's: its Left walks Rei back. Seat 2
    // (Kai) is the left hand's: its D walks Kai back. Neither moves the other.
    const rei = fixture.x("Rei");
    const kai = fixture.x("Kai");
    fixture.keys.add("Left");
    try fixture.frames(20);
    fixture.keys.clear();
    try expect(fixture.x("Rei") < rei - 0.2);
    try expectEqual(kai, fixture.x("Kai"));
    const rei_after = fixture.x("Rei");
    fixture.keys.add("D");
    try fixture.frames(20);
    fixture.keys.clear();
    try expect(fixture.x("Kai") > kai + 0.2);
    try expectEqual(rei_after, fixture.x("Rei"));
    try fixture.frames(2);
    try recording.addDigest(session.frame, session.stateDigest());

    // The controllers' answer lists the hands and their seats.
    const answer = try fixture.ops().controllers(allocator, .{});
    defer Session.freeControllers(allocator, answer);
    try expectEqual(@as(usize, 2), answer.hands.len);
    try expectEqualStrings("p2_", answer.hands[1].prefix);
    try expectEqualStrings("Right hand", answer.hands[1].name);
    try expectEqual(@as(u8, 1), answer.hands[1].player);
    try expectEqual(@as(u8, 2), answer.hands[0].player);
    try expectEqual(@as(u8, 0), answer.keyboard);

    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "\"name\":\"p2_\"") != null);
    try session.project.writeFile("replays/hands.replay", text);
    const replayed = try fixture.ops().replay(allocator, .{ .path = "replays/hands.replay" });
    defer Session.freeReplayResult(allocator, replayed);
    if (replayed.diverged_frame) |at| std.debug.print("the replay diverged at frame {d}\n", .{at});
    try expect(replayed.reproduced());
    try expectEqual(@as(u32, 0), replayed.skipped_inputs);
}

test "a play test seats the hands with t.join_press(0, key), and t.join_screen in a game for one says why it cannot" {
    var fixture = try Fixture.init("afterimage");
    defer fixture.deinit();
    const session = fixture.session;
    session.local_people = false;
    try useHands(&fixture);
    // The agent's door first: the same presses through the `controllers` op.
    try fixture.ops().setPlayState(.playing);
    try fixture.frames(2);
    try expect(!fixture.joinShown());
    var answer = try fixture.ops().controllers(allocator, .{ .join = .open });
    Session.freeControllers(allocator, answer);
    answer = try fixture.ops().controllers(allocator, .{ .press = 0, .button = "J" });
    try expectEqual(@as(u8, 1), answer.hands[1].player);
    try expectEqual(@as(u8, 0), answer.hands[0].player);
    Session.freeControllers(allocator, answer);
    answer = try fixture.ops().controllers(allocator, .{ .press = 0 });
    try expectEqual(@as(u8, 2), answer.hands[0].player);
    try expect(!answer.joining);
    Session.freeControllers(allocator, answer);
    try fixture.ops().setPlayState(.stopped);
    try session.project.writeFile("tests/hands.lua",
        \\test("hands by script", function(t)
        \\  t.load("scenes/main.json")
        \\  t.step(2)
        \\  t.expect(t.screen("join") == nil, "a play test is dealt its seats")
        \\  t.join_screen()
        \\  t.step(1)
        \\  t.expect(t.screen("join") ~= nil, "the screen is up")
        \\  t.join_press(0, "J")
        \\  t.step(1)
        \\  t.expect(t.screen("join") ~= nil, "one hand seated, the screen stays")
        \\  t.join_press(0)
        \\  t.step(2)
        \\  t.expect(t.screen("join") == nil, "both hands seated")
        \\end)
        \\test("one player", function(t)
        \\  t.load("scenes/main.json")
        \\  t.step(1)
        \\  t.join_screen()
        \\end)
    );
    const result = try fixture.ops().runTests(allocator, .{ .filter = "hands by script" });
    defer Session.freeTestRunResult(allocator, result);
    for (result.cases) |case| {
        if (case.outcome == .failed) std.debug.print("{s}: {s}\n", .{ case.name, case.message });
    }
    try expectEqual(@as(u32, 1), result.passed);

    try fixture.ops().setInputMap(.{ .action = "", .local_players = 1 });
    const alone = try fixture.ops().runTests(allocator, .{ .filter = "one player" });
    defer Session.freeTestRunResult(allocator, alone);
    try expectEqual(@as(u32, 1), alone.failed);
    try expect(std.mem.indexOf(u8, alone.cases[0].message, "t.join_screen: the join screen is for 2 or more players, and this game has 1") != null);
}

const cancel_script =
    \\function on_start(self)
    \\  zigame.vars.set("joined", 0)
    \\  zigame.vars.set("again", 0)
    \\  zigame.input.local_players(2)
    \\  zigame.on("players_joined", function(event) zigame.vars.set("joined", 1) end)
    \\  zigame.on("join_cancelled", function(event)
    \\    zigame.vars.set("again", zigame.vars.get("again") + 1)
    \\    zigame.vars.set("seat1", zigame.input.local_players())
    \\    zigame.vars.set("sat", event.value)
    \\    -- The title's "Two players" again.
    \\    zigame.input.local_players(2)
    \\  end)
    \\end
;

test "Back with nobody seated leaves the join screen: the game hears join_cancelled at one player again, a Two players brings it back, and B with a seat taken only gives it back" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const session = fixture.session;
    try seatScript(&fixture, cancel_script);
    try fixture.ops().setPlayState(.playing);
    try fixture.frames(3);
    try expect(fixture.joinShown());
    // B (or Esc) takes no seat.
    try expectEqualStrings("Press [A] or [Enter]", screenText(&fixture, "join", "Seat1Name"));
    try expectEqualStrings("[B] or [Esc]: back", screenText(&fixture, "join", "Leave"));
    try fixture.tap(0, "east");
    try fixture.frames(2);
    try expectEqual(@as(f64, 1), variable(&fixture, "again"));
    try expectEqual(@as(f64, 0), variable(&fixture, "joined"));
    // The project's own number (one) as the game hears it, so its "Two
    // players" puts the screen up again.
    try expectEqual(@as(f64, 1), variable(&fixture, "seat1"));
    // Nobody sat down: the event's value says so, as players_joined's does.
    try expectEqual(@as(f64, 0), variable(&fixture, "sat"));
    try expect(fixture.joinShown());
    try expectEqual(@as(u8, 2), session.controllers.players);

    // With a seat taken, B gives that seat back and the screen stays.
    try fixture.tap(1, "south");
    try expectEqualStrings("Test Pad B", fixture.holderName(1));
    try fixture.tap(1, "east");
    try expect(fixture.joinShown());
    try expectEqual(@as(u8, 0), session.controllers.taken());
    try fixture.frames(2);
    try expectEqual(@as(f64, 1), variable(&fixture, "again"));
}
