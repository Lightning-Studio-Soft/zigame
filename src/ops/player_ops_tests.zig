//! Tests of the players' own controls and options in a running session
//! (`player_ops.zig`): whose settings count, that a changed key plays the
//! game, and that nothing past the map can tell.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const harness = @import("../harness/harness.zig");
const player_ops = @import("player_ops.zig");
const settings_page_ops = @import("settings_page_ops.zig");
const rig = @import("action_play_tests.zig");

const Session = ops_mod.Session;
const Game = rig.Game;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const input =
    \\{ "jump": { "keys": ["Space"], "buttons": ["south"] }, "horn": { "keys": ["H"], "buttons": ["west"] },
    \\  "Horizontal": { "kind": "axis", "keys": ["D"], "negative_keys": ["A"], "axes": ["leftx"], "label": "Left / Right" } }
;

/// The game as a person plays it, from Stop: their own settings count.
fn playAsPerson(game: *Game) !void {
    game.session.local_people = true;
    try game.session.ops().setPlayState(.stopped);
    try game.session.ops().setPlayState(.playing);
    try game.session.ops().step(1);
}

fn change(session: *Session, request: api.PlayerSettingsRequest) !void {
    const settings = try session.ops().playerSettings(allocator, request);
    settings.deinit();
}

/// What the player's file says; "" when there is none.
fn fileText(session: *Session, buffer: []u8) []const u8 {
    var dir = std.Io.Dir.cwd().openDir(std.testing.io, session.project.root, .{}) catch return "";
    defer dir.close(std.testing.io);
    return dir.readFile(std.testing.io, "saves/player settings.json", buffer) catch "";
}

test "player_ops: a person's own key plays the game, and is there again the next time" {
    var game = try Game.init(input);
    defer game.deinit();
    try playAsPerson(&game);
    try change(game.session, .{ .control = "Jump", .input = "K" });
    try game.press("Space", 3);
    try expectEqual(@as(f64, 0), game.count("pressed_jump"));
    try game.press("K", 3);
    try expectEqual(@as(f64, 1), game.count("pressed_jump"));
    // Pressing the ACTION by its name presses what is behind it now.
    try game.session.ops().injectInput(.{ .kind = .action, .name = "jump", .frames = 2 });
    try game.session.ops().step(3);
    try expectEqual(@as(f64, 2), game.count("pressed_jump"));
    var buffer: [4096]u8 = undefined;
    try expect(std.mem.indexOf(u8, fileText(game.session, &buffer), "\"K\"") != null);

    const again = try Session.open(allocator, std.testing.io, game.root);
    defer again.deinit();
    const settings = try again.ops().playerSettings(allocator, .{});
    defer settings.deinit();
    try expect(std.mem.endsWith(u8, settings.kept, "player settings.json"));
    for (settings.controls) |row| {
        if (!std.mem.eql(u8, row.name, "Jump")) continue;
        try expectEqualStrings("K", row.keyboard[0]);
        try expect(row.changed);
    }

    // Back to the game as it is: at once, and in the file.
    try change(game.session, .{ .reset = .all });
    try game.press("Space", 3);
    try expectEqual(@as(f64, 3), game.count("pressed_jump"));
    try expect(std.mem.indexOf(u8, fileText(game.session, &buffer), "\"K\"") == null);
}

test "player_ops: a run nobody plays has settings of its own, and never the person's" {
    var game = try Game.init(input);
    defer game.deinit();
    try playAsPerson(&game);
    try change(game.session, .{ .control = "Jump", .input = "K" });
    var buffer: [4096]u8 = undefined;
    var after: [4096]u8 = undefined;
    const kept = fileText(game.session, &buffer);
    // The agent presses Play: the project's own keys, whatever the person has.
    game.session.local_people = false;
    try game.session.ops().setPlayState(.stopped);
    try game.session.ops().setPlayState(.playing);
    try game.session.ops().step(1);
    try game.press("Space", 3);
    try expectEqual(@as(f64, 1), game.count("pressed_jump"));
    const settings = try game.session.ops().playerSettings(allocator, .{ .control = "jump", .input = "J" });
    defer settings.deinit();
    try expectEqualStrings("", settings.kept);
    try game.press("J", 3);
    try expectEqual(@as(f64, 2), game.count("pressed_jump"));
    try expectEqualStrings(kept, fileText(game.session, &after));
    // Forgotten at the next Play.
    try game.session.ops().setPlayState(.stopped);
    try game.session.ops().setPlayState(.playing);
    try game.session.ops().step(1);
    try game.press("J", 3);
    try expectEqual(@as(f64, 0), game.count("pressed_jump"));
}

