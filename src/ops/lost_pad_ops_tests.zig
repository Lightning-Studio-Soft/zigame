//! **A controller that goes in the middle of a game, and people who join and
//! leave as it runs**: what the rules in `runtime/join.zig` reach. No SDL: a
//! `haptics.RecordingDevice` is the host's controllers, a `HostInput` its
//! keyboard, and `frame` what `zigame run` does with them.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const harness = @import("../harness/harness.zig");
const haptics = @import("../runtime/haptics.zig");
const input_map = @import("../runtime/input_map.zig");
const local_players = @import("../runtime/local_players.zig");
const lost_pad_ops = @import("lost_pad_ops.zig");
const engine_screens = @import("engine_screens.zig");
const color_vision = @import("../runtime/color_vision.zig");
const ui = @import("../ui/mod.zig");
const replay_watch = @import("replay_watch.zig");
const rig = @import("action_play_tests.zig");
const writeInput = rig.Game.writeInput;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const vars =
    \\{"Script":{"path":"scripts/people.lua"},"Variables":{"vars":[{"name":"steps"},{"name":"jumps"},{"name":"jumps2"},
    \\ {"name":"joined"},{"name":"left"},{"name":"who"},{"name":"gone"},{"name":"said"}]}}
;

/// Counts the steps the game takes and the jumps of its two players, and
/// writes down who came and who went; "out" is player 2's own way out.
const script =
    \\function on_start(self)
    \\  zigame.on("player_joined", function(event) zigame.vars.add("joined", 1) zigame.vars.set("who", event.value) end)
    \\  zigame.on("player_left", function(event) zigame.vars.add("left", 1) zigame.vars.set("gone", event.value) end)
    \\end
    \\function on_update(self, dt)
    \\  zigame.vars.add("steps", 1)
    \\  if zigame.input.pressed("jump") then zigame.vars.add("jumps", 1) end
    \\  if zigame.input.player(2).pressed("jump") then zigame.vars.add("jumps2", 1) end
    \\  if zigame.input.player(2).pressed("out") then zigame.vars.set("said", zigame.input.leave(2) and 1 or -1) end
    \\end
;

/// People on a couch: a keyboard and up to three controllers, `Pad A` to
/// `Pad C`.
const Couch = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    pads: haptics.RecordingDevice,
    /// What is held on each controller, by its letter.
    held: [3]input_map.HostInput = @splat(.{}),
    keys: input_map.HostInput = .{},
    first: input_map.HostInput = .{},
    others: local_players.OtherPlayers = .{},
    feed: input_map.KeyFeed = .{},
    recorded: local_players.Recorded = .{},

    /// A game whose `input` section is `input`, playing, with `names` plugged
    /// in.
    fn init(input: []const u8, names: []const []const u8) !Couch {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "couch" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "Couch", .{ .git = false });
        defer project.deinit();
        try writeInput(&project, input);
        try project.writeFile("scripts/people.lua", script);
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const ops = session.ops();
        _ = try ops.spawn(.{ .name = "People", .components_json = vars });
        try ops.saveScene("scenes/main.json");
        try ops.setPlayState(.playing);
        var couch = Couch{ .tmp = tmp, .root = root, .session = session, .pads = .{ .names = names } };
        try couch.frames(2);
        return couch;
    }

    fn deinit(self: *Couch) void {
        self.session.setHaptics(null);
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn frame(self: *Couch) !void {
        const session = self.session;
        const device = self.pads.device();
        self.first = self.keys;
        self.others.clear();
        session.controllers.sync(device);
        const players = local_players.Frame{ .controllers = &session.controllers, .first = &self.first, .others = &self.others };
        for (self.pads.names, 0..) |name, index| players.deliver(device.id(index).handle, &self.held[name[name.len - 1] - 'A']);
        players.finish();
        if (session.scriptInput()) |snapshot| self.feed.apply(snapshot, &self.first);
        self.others.apply(session);
        if (session.recorder) |recording| try self.recorded.note(recording, session.frame, &self.first, &self.others, &session.controllers);
        try session.ops().step(1);
    }

    fn frames(self: *Couch, wanted: usize) !void {
        for (0..wanted) |_| try self.frame();
    }

    /// A press and its release on the controller of that letter.
    fn tap(self: *Couch, letter: u8, button: []const u8) !void {
        self.held[letter - 'A'].add(button);
        try self.frame();
        self.held[letter - 'A'].clear();
        try self.frame();
    }

    fn tapKey(self: *Couch, key: []const u8) !void {
        self.keys.add(key);
        try self.frame();
        self.keys.clear();
        try self.frame();
    }

    fn number(self: *const Couch, name: []const u8) f64 {
        return components.variables_mod.getNumber(&self.session.world, name) orelse -1;
    }

    fn isWaiting(self: *const Couch) bool {
        return self.session.screens.isShown(lost_pad_ops.screen_name);
    }

    /// What the widget `name` of the screen says, "" with no screen.
    fn says(self: *const Couch, name: []const u8) []const u8 {
        const instance = self.session.screens.find(lost_pad_ops.screen_name) orelse return "";
        const entity = engine_screens.find(&instance.world, name) orelse return "";
        if (instance.world.getComponent(entity, components.Button)) |button| return button.getLabel();
        return (instance.world.getComponent(entity, components.Text) orelse return "").getText();
    }
};

