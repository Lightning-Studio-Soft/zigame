//! **Each controller is a player, in a running game** (docs/PROJECT_FORMAT.md ->
//! "Gamepads"): what the rules in `runtime/local_players.zig` reach — the game's
//! scripts, menus, rumble, recordings and the `controllers` op. No SDL: a
//! `haptics.RecordingDevice` is the host's controllers.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const harness = @import("../harness/harness.zig");
const haptics = @import("../runtime/haptics.zig");
const input_map = @import("../runtime/input_map.zig");
const local_players = @import("../runtime/local_players.zig");
const screen_ops = @import("screen_ops.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A throwaway project of `template`, played by a host with two controllers.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    /// The host's controllers, and what is held on each.
    pads: haptics.RecordingDevice = .{},
    held: [2]input_map.HostInput = @splat(.{}),
    /// The host's frame, as `zigame run` and the editor's preview keep it.
    first: input_map.HostInput = .{},
    /// What the keyboard holds: the start of each frame's `first`.
    keys: input_map.HostInput = .{},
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
        var project = try Project.createWithOptions(allocator, root, template, "Pads", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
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

    /// One frame of a host: the controllers to their players, the recording if
    /// one runs, a step.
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
        if (session.scriptInput()) |snapshot| self.feed.apply(snapshot, &self.first);
        self.others.apply(session);
        if (session.recorder) |recording| try self.recorded.note(recording, session.frame, &self.first, &self.others, &session.controllers);
        try session.ops().step(1);
    }

    fn frames(self: *Fixture, count: usize) !void {
        for (0..count) |_| try self.frame();
    }

    /// Put `source` in a script on an entity of its own, beside the game's
    /// variables it writes.
    fn script(self: *Fixture, source: []const u8) !void {
        try self.session.project.writeFile("scripts/pads.lua", source);
        _ = try self.ops().spawn(.{ .name = "Pads", .components_json =
            \\{"Script":{"path":"scripts/pads.lua"},"Variables":{"vars":[
            \\ {"name":"players"},{"name":"seen"},{"name":"joins"},{"name":"leaves"},{"name":"left"},
            \\ {"name":"first"},{"name":"second"},{"name":"A"},{"name":"B"}]}}
        });
    }

    fn variable(self: *Fixture, name: []const u8) f64 {
        return components.variables_mod.getNumber(&self.session.world, name) orelse -1;
    }

    fn fighterHealth(self: *Fixture, name: []const u8) i32 {
        const entity = self.session.findEntityByName(name).?;
        return self.session.world.getComponent(entity, components.Fighter).?.health;
    }

    fn x(self: *Fixture, name: []const u8) f32 {
        const entity = self.session.findEntityByName(name).?;
        return self.session.world.getComponent(entity, @import("../math/transform.zig").Transform).?.position[0];
    }
};

test "two controllers in Afterimage: each drives its own fighter, and the recording plays the same fight with none" {
    var fixture = try Fixture.init("afterimage");
    defer fixture.deinit();
    const session = fixture.session;
    var recording = try harness.Replay.init(allocator, .{ .project = "Pads", .scene = "scenes/main.json", .seed = session.seed, .step = Session.fixed_dt });
    defer recording.deinit();
    try fixture.ops().setPlayState(.playing);
    session.recorder = &recording;
    defer session.recorder = null;
    // The round's intro, and a frame to act on.
    try fixture.frames(62);

    // The second controller's stick: Kai walks in, and Rei stands.
    const rei = fixture.x("Rei");
    const kai = fixture.x("Kai");
    fixture.held[1].setAxis("leftx", -1);
    try fixture.frames(20);
    fixture.held[1].clear();
    try expect(fixture.x("Kai") < kai - 0.2);
    try expectEqual(rei, fixture.x("Rei"));

    // The first one's: Rei walks in, until he is against Kai.
    fixture.held[0].add("dpright");
    try fixture.frames(60);
    fixture.held[0].clear();
    try fixture.frames(2);
    try expect(fixture.x("Rei") > rei + 0.2);
    try recording.addDigest(session.frame, session.stateDigest());

    // Kai's jab, from the second controller.
    const full = fixture.fighterHealth("Rei");
    fixture.held[1].add("west");
    try fixture.frames(2);
    fixture.held[1].clear();
    try fixture.frames(30);
    try expectEqual(full - 30, fixture.fighterHealth("Rei"));

    // Pulled out in the middle of a fight: the fight waits for it. Put back,
    // it is still Kai's, and whoever is ready goes on.
    fixture.pads.names = &.{"Test Pad A"};
    try fixture.frames(10);
    try expect(session.screens.isShown("lost_controller"));
    fixture.pads.names = &.{ "Test Pad A", "Test Pad B" };
    try fixture.frames(30);
    fixture.held[0].add("south");
    try fixture.frames(1);
    fixture.held[0].clear();
    try fixture.frames(1);
    try expect(!session.screens.isShown("lost_controller"));
    fixture.held[1].add("west");
    try fixture.frames(2);
    fixture.held[1].clear();
    try fixture.frames(30);
    try expectEqual(full - 60, fixture.fighterHealth("Rei"));
    try recording.addDigest(session.frame, session.stateDigest());

    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try session.project.writeFile("replays/two.replay", text);
    const replayed = try fixture.ops().replay(allocator, .{ .path = "replays/two.replay" });
    defer Session.freeReplayResult(allocator, replayed);
    if (replayed.diverged_frame) |at| std.debug.print("the replay diverged at frame {d}\n", .{at});
    try expect(replayed.reproduced());
    try expectEqual(@as(u32, 0), replayed.skipped_inputs);
}