test "player_ops: two people at one machine have their own keys and one picture" {
    var game = try Game.init(input);
    defer game.deinit();
    const session = game.session;
    try playAsPerson(&game);
    session.controllers.setPlayers(2);
    try change(session, .{ .player = 2, .control = "Jump", .input = "west", .way = .swap });
    try change(session, .{ .player = 2, .option = "text.size", .value = "1.5" });
    try change(session, .{ .player = 2, .option = "look.invert_y", .value = "on" });
    try session.ops().step(1);
    try expect(player_ops.mapOf(session, 1) == &session.input_map);
    try expect(player_ops.mapOf(session, 2) != &session.input_map);
    try session.ops().injectInput(.{ .kind = .gamepad_button, .name = "west", .phase = .hold, .player = 2 });
    try session.ops().injectInput(.{ .kind = .gamepad_button, .name = "west", .phase = .hold, .player = 1 });
    try session.ops().step(2);
    try expect(session.playerInput(2).?.actionDown("jump") and !session.playerInput(2).?.actionDown("horn"));
    try expect(session.playerInput(1).?.actionDown("horn") and !session.playerInput(1).?.actionDown("jump"));
    // The picture is one for both; looking is each their own.
    try expectEqual(@as(f32, 1.5), player_ops.machine(session).get(.text_size));
    try expectEqual(@as(f32, 0), player_ops.optionOf(session, 1, .look_invert_y));
    try expectEqual(@as(f32, 1), player_ops.optionOf(session, 2, .look_invert_y));
}

test "player_ops: a changed map sends the same frame to a match" {
    var game = try Game.init(input);
    defer game.deinit();
    const session = game.session;
    try playAsPerson(&game);
    // Space is Jump's and the menus' Accept, which stays where it is: the two
    // bits of the game's own buttons are what is compared.
    const game_buttons: u64 = 0b11;
    try session.ops().injectInput(.{ .kind = .key, .name = "Space", .frames = 1 });
    try session.ops().injectInput(.{ .kind = .key, .name = "A", .frames = 1 });
    const own = session.captureInputFrame(1);
    try expect(own.buttons & game_buttons == 0b01 and own.axes[0] < 0);
    try session.ops().step(2);
    try change(session, .{ .control = "Jump", .input = "K" });
    try change(session, .{ .control = "Left", .input = "Q" });
    try session.ops().step(1);
    try session.ops().injectInput(.{ .kind = .key, .name = "K", .frames = 1 });
    try session.ops().injectInput(.{ .kind = .key, .name = "Q", .frames = 1 });
    const changed = session.captureInputFrame(1);
    try expectEqual(own.buttons & game_buttons, changed.buttons & game_buttons);
    try expectEqual(own.axes, changed.axes);
}

test "player_ops: a recording made with one player's keys plays the same with none of them" {
    var game = try Game.init(input);
    defer game.deinit();
    const session = game.session;
    const ops = session.ops();
    session.local_people = true;
    try ops.setPlayState(.stopped);
    try change(session, .{ .control = "Jump", .input = "K" });
    try change(session, .{ .control = "Left", .input = "Q" });
    try change(session, .{ .control = "Jump", .once = true });
    try ops.setPlayState(.playing);
    var recording = try harness.Replay.init(allocator, .{ .project = "Buttons", .scene = "scenes/main.json", .seed = session.seed, .actions = true });
    defer recording.deinit();
    session.recorder = &recording;
    var keys: rig.HostKeys = .{ .session = session };
    for (0..60) |frame| {
        keys.held.clear();
        if (frame >= 5 and frame < 9) keys.held.add("K");
        if (frame >= 12 and frame < 40) keys.held.add("Q");
        if (frame >= 30 and frame < 33) keys.held.add("K");
        try keys.feed(&recording);
        try recording.addDigest(session.frame, session.stateDigest());
        try ops.step(1);
    }
    try recording.addDigest(session.frame, session.stateDigest());
    session.recorder = null;
    // Pressed once: down from the first press to the second.
    try expect(game.count("held_jump") > 20);
    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try session.project.writeFile("replays/mine.replay", text);
    try change(session, .{ .reset = .all });
    const again = try ops.replay(allocator, .{ .path = "replays/mine.replay" });
    defer Session.freeReplayResult(allocator, again);
    try expectEqual(@as(?u64, null), again.diverged_frame);
    try rig.expectSameSeen(session, "replays/mine.replay", again.final_digest);
}