const pausing = "{ \"lost_controller\": \"pause\" }";

test "a lost controller: the game waits, a press meant for it is no answer, and it goes on when somebody says so" {
    var couch = try Couch.init(pausing, &.{"Pad A"});
    defer couch.deinit();
    try couch.tap('A', "south");
    try expectEqual(@as(f64, 1), couch.number("jumps"));

    couch.pads.names = &.{};
    try couch.frame();
    try expect(couch.isWaiting());
    try expectEqualStrings("Your controller is gone.", couch.says("Lost"));
    try expect(couch.says("Hint").len != 0);
    try expectEqualStrings("Go on", couch.says("GoOn"));
    const steps = couch.number("steps");
    // Enter on the keyboard, in the half second nobody can have read it in.
    try couch.tapKey("Return");
    try expect(couch.isWaiting());
    try couch.frames(40);
    try expectEqual(steps, couch.number("steps"));

    // It is back: the screen says so, and still waits for them to be ready.
    couch.pads.names = &.{"Pad A"};
    try couch.frames(10);
    try expectEqualStrings("Your controller is back.", couch.says("Lost"));
    try expectEqualStrings("", couch.says("Hint"));
    try expectEqual(steps, couch.number("steps"));
    try couch.tap('A', "south");
    try expect(!couch.isWaiting());
    try couch.frames(5);
    try expect(couch.number("steps") > steps);
    // The A that went on is not the game's jump.
    try expectEqual(@as(f64, 1), couch.number("jumps"));

    // Gone again, and they go on with the keyboard: it asks once.
    couch.pads.names = &.{};
    try couch.frames(35);
    try expect(couch.isWaiting());
    try couch.tapKey("Return");
    try couch.frames(35);
    try expect(!couch.isWaiting());
}

test "a lost controller is only one somebody plays with: not one on the table, not after they took the keyboard" {
    var couch = try Couch.init(pausing, &.{ "Pad A", "Pad B" });
    defer couch.deinit();
    // Nobody has touched either.
    couch.pads.names = &.{"Pad A"};
    try couch.frames(2);
    try expect(!couch.isWaiting());
    couch.pads.names = &.{ "Pad A", "Pad B" };
    try couch.frame();
    try couch.tap('B', "south");
    try couch.tap('A', "south");
    // Pad B is asleep on the table; Pad A is in their hands.
    couch.pads.names = &.{"Pad A"};
    try couch.frames(2);
    try expect(!couch.isWaiting());
    try couch.tapKey("Space");
    couch.pads.names = &.{};
    try couch.frames(2);
    try expect(!couch.isWaiting());

    // The one in their hands goes while the other is there: that one plays
    // for them too, and its press goes on.
    couch.pads.names = &.{ "Pad A", "Pad B" };
    try couch.frame();
    try couch.tap('A', "south");
    couch.pads.names = &.{"Pad B"};
    try couch.frames(35);
    try expectEqualStrings("Your controller is gone.", couch.says("Lost"));
    try couch.tap('B', "south");
    try expect(!couch.isWaiting());
    try couch.frames(5);
    try expect(!couch.isWaiting());
}

test "a lost controller among several players: whose it is, and another one takes its place" {
    var couch = try Couch.init("{ \"lost_controller\": \"pause\", \"local_players\": 2 }", &.{ "Pad A", "Pad B" });
    defer couch.deinit();
    try couch.tap('A', "south");
    try couch.tap('B', "south");
    couch.pads.names = &.{"Pad A"};
    try couch.frame();
    try expectEqualStrings("Player 2's controller is gone.", couch.says("Lost"));
    couch.pads.names = &.{};
    try couch.frame();
    try expectEqualStrings("The controllers of players 1, 2 are gone.", couch.says("Lost"));
    couch.pads.names = &.{"Pad B"};
    try couch.frame();
    try expectEqualStrings("Player 1's controller is gone.", couch.says("Lost"));
    couch.pads.names = &.{ "Pad B", "Pad C" };
    try couch.frame();
    try expectEqualStrings("The controllers of players 1, 2 are back.", couch.says("Lost"));
    try expectEqual(@as(u8, 1), couch.session.controllers.rows[2].player);
    try couch.frames(30);
    // Anybody may say so.
    try couch.tap('B', "south");
    try expect(!couch.isWaiting());
    try couch.tap('C', "south");
    try expectEqual(@as(f64, 2), couch.number("jumps"));
}