/// Run 8's input map: every action prefixed, each set on keys and pad buttons.
const prefixed_manifest =
    \\{"name":"afterimage","engine":"0.1.0","default_scene":"scenes/main.json","input":{"local_players":2,
    \\"p1_left":{"keys":["A"],"buttons":["dpleft"],"axes":["-leftx"],"dead_zone":0.5},
    \\"p1_right":{"keys":["D"],"buttons":["dpright"],"axes":["leftx"],"dead_zone":0.5},
    \\"p1_up":{"keys":["W"],"buttons":["dpup"]},"p1_down":{"keys":["S"],"buttons":["dpdown"]},
    \\"p1_light":{"keys":["F"],"buttons":["west"]},"p1_medium":{"keys":["G"],"buttons":["north"]},
    \\"p1_heavy":{"keys":["H"],"buttons":["east"]},"p1_special":{"keys":["R"],"buttons":["south"]},
    \\"p2_left":{"keys":["Left"],"buttons":["dpleft"],"axes":["-leftx"],"dead_zone":0.5},
    \\"p2_right":{"keys":["Right"],"buttons":["dpright"],"axes":["leftx"],"dead_zone":0.5},
    \\"p2_up":{"keys":["Up"],"buttons":["dpup"]},"p2_down":{"keys":["Down"],"buttons":["dpdown"]},
    \\"p2_light":{"keys":["J"],"buttons":["west"]},"p2_medium":{"keys":["K"],"buttons":["north"]},
    \\"p2_heavy":{"keys":["L"],"buttons":["east"]},"p2_special":{"keys":["I"],"buttons":["south"]},
    \\"pause":{"keys":["Escape"],"buttons":["start"]}}}
;