test "player_ops: a replay is told the options its player had, whatever they are now" {
    var game = try Game.init(input);
    defer game.deinit();
    const session = game.session;
    const ops = session.ops();
    session.local_people = true;
    try ops.setPlayState(.stopped);
    // A script that moves only in a game whose text was made larger.
    try session.project.writeFile("scripts/count.lua",
        \\function on_update(self, dt)
        \\  zigame.vars.set("move", zigame.player.option("text.size") * 10 + (zigame.player.option("subtitles") and 1 or 0))
        \\end
    );
    try change(session, .{ .option = "text.size", .value = "1.5" });
    try change(session, .{ .option = "subtitles", .value = "off" });
    try ops.setPlayState(.playing);
    var recording = try harness.Replay.init(allocator, .{ .project = "Buttons", .scene = "scenes/main.json", .seed = session.seed, .actions = true });
    defer recording.deinit();
    session.recorder = &recording;
    for (0..4) |_| {
        try recording.addDigest(session.frame, session.stateDigest());
        try ops.step(1);
    }
    try recording.addDigest(session.frame, session.stateDigest());
    session.recorder = null;
    try expectEqual(@as(f64, 15), game.count("move"));
    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "\"player_settings\":{\"zigame_player_settings\":1,") != null);
    try session.project.writeFile("replays/mine.replay", text);
    try change(session, .{ .reset = .all });
    const again = try ops.replay(allocator, .{ .path = "replays/mine.replay" });
    defer Session.freeReplayResult(allocator, again);
    try expectEqual(@as(?u64, null), again.diverged_frame);
    // Whoever looks at it sees that game, and has their own options after it.
    try change(session, .{ .option = "text.size", .value = "1.2" });
    try rig.expectSameSeen(session, "replays/mine.replay", again.final_digest);
    try expectEqual(@as(f32, 1.2), player_ops.machine(session).get(.text_size));
    // The file reads back whole, and one whose player changed nothing says so by silence.
    var back = try harness.replay.parse(allocator, text);
    defer back.deinit();
    try expect(back.header.player_settings.len > 0);
    var plain = try harness.Replay.init(allocator, .{ .project = "Buttons", .actions = true });
    defer plain.deinit();
    const nothing = try plain.toOwnedText(allocator);
    defer allocator.free(nothing);
    try expect(std.mem.indexOf(u8, nothing, "player_settings") == null);
}

/// What a line of Lua answers, as JSON.
fn lua(game: *Game, source: []const u8, buffer: []u8) ![]const u8 {
    var result = try game.session.ops().runLua(allocator, .{ .source = source, .running_only = true });
    defer result.deinit();
    const said = if (result.err.len != 0) result.err else result.value_json;
    @memcpy(buffer[0..said.len], said);
    return buffer[0..said.len];
}