test "a replay waits for the lost controller on the same frames, with none attached" {
    var couch = try Couch.init("{ \"lost_controller\": \"pause\" }", &.{ "Pad A", "Pad B" });
    defer couch.deinit();
    const session = couch.session;
    try session.ops().setPlayState(.stopped);
    var recording = try harness.Replay.init(allocator, .{ .project = "Couch", .scene = "scenes/main.json", .seed = session.seed, .step = Session.fixed_dt });
    defer recording.deinit();
    try session.ops().setPlayState(.playing);
    session.recorder = &recording;
    defer session.recorder = null;
    try couch.frames(3);
    try couch.tap('A', "south");
    try couch.tap('B', "south");
    // Pad A is not in anybody's hands, Pad B is.
    couch.pads.names = &.{"Pad B"};
    try couch.frames(10);
    try recording.addDigest(session.frame, session.stateDigest());
    couch.pads.names = &.{};
    try couch.frames(45);
    try expect(couch.isWaiting());
    try recording.addDigest(session.frame, session.stateDigest());
    try couch.tapKey("Return");
    try couch.frames(20);
    const steps = couch.number("steps");
    try expect(steps < 45);
    try recording.addDigest(session.frame, session.stateDigest());

    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try expectEqual(@as(usize, 1), std.mem.count(u8, text, "\"in_use\":true"));
    try session.project.writeFile("replays/lost.replay", text);
    session.recorder = null;
    const replayed = try session.ops().replay(allocator, .{ .path = "replays/lost.replay" });
    defer Session.freeReplayResult(allocator, replayed);
    if (replayed.diverged_frame) |at| std.debug.print("the replay diverged at frame {d}\n", .{at});
    try expect(replayed.reproduced());
    // Both are plugged in again when somebody looks at it: the recording has
    // controllers of its own, and these are what they were afterwards.
    const plugged = couch.pads.device();
    couch.pads.names = &.{ "Pad A", "Pad B" };
    session.setHaptics(plugged);
    session.controllers.sync(plugged);
    const before = session.controllers;
    try rig.expectSameSeen(session, "replays/lost.replay", replayed.final_digest);
    try expectEqual(before.count, session.controllers.count);
    for (before.rows[0..before.count], session.controllers.rows[0..before.count]) |*had, *row| {
        try expectEqual(had.id.handle, row.id.handle);
        try expectEqual(had.player, row.player);
        try expect(had.connected == row.connected);
    }
    // One that is plugged in as the recorded game waits for its own does not
    // end that wait.
    couch.pads.names = &.{};
    try replay_watch.start(session, "replays/lost.replay");
    var waited: usize = 0;
    while (session.frame <= session.watching.?.last_frame) {
        if (couch.isWaiting()) {
            couch.pads.names = &.{ "Pad A", "Pad B" };
            waited += 1;
        }
        session.controllers.sync(plugged);
        session.tick(Session.fixed_dt);
    }
    try expect(waited > 30);
    try expectEqual(replayed.final_digest, session.stateDigest());
}

test "a game that does not ask for it never waits, and one with a screen of that name shows its own" {
    var off = try Couch.init("{}", &.{"Pad A"});
    defer off.deinit();
    try off.tap('A', "south");
    off.pads.names = &.{};
    try off.frames(5);
    try expect(!off.isWaiting());

    var couch = try Couch.init(pausing, &.{"Pad A"});
    defer couch.deinit();
    const session = couch.session;
    try session.ops().setPlayState(.stopped);
    try session.project.writeFile("ui/wait.json",
        \\{"zigame_scene":1,"entities":[
        \\ {"id":0,"name":"Mine","parent":null,"components":{"Screen":{"name":"lost_controller","pauses_world":true,"captures_input":true}}},
        \\ {"id":1,"name":"Lost","parent":0,"components":{"Text":{"text":"…"}}}]}
    );
    try session.ops().setString(.{ .key = "lost_controller.yours", .value = "Where did it go?" });
    _ = try session.ops().spawn(.{ .name = "Menus", .components_json = "{\"Screens\":{\"screens\":[{\"name\":\"lost_controller\",\"path\":\"ui/wait.json\"}]}}" });
    try session.ops().setPlayState(.playing);
    try couch.frames(2);
    try couch.tap('A', "south");
    couch.pads.names = &.{};
    try couch.frames(2);
    try expect(couch.isWaiting());
    try expectEqualStrings("Where did it go?", couch.says("Lost"));
    try expectEqualStrings("", couch.says("GoOn"));
}