// Run 8: a game that names every action with a prefix. Player 2's pad drove
// nothing (a fighter read its prefixed names from slot 1 alone), and player
// 1's pad pressed `p2_light` there too.
test "every action prefixed: each controller drives its own fighter, and one keyboard still drives both" {
    var fixture = try Fixture.init("afterimage");
    defer fixture.deinit();
    const session = fixture.session;
    try session.project.writeFile("project.json", prefixed_manifest);
    // Rei answers to `p1_` in the scene file, so the replay's load reads it too.
    const scene = try session.project.readFile(allocator, "scenes/main.json", 1 << 22);
    defer allocator.free(scene);
    const edited = try std.mem.replaceOwned(u8, allocator, scene, "\"input_prefix\": \"\"", "\"input_prefix\": \"p1_\"");
    defer allocator.free(edited);
    try expect(edited.len == scene.len + 3);
    try session.project.writeFile("scenes/main.json", edited);
    try session.loadDefaultScene();
    var recording = try harness.Replay.init(allocator, .{ .project = "Pads", .scene = "scenes/main.json", .seed = session.seed, .step = Session.fixed_dt });
    defer recording.deinit();
    try fixture.ops().setPlayState(.playing);
    session.recorder = &recording;
    defer session.recorder = null;
    try fixture.frames(62);
    // Walk them together: Rei on the first pad, Kai on the second.
    fixture.held[0].add("dpright");
    fixture.held[1].add("dpleft");
    try fixture.frames(60);
    fixture.held[0].clear();
    fixture.held[1].clear();
    try fixture.frames(2);

    // Kai's jab, from the second controller.
    const full = fixture.fighterHealth("Rei");
    fixture.held[1].add("west");
    try fixture.frames(2);
    fixture.held[1].clear();
    try fixture.frames(30);
    try expectEqual(full - 30, fixture.fighterHealth("Rei"));

    // Rei's jab, from the first: Kai is hit, and Kai throws nothing back.
    const kai_full = fixture.fighterHealth("Kai");
    fixture.held[0].add("west");
    try fixture.frames(2);
    fixture.held[0].clear();
    try fixture.frames(30);
    try expectEqual(full - 30, fixture.fighterHealth("Rei"));
    try expectEqual(kai_full - 30, fixture.fighterHealth("Kai"));
    try recording.addDigest(session.frame, session.stateDigest());

    // Both controllers out: one keyboard, `p2_` keys for Kai.
    fixture.pads.names = &.{};
    try fixture.frames(2);
    const kai = fixture.fighterHealth("Kai");
    fixture.keys.add("J");
    try fixture.frames(2);
    fixture.keys.clear();
    try fixture.frames(30);
    try expectEqual(full - 60, fixture.fighterHealth("Rei"));
    try expectEqual(kai, fixture.fighterHealth("Kai"));
    try recording.addDigest(session.frame, session.stateDigest());

    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try session.project.writeFile("replays/prefixed.replay", text);
    const replayed = try fixture.ops().replay(allocator, .{ .path = "replays/prefixed.replay" });
    defer Session.freeReplayResult(allocator, replayed);
    if (replayed.diverged_frame) |at| std.debug.print("the replay diverged at frame {d}\n", .{at});
    try expect(replayed.reproduced());
}

test "a game says how many play, hears a controller go and come back, and the replay hears the same" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const session = fixture.session;
    try fixture.script(
        \\local function count(name) zigame.vars.set(name, (zigame.vars.get(name) or 0) + 1) end
        \\function on_start(self)
        \\  zigame.input.local_players(2)
        \\  zigame.vars.set("players", zigame.input.local_players())
        \\  zigame.vars.set("seen", #zigame.input.controllers())
        \\  zigame.vars.set("joins", 0)
        \\  zigame.vars.set("leaves", 0)
        \\  zigame.on("controller_joined", function(event) count("joins") end)
        \\  zigame.on("controller_left", function(event) count("leaves") zigame.vars.set("left", event.value) end)
        \\end
        \\function on_update(self, dt)
        \\  local second = zigame.input.controllers()[2]
        \\  zigame.vars.set("second", second.connected and second.player or 0)
        \\  if second.name ~= "Test Pad B" or second.number ~= 2 then error(second.name) end
        \\  if zigame.input.player(2).pressed("jump") then
        \\    if not zigame.input.move_controller(1, 2) then error("not moved") end
        \\    if zigame.input.move_controller(3, 1) or zigame.input.move_controller(1, 3) then error("moved") end
        \\    zigame.vars.set("first", zigame.input.controllers()[1].player)
        \\  end
        \\end
    );
    try fixture.ops().saveScene("scenes/main.json");
    var recording = try harness.Replay.init(allocator, .{ .project = "Pads", .scene = "scenes/main.json", .seed = session.seed, .step = Session.fixed_dt });
    defer recording.deinit();
    try fixture.ops().setPlayState(.playing);
    session.recorder = &recording;
    defer session.recorder = null;
    try fixture.frames(5);
    try expectEqual(@as(usize, 0), session.scriptErrors().len);
    try expectEqual(@as(f64, 2), fixture.variable("players"));
    try expectEqual(@as(f64, 2), fixture.variable("seen"));
    try expectEqual(@as(f64, 2), fixture.variable("second"));
    // What was plugged in as the game began is no news.
    try expectEqual(@as(f64, 0), fixture.variable("joins"));

    fixture.pads.names = &.{"Test Pad A"};
    fixture.held[0].add("south");
    try fixture.frames(3);
    fixture.held[0].clear();
    try expectEqual(@as(f64, 1), fixture.variable("leaves"));
    try expectEqual(@as(f64, 2), fixture.variable("left"));
    try expectEqual(@as(f64, 0), fixture.variable("second"));

    fixture.pads.names = &.{ "Test Pad A", "Test Pad B" };
    try fixture.frames(3);
    try expectEqual(@as(f64, 1), fixture.variable("joins"));
    try expectEqual(@as(f64, 2), fixture.variable("second"));

    // Its own button, read as player 2's; the game hands over the other one.
    fixture.held[1].add("south");
    try fixture.frames(2);
    fixture.held[1].clear();
    try fixture.frames(2);
    try expectEqual(@as(f64, 2), fixture.variable("first"));
    try expectEqual(@as(usize, 0), session.scriptErrors().len);
    try recording.addDigest(session.frame, session.stateDigest());

    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try session.project.writeFile("replays/pads.replay", text);
    const replayed = try fixture.ops().replay(allocator, .{ .path = "replays/pads.replay" });
    defer Session.freeReplayResult(allocator, replayed);
    if (replayed.diverged_frame) |at| std.debug.print("the replay diverged at frame {d}\n", .{at});
    try expect(replayed.reproduced());

    // The next scene is played by the same two people; the next Play is not.
    try fixture.ops().loadScene("scenes/main.json");
    try expectEqual(@as(u8, 2), session.controllers.players);
    try fixture.ops().setPlayState(.playing);
    try fixture.ops().setPlayState(.stopped);
    try expectEqual(@as(u8, 1), session.controllers.players);
}