test "player_ops: a script reads and changes a player's controls and options in the tool's own words" {
    var game = try Game.init(input);
    defer game.deinit();
    try playAsPerson(&game);
    var buffer: [2048]u8 = undefined;
    try expectEqualStrings("[1,true,\"off\"]", try lua(&game, "return zigame.player.option('text.size'), zigame.player.option('subtitles'), zigame.player.option('colors')", &buffer));
    try expectEqualStrings("[1.5,false,\"deutan\"]", try lua(&game, "return zigame.player.option('text.size', 1.5), zigame.player.option('subtitles', false), zigame.player.option('colors', 'deutan')", &buffer));
    try expectEqual(@as(f32, 1.5), player_ops.machine(game.session).get(.text_size));
    // Player 2 looks the other way up, and player 1 does not.
    try expectEqualStrings("[true,false]", try lua(&game, "zigame.player.option('look.invert_y', true, 2); return zigame.player.options(2)['look.invert_y'], zigame.player.options()['look.invert_y']", &buffer));
    try expectEqualStrings("[\"Jump\",\"Space\",false]", try lua(&game, "local row = zigame.player.controls()[1]; return row.name, row.keyboard[1], row.changed", &buffer));
    // Somebody's key: nothing, and whose it is.
    const refused = try lua(&game, "return zigame.player.controls{ control = 'Jump', input = 'H' }", &buffer);
    try expect(std.mem.indexOf(u8, refused, "\\\"Horn\\\"'s already") != null);
    try expectEqualStrings("[\"H\",\"Space\"]", try lua(&game, "local rows = zigame.player.controls{ control = 'Jump', input = 'H', way = 'swap' }; return rows[1].keyboard[1], rows[2].keyboard[1]", &buffer));
    try game.press("H", 3);
    try expectEqual(@as(f64, 1), game.count("pressed_jump"));
    try expectEqualStrings("\"Space\"", try lua(&game, "zigame.player.reset('controls'); return zigame.player.controls()[1].keyboard[1]", &buffer));
    try expectEqualStrings("[1.5,1]", try lua(&game, "local before = zigame.player.option('text.size'); zigame.player.reset(); return before, zigame.player.option('text.size')", &buffer));
    // What cannot be is an error that says what can.
    for ([_][2][]const u8{
        .{ "return zigame.player.option('text.colour')", "docs/CONTROLS.md" },
        .{ "return zigame.player.option('colors', 'sepia')", "protan" },
        .{ "return zigame.player.option('text.size', 'large')", "a number from 1 to 2" },
        .{ "return zigame.player.option('text.size', nil, 9)", "a player is 1 to 8" },
        .{ "return zigame.player.controls{ input = 'K' }", "which control" },
        .{ "return zigame.player.controls{ control = 'Jump', input = 'K', way = 'push' }", "swap" },
        .{ "return zigame.player.reset('keys')", "options" },
    }) |case| {
        const said = try lua(&game, case[0], &buffer);
        if (std.mem.indexOf(u8, said, case[1]) != null) continue;
        std.debug.print("{s} said {s}\n", .{ case[0], said });
        return error.NotSaid;
    }
}

/// The key a prompt shows for `action` in player 1's own map.
fn keyOf(session: *Session, action: []const u8) []const u8 {
    for (player_ops.mapOf(session, 1).find(action).?.slice()) |*binding| if (binding.source == .key) return binding.getName();
    return "";
}

test "player_ops: a page the game draws itself waits for a key with one call a frame, and no menu hears it" {
    var game = try Game.init(input);
    defer game.deinit();
    const session = game.session;
    session.local_people = true;
    try session.ops().setPlayState(.stopped);
    // The horn asks; what is pressed next is the jump's.
    try session.project.writeFile("scripts/count.lua",
        \\local asking = false
        \\function on_update(self, dt)
        \\  if asking then
        \\    local heard = zigame.player.listen("keyboard")
        \\    assert(zigame.player.listen("keyboard") == heard)
        \\    if heard then zigame.player.controls{ control = "Jump", input = heard } end
        \\    if heard == false then zigame.vars.add("pressed_close", 1) end
        \\    asking = heard == nil
        \\  elseif zigame.input.pressed("horn") then
        \\    asking = true
        \\  end
        \\  if zigame.input.pressed("jump") then zigame.vars.add("pressed_jump", 1) end
        \\end
    );
    try session.ops().setPlayState(.playing);
    try session.ops().step(1);
    try expect(!settings_page_ops.isListening(session));
    try game.press("H", 4);
    try expect(settings_page_ops.isListening(session));
    try expectEqualStrings("Space", keyOf(session, "jump"));
    try game.press("K", 3);
    try expectEqualStrings("K", keyOf(session, "jump"));
    try expect(!settings_page_ops.isListening(session));
    try expectEqual(@as(f64, 0), game.count("pressed_jump"));
    try game.press("K", 3);
    try expectEqual(@as(f64, 1), game.count("pressed_jump"));
    // Esc is the way out of it, and nobody's key.
    try game.press("H", 4);
    try game.press("Escape", 3);
    try expectEqual(@as(f64, 1), game.count("pressed_close"));
    try expect(!settings_page_ops.isListening(session));
    try expectEqualStrings("K", keyOf(session, "jump"));
}