test "people join and leave as the game runs, and the game hears who" {
    var couch = try Couch.init(
        \\{ "drop_in": true, "local_players": 3, "jump": { "keys": ["Space"], "buttons": ["south"] },
        \\  "out": { "keys": ["X"], "buttons": ["back"] } }
    , &.{ "Pad A", "Pad B" });
    defer couch.deinit();
    const session = couch.session;
    // Nobody but player 1, and no join screen though people are here.
    try expect(!session.controllers.joining);
    try couch.tapKey("Space");
    try expectEqual(@as(f64, 1), couch.number("jumps"));
    try couch.tap('B', "south");
    try expectEqual(@as(f64, 1), couch.number("joined"));
    try expectEqual(@as(f64, 2), couch.number("who"));
    // That press only joined.
    try expectEqual(@as(f64, 0), couch.number("jumps2"));
    try couch.tap('B', "south");
    try expectEqual(@as(f64, 1), couch.number("jumps2"));
    try couch.tap('A', "start");
    try expectEqual(@as(f64, 2), couch.number("joined"));
    try expectEqual(@as(f64, 3), couch.number("who"));

    // Player 2 leaves by the game's own button, and comes back.
    try couch.tap('B', "back");
    try expectEqual(@as(f64, 1), couch.number("said"));
    try couch.frames(2);
    try expectEqual(@as(f64, 1), couch.number("left"));
    try expectEqual(@as(f64, 2), couch.number("gone"));
    try couch.tap('B', "south");
    try expectEqual(@as(f64, 3), couch.number("joined"));

    // A controller that is pulled out takes its player along, and brings them
    // back.
    couch.pads.names = &.{"Pad A"};
    try couch.frames(2);
    try expectEqual(@as(f64, 2), couch.number("left"));
    couch.pads.names = &.{ "Pad A", "Pad B" };
    try couch.frames(2);
    try expectEqual(@as(f64, 4), couch.number("joined"));
    try expectEqual(@as(f64, 2), couch.number("who"));
    // The next run begins with player 1 alone.
    try session.ops().setPlayState(.stopped);
    try expectEqual(@as(u8, 0), session.controllers.rows[0].player);
    try expectEqual(@as(u8, 1), session.controllers.keyboard);
}

test "nobody has left while the game waits for their controller" {
    var couch = try Couch.init("{ \"drop_in\": true, \"lost_controller\": \"pause\", \"local_players\": 2 }", &.{"Pad A"});
    defer couch.deinit();
    try couch.tapKey("Space");
    try couch.tap('A', "south");
    // They touched it since.
    try couch.tap('A', "south");
    try expectEqual(@as(f64, 1), couch.number("joined"));
    couch.pads.names = &.{};
    try couch.frames(40);
    try expectEqualStrings("Player 2's controller is gone.", couch.says("Lost"));
    try expectEqual(@as(f64, 0), couch.number("left"));
    // It comes back, and nothing happened.
    couch.pads.names = &.{"Pad A"};
    try couch.frame();
    try couch.tap('A', "south");
    try couch.frames(3);
    try expect(!couch.isWaiting());
    try expectEqual(@as(f64, 0), couch.number("left"));
    try expectEqual(@as(f64, 1), couch.number("joined"));
    // Player 1 goes on without them: now they have left.
    couch.pads.names = &.{};
    try couch.frames(40);
    try couch.tapKey("Return");
    try couch.frames(3);
    try expectEqual(@as(f64, 1), couch.number("left"));
    try expectEqual(@as(f64, 2), couch.number("gone"));
}