test "the controllers op says whose each is and moves one; a project says how many play" {
    var fixture = try Fixture.init("top_down_2d");
    defer fixture.deinit();
    const session = fixture.session;
    const ops = fixture.ops();
    session.setHaptics(fixture.pads.device());
    {
        const alone = try ops.controllers(allocator, .{});
        defer Session.freeControllers(allocator, alone);
        try expectEqual(@as(u8, 1), alone.local_players);
        for (alone.controllers) |row| try expectEqual(@as(u8, 1), row.player);
        // In a one-player game there is nobody else to give one to.
        try std.testing.expectError(error.NotFound, ops.controllers(allocator, .{ .controller = 2, .player = 2 }));
    }
    try ops.setInputMap(.{ .action = "", .local_players = 2 });
    const pair = try ops.controllers(allocator, .{});
    defer Session.freeControllers(allocator, pair);
    try expectEqual(@as(u8, 2), pair.local_players);
    try expectEqual(@as(usize, 2), pair.controllers.len);
    try expectEqualStrings("Test Pad B", pair.controllers[1].name);
    try expectEqual(@as(u8, 2), pair.controllers[1].number);
    try expectEqual(@as(u8, 2), pair.controllers[1].player);
    try expect(pair.controllers[1].connected);

    const moved = try ops.controllers(allocator, .{ .controller = 2, .player = 1 });
    defer Session.freeControllers(allocator, moved);
    try expectEqual(@as(u8, 1), moved.controllers[1].player);
    try std.testing.expectError(error.NotFound, ops.controllers(allocator, .{ .controller = 2, .player = 3 }));
    try std.testing.expectError(error.NotFound, ops.controllers(allocator, .{ .controller = 3, .player = 1 }));
    try std.testing.expectError(error.InvalidJson, ops.controllers(allocator, .{ .controller = 2 }));

    try std.testing.expectError(error.InvalidField, ops.setInputMap(.{ .action = "", .local_players = 9 }));
    try std.testing.expectError(error.InvalidField, ops.setInputMap(.{ .action = "local_players", .keys = &.{"P"} }));
    const reopened = try Session.open(allocator, std.testing.io, fixture.root);
    defer reopened.deinit();
    try expectEqual(@as(u8, 2), reopened.localPlayers());

    // In a network match every controller here is this machine's one player's.
    session.input_source = .network;
    const match = try ops.controllers(allocator, .{});
    defer Session.freeControllers(allocator, match);
    try expect(match.in_match);
    try expectEqual(@as(u8, 1), match.local_players);
    for (match.controllers) |row| try expectEqual(@as(u8, 1), row.player);
}