test "player_ops: an input somebody has is refused with whose it is, and settled by a word" {
    var game = try Game.init(input);
    defer game.deinit();
    const session = game.session;
    try playAsPerson(&game);
    const ops = session.ops();
    for ([_]struct { api.PlayerSettingsRequest, []const u8 }{
        .{ .{ .control = "Jump", .input = "H" }, "H is \"Horn\"'s already" },
        .{ .{ .control = "Jump", .input = "Left GUI" }, "the system keeps that key" },
        .{ .{ .control = "Left", .input = "-lefty" }, "half a stick" },
        .{ .{ .control = "Jump", .input = "", .slot = 1 }, "which device" },
        .{ .{ .control = "Jump", .input = "J", .slot = 3 }, "slot is 1 or 2" },
        .{ .{ .control = "Jump", .input = "perhaps", .device = .pad }, "no button of a controller" },
        .{ .{ .control = "ui_accept", .input = "J" }, "not the player's to change" },
        .{ .{ .control = "Fly", .input = "J" }, "no control called \"Fly\"" },
        .{ .{ .option = "text.size", .value = "9" }, "a number from 1 to 2" },
        .{ .{ .option = "text.colour", .value = "1" }, "no option called" },
        .{ .{ .player = 9 }, "player is 1 to 8" },
        // Half of a request is not made either.
        .{ .{ .option = "text.size", .value = "2", .control = "Jump", .input = "H" }, "H is \"Horn\"'s already" },
    }) |case| {
        const answer = try ops.playerSettings(allocator, case[0]);
        defer answer.deinit();
        if (std.mem.indexOf(u8, answer.refused, case[1]) == null) {
            std.debug.print("wanted \"{s}\", got \"{s}\"\n", .{ case[1], answer.refused });
            return error.NotRefused;
        }
        for (answer.controls) |row| try expect(!row.changed);
        for (answer.options) |option| try expect(!option.changed);
    }
    try change(session, .{ .control = "Jump", .input = "H", .way = .swap });
    const settings = try ops.playerSettings(allocator, .{});
    defer settings.deinit();
    try expectEqual(@as(usize, 4), settings.controls.len);
    try expectEqualStrings("H", settings.controls[0].keyboard[0]);
    try expectEqualStrings("Space", settings.controls[1].keyboard[0]);
    try expectEqualStrings("-Horizontal", settings.controls[2].actions[0]);
    for (settings.controls) |row| try expectEqualStrings("", row.clash);
}

test "player_ops: a file that does not read costs the player their changes and nothing else" {
    var game = try Game.init(input);
    defer game.deinit();
    try game.session.ops().setPlayState(.stopped);
    game.session.local_people = true;
    try game.session.project.writeFile("saves/player settings.json", "{ not json");
    try game.session.ops().setPlayState(.playing);
    try game.session.ops().step(1);
    try game.press("Space", 3);
    try expectEqual(@as(f64, 1), game.count("pressed_jump"));
}

/// The file, spelled in one way whatever its lines and spaces.
fn expectFile(session: *Session, wanted: []const u8) !void {
    var buffer: [8192]u8 = undefined;
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, fileText(session, &buffer), .{});
    defer parsed.deinit();
    const short = try std.json.Stringify.valueAlloc(allocator, parsed.value, .{});
    defer allocator.free(short);
    try expectEqualStrings(wanted, short);
}

test "player_ops: what a later version wrote in the file is there after a change and after a reset" {
    var game = try Game.init(input);
    defer game.deinit();
    const session = game.session;
    try session.ops().setPlayState(.stopped);
    try session.project.writeFile("saves/player settings.json",
        \\{ "zigame_player_settings": 99, "cloud": { "id": 7 }, "players": [
        \\  { "avatar": "fox",
        \\    "controls": { "glide": { "hum": true }, "horn": { "pad": ["paddle9"] },
        \\                  "jump": { "keyboard": ["K"], "pad": ["south", "paddle9"], "paddles": ["left"] } },
        \\    "options": { "colors": "sunset", "text.size": 1.5, "wind.sound": 0.25 } } ] }
    );
    try playAsPerson(&game);
    // A button nobody here knows is no button cleared.
    const now = try session.ops().playerSettings(allocator, .{ .option = "look.mouse", .value = "2" });
    defer now.deinit();
    for (now.controls) |row| if (std.mem.eql(u8, row.name, "Horn")) {
        try expectEqual(@as(usize, 1), row.pad.len);
        try expectEqualStrings("west", row.pad[0]);
    };
    try expectFile(session,
        \\{"zigame_player_settings":99,"players":[{"controls":{"jump":{"keyboard":["K"],"pad":["south","paddle9"],"paddles":["left"]},"glide":{"hum":true},"horn":{"pad":["paddle9"]}},"options":{"look.mouse":2,"text.size":1.5,"colors":"sunset","wind.sound":0.25},"avatar":"fox"}],"cloud":{"id":7}}
    );
    // What the player changes is theirs, whatever stood there.
    try change(session, .{ .control = "Jump", .device = .pad, .input = "east" });
    try change(session, .{ .option = "colors", .value = "deutan" });
    try expectFile(session,
        \\{"zigame_player_settings":99,"players":[{"controls":{"jump":{"keyboard":["K"],"pad":["east"],"paddles":["left"]},"glide":{"hum":true},"horn":{"pad":["paddle9"]}},"options":{"look.mouse":2,"text.size":1.5,"colors":"deutan","wind.sound":0.25},"avatar":"fox"}],"cloud":{"id":7}}
    );
    // What only the later version knows of Jump is not ours to put back.
    try change(session, .{ .reset = .all });
    try expectFile(session,
        \\{"zigame_player_settings":99,"players":[{"controls":{"jump":{"paddles":["left"]},"glide":{"hum":true},"horn":{"pad":["paddle9"]}},"options":{"wind.sound":0.25},"avatar":"fox"}],"cloud":{"id":7}}
    );
}