test "a replay of people joining and leaving hears the same, with nothing attached" {
    var couch = try Couch.init(
        \\{ "drop_in": true, "local_players": 2, "jump": { "keys": ["Space"], "buttons": ["south"] },
        \\  "out": { "keys": ["X"], "buttons": ["back"] } }
    , &.{"Pad A"});
    defer couch.deinit();
    const session = couch.session;
    try session.ops().setPlayState(.stopped);
    var recording = try harness.Replay.init(allocator, .{ .project = "Couch", .scene = "scenes/main.json", .seed = session.seed, .step = Session.fixed_dt });
    defer recording.deinit();
    try session.ops().setPlayState(.playing);
    session.recorder = &recording;
    defer session.recorder = null;
    try couch.frames(3);
    // Player 1 on the controller this time, player 2 on the keyboard.
    try couch.tap('A', "south");
    try couch.tapKey("Space");
    try couch.tapKey("Space");
    try couch.frames(3);
    try recording.addDigest(session.frame, session.stateDigest());
    try expectEqual(@as(f64, 1), couch.number("joined"));
    try expectEqual(@as(f64, 1), couch.number("jumps2"));
    try couch.tapKey("X");
    try couch.frames(3);
    try expectEqual(@as(f64, 1), couch.number("left"));
    try recording.addDigest(session.frame, session.stateDigest());

    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try session.project.writeFile("replays/couch.replay", text);
    session.recorder = null;
    couch.pads.names = &.{};
    const replayed = try session.ops().replay(allocator, .{ .path = "replays/couch.replay" });
    defer Session.freeReplayResult(allocator, replayed);
    if (replayed.diverged_frame) |at| std.debug.print("the replay diverged at frame {d}\n", .{at});
    try expect(replayed.reproduced());
    try rig.expectSameSeen(session, "replays/couch.replay", replayed.final_digest);
}

test "the screen of a lost controller can be measured and looked at without losing one" {
    var couch = try Couch.init("{}", &.{});
    defer couch.deinit();
    const ops = couch.session.ops();
    const layout = try ops.screenLayout(allocator, .{ .screen = lost_pad_ops.screen_name, .width = 1280, .height = 720 });
    defer @import("screen_ops.zig").freeScreenLayout(allocator, layout);
    try expectEqual(@as(usize, 0), layout.findings.len);
    try ops.showScreen(.{ .name = lost_pad_ops.screen_name });
    try couch.frame();
    try expectEqualStrings("Your controller is gone.", couch.says("Lost"));
    try couch.tapKey("Return");
    try expect(!couch.isWaiting());
}

/// How wide a letter of the widest of our fonts is, in its own size.
const widest_letter: f32 = 0.6;

test "the words of a lost controller are whole and readable at every window, in every theme" {
    var couch = try Couch.init("{}", &.{});
    defer couch.deinit();
    const session = couch.session;
    try session.ops().showScreen(.{ .name = lost_pad_ops.screen_name });
    const instance = session.screens.find(lost_pad_ops.screen_name).?;
    var nodes: std.ArrayList(ui.layout.Node) = .empty;
    defer nodes.deinit(allocator);
    for (ui.theme.presets) |preset| {
        session.theme = try ui.theme.fromJson(preset.json);
        for ([_][2]u32{ .{ 1920, 1080 }, .{ 800, 600 }, .{ 720, 1280 }, .{ 1080, 2400 } }) |window| {
            nodes.clearRetainingCapacity();
            try session.layoutScreen(instance, window[0], window[1], &nodes);
            const panel = for (nodes.items) |*node| {
                if (std.mem.eql(u8, node.name, "Backdrop")) break node;
            } else return error.NoPanel;
            var read: usize = 0;
            for (nodes.items) |*node| {
                if (node.kind == .screen) continue;
                const rect = node.rect;
                errdefer std.debug.print("{s} at {d}x{d} in {s}: {d:.0} x {d:.0}\n", .{ node.name, window[0], window[1], preset.name, rect.w, rect.h });
                try expect(rect.x >= 0 and rect.y >= 0 and rect.right() <= @as(f32, @floatFromInt(window[0])) and rect.bottom() <= @as(f32, @floatFromInt(window[1])));
                try expect(rect.y >= panel.rect.y and rect.bottom() <= panel.rect.bottom());
                if (node.kind != .text) continue;
                read += 1;
                const wide = @as(f32, @floatFromInt(node.text.len)) * widest_letter * node.text_size;
                try expect(@ceil(wide / node.content.w) * node.text_size * 1.2 <= node.content.h);
                try expect(node.wrap or wide <= node.content.w);
                try expect(color_vision.contrast(bytesOf(node.text_color), bytesOf(panel.color)) >= 4.5);
                try expectEqual(@as(f32, 1), panel.color[3]);
            }
            try expectEqual(@as(usize, 3), read);
        }
    }
}

/// A colour a painter draws, as a picture's bytes.
fn bytesOf(color: ui.layout.Color) [3]u8 {
    var out: [3]u8 = undefined;
    for (&out, 0..) |*byte, channel| byte.* = @intFromFloat(@round(std.math.clamp(color[channel], 0, 1) * 255));
    return out;
}