test "a rumble is the player's own controller's" {
    var fixture = try Fixture.init("top_down_2d");
    defer fixture.deinit();
    const session = fixture.session;
    session.setHaptics(fixture.pads.device());
    try fixture.ops().setInputMap(.{ .action = "", .local_players = 2 });
    try fixture.frame();
    // Nobody named is player 1.
    _ = try fixture.ops().rumble(.{});
    _ = try fixture.ops().rumble(.{ .player = 2 });
    _ = try fixture.ops().rumble(.{ .pad = 2 });
    const calls = fixture.pads.slice();
    try expectEqual(@as(usize, 3), calls.len);
    for (calls, [_]usize{ 0, 1, 1 }) |call, index| try expectEqual(index, call.index);
    const rows = try fixture.ops().events(allocator, .{ .kind = "rumble", .max = 10 });
    defer Session.freeEventRecords(allocator, rows);
    try expect(std.mem.indexOf(u8, rows[1].detail_json, "\"player\":2") != null);
    try std.testing.expectError(error.InvalidField, fixture.ops().rumble(.{ .player = 2, .pad = 1 }));

    // …and a script shakes a player's.
    fixture.pads.clear();
    try fixture.script("function on_start(self) zigame.input.player(2).rumble(0.5) end");
    try fixture.ops().setPlayState(.playing);
    try fixture.frames(2);
    try expectEqual(@as(usize, 0), session.scriptErrors().len);
    try expectEqual(@as(usize, 1), fixture.pads.slice().len);
    try expectEqual(@as(usize, 1), fixture.pads.slice()[0].index);
}

test "either of two people works the menus; in a one-player game player 2's input is not a menu's" {
    var fixture = try Fixture.init("top_down_2d");
    defer fixture.deinit();
    try fixture.ops().setPlayState(.playing);
    try fixture.ops().injectInput(.{ .kind = .action, .name = "ui_down", .phase = .hold, .player = 2 });
    try fixture.ops().step(2);
    try expect(!screen_ops.MenuInput.of(fixture.session).directions()[1]);
    fixture.session.controllers.setPlayers(2);
    try expect(screen_ops.MenuInput.of(fixture.session).directions()[1]);
}

test "a play test plugs controllers in" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const session = fixture.session;
    session.setHaptics(fixture.pads.device());
    try fixture.ops().setInputMap(.{ .action = "", .local_players = 2 });
    try fixture.script(
        \\function on_update(self, dt)
        \\  for _, row in ipairs(zigame.input.controllers()) do
        \\    zigame.vars.set(row.name, row.connected and row.player or 0)
        \\  end
        \\  if zigame.input.player(2).pressed("jump") then zigame.input.player(2).rumble(1) end
        \\end
    );
    try fixture.ops().saveScene("scenes/main.json");
    try session.project.writeFile("tests/pads.lua",
        \\test("pads come and go", function(t)
        \\  t.load("scenes/main.json")
        \\  t.plug_in("A")
        \\  t.plug_in("B")
        \\  t.step(2)
        \\  t.expect(t.var("A") == 1 and t.var("B") == 2, "each its own player")
        \\  t.player(2).press("jump")
        \\  t.unplug(1)
        \\  t.step(2)
        \\  t.expect(t.var("A") == 0, "gone")
        \\  t.plug_in("A")
        \\  t.step(2)
        \\  t.expect(t.var("A") == 1, "and back where it was")
        \\  local rows = t.rumbles()
        \\  t.expect(#rows == 1 and rows[1].player == 2, "player 2's own rumble")
        \\end)
    );
    const result = try fixture.ops().runTests(allocator, .{ .filter = "pads come and go" });
    defer Session.freeTestRunResult(allocator, result);
    for (result.cases) |case| {
        if (case.outcome == .failed) std.debug.print("{s}: {s}\n", .{ case.name, case.message });
    }
    try expectEqual(@as(u32, 1), result.passed);
    // The person's own controllers are theirs again.
    const after = try fixture.ops().controllers(allocator, .{});
    defer Session.freeControllers(allocator, after);
    try expectEqualStrings("Test Pad A", after.controllers[0].name);
}