test "player_ops: two games that run at once keep each other's changes, and nobody reads half a file" {
    var game = try Game.init(input);
    defer game.deinit();
    const session = game.session;
    try playAsPerson(&game);
    const other = try Session.open(allocator, std.testing.io, game.root);
    defer other.deinit();
    // Both have read the file, which is not there yet.
    try change(session, .{});
    try change(other, .{});
    try change(other, .{ .option = "text.size", .value = "1.5" });
    try change(other, .{ .player = 2, .control = "Horn", .input = "J" });
    var folder = try std.Io.Dir.cwd().openDir(std.testing.io, session.project.root, .{});
    defer folder.close(std.testing.io);
    const early = try folder.openFile(std.testing.io, "saves/player settings.json", .{});
    var early_open = true;
    defer if (early_open) early.close(std.testing.io);

    try change(session, .{ .control = "Jump", .input = "K" });
    try expectFile(session,
        \\{"zigame_player_settings":1,"players":[{"controls":{"jump":{"keyboard":["K"]}},"options":{"text.size":1.5}},{"controls":{"horn":{"keyboard":["J"]}}}]}
    );
    // The other's changes are here from then on, and the one here is there
    // after its next.
    try expectEqual(@as(f32, 1.5), player_ops.optionOf(session, 1, .text_size));
    try change(other, .{ .option = "text.size", .value = "1" });
    try expectFile(session,
        \\{"zigame_player_settings":1,"players":[{"controls":{"jump":{"keyboard":["K"]}}},{"controls":{"horn":{"keyboard":["J"]}}}]}
    );

    // Whoever had it open still reads the whole of what it was.
    if (@import("builtin").os.tag != .windows) {
        var buffer: [4096]u8 = undefined;
        var reader = early.reader(std.testing.io, &.{});
        const length = try reader.interface.readSliceShort(&buffer);
        try expect(std.mem.indexOf(u8, buffer[0..length], "\"text.size\": 1.5") != null);
        try expect(std.mem.indexOf(u8, buffer[0..length], "\"K\"") == null);
    }
    early.close(std.testing.io);
    early_open = false;
    var saves = try folder.openDir(std.testing.io, "saves", .{ .iterate = true });
    defer saves.close(std.testing.io);
    var names = saves.iterate();
    while (try names.next(std.testing.io)) |entry| try expectEqualStrings("player settings.json", entry.name);
}

test "player_ops: a game shakes and flashes as much as its player wants, and is the same game" {
    var game = try Game.init(input);
    defer game.deinit();
    try playAsPerson(&game);
    const session = game.session;
    const Viewer = @TypeOf(session.world.viewer);
    try expectEqual(Viewer{}, session.world.viewer);
    try change(session, .{ .option = "shake", .value = "0" });
    try change(session, .{ .option = "flash", .value = "0.5" });
    try expectEqual(Viewer{ .shake = 0, .flash = 0.5 }, session.world.viewer);
    try session.ops().step(1);
    const calm = session.stateDigest();
    try expectEqual(Viewer{ .shake = 0, .flash = 0.5 }, session.world.viewer);

    // Stopped, the scene is its maker's again; played again, the player's.
    try session.ops().setPlayState(.stopped);
    try expectEqual(Viewer{}, session.world.viewer);
    try session.ops().setPlayState(.playing);
    try session.ops().step(1);
    try expectEqual(Viewer{ .shake = 0, .flash = 0.5 }, session.world.viewer);
    // Nothing the game is made of can tell.
    try change(session, .{ .reset = .options });
    try session.ops().setPlayState(.stopped);
    try session.ops().setPlayState(.playing);
    try session.ops().step(2);
    try expectEqual(calm, session.stateDigest());
}
