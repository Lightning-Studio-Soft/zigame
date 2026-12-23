//! What a running game sends to its players' controllers
//! (docs/PROJECT_FORMAT.md -> "Rumble"), against a device that remembers.
const std = @import("std");
const api = @import("api.zig");
const action_play_tests = @import("action_play_tests.zig");
const haptics = @import("../runtime/haptics.zig");
const pad_light = @import("../runtime/pad_light.zig");
const trigger_feel = @import("../runtime/trigger_feel.zig");
const pad_ops = @import("pad_ops.zig");
const player_ops = @import("player_ops.zig");
const rumble_patterns = @import("../runtime/rumble_patterns.zig");
const ops_mod = @import("ops.zig");

const Game = action_play_tests.Game;
const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const input =
    \\{ "rumbles": [ { "name": "cannon", "beats": [[1, 0.5, 0.1], [0, 0, 0.05], [0.5, 0, 0.1, 0, 1]] } ],
    \\  "jump": { "keys": ["Space"] } }
;

/// The last row of the trace about a rumble.
fn lastRow(session: *Session) !haptics.Detail {
    const rows = try session.ops().events(allocator, .{ .kind = "rumble", .max = 100 });
    defer Session.freeEventRecords(allocator, rows);
    try expect(rows.len > 0);
    return haptics.parseDetail(rows[rows.len - 1].detail_json) orelse error.BadDetail;
}

fn rowCount(session: *Session) !usize {
    const rows = try session.ops().events(allocator, .{ .kind = "rumble", .max = 100 });
    defer Session.freeEventRecords(allocator, rows);
    return rows.len;
}

test "a pattern is one row of the trace, and its beats reach the controller one after another" {
    var game = try Game.init(input);
    defer game.deinit();
    const session = game.session;
    var pads = haptics.RecordingDevice{ .names = &.{"Pad"} };
    session.setHaptics(pads.device());
    defer session.setHaptics(null);
    const answer = try session.ops().rumble(.{ .pattern = "cannon", .strength = 0.5 });
    try expectEqual(@as(u8, 1), answer.delivered);
    const row = try lastRow(session);
    try expectEqualStrings("cannon", row.pattern.slice());
    try expectEqual(@as(f32, 0.5), row.strength);
    try expectEqual([3]f32{ 0.5, 0.25, 0.25 }, .{ row.low, row.high, row.seconds });
    try session.ops().step(30);
    try expectEqual(@as(usize, 1), try rowCount(session));
    // Half of a full motor, a little longer than the beat so no gap is felt;
    // the pause; then the last beat with the right trigger, for its own time.
    try expectEqual(@as(usize, 3), pads.call_count);
    try expectEqual(haptics.Motors{ .low = 32768, .high = 16384, .duration_ms = 130 }, pads.calls[0].motors);
    try expectEqual(haptics.Motors{}, pads.calls[1].motors);
    try expectEqual(haptics.Motors{ .low = 16384, .duration_ms = 100, .right = 32768 }, pads.calls[2].motors);

    // A new rumble ends the one that is running, and so does a stop.
    pads.call_count = 0;
    _ = try session.ops().rumble(.{ .pattern = "cannon" });
    _ = try session.ops().rumble(.{ .low = 0, .high = 0 });
    try session.ops().step(30);
    try expectEqual(@as(usize, 2), pads.call_count);
    // Stop leaves nothing to come either.
    _ = try session.ops().rumble(.{ .pattern = "cannon" });
    try session.ops().setPlayState(.stopped);
    pads.call_count = 0;
    try session.ops().setPlayState(.playing);
    try session.ops().step(30);
    try expectEqual(@as(usize, 0), pads.call_count);
}

test "a pattern nobody has is refused by every door, with the ones there are" {
    var game = try Game.init(input);
    defer game.deinit();
    const session = game.session;
    try std.testing.expectError(error.InvalidField, session.ops().rumble(.{ .pattern = "canon" }));
    try std.testing.expectError(error.InvalidField, session.ops().rumble(.{ .pattern = "hit", .strength = 2 }));
    try expectEqual(@as(usize, 0), try rowCount(session));
    // What the log is told of it (a test has no log of its own to read).
    var said: [pad_ops.max_said]u8 = undefined;
    try expect(std.mem.startsWith(u8, pad_ops.patternOf(session, "canon", &said).wrong, "no rumble pattern called \"canon\": there are cannon, tap, bump, hit"));
    try expectEqualStrings("cannon", pad_ops.patternOf(session, "cannon", &said).name.slice());
    var result = try session.ops().runLua(allocator, .{ .source = "zigame.input.rumble('canon')", .running_only = true });
    defer result.deinit();
    errdefer std.debug.print("the script was told: {s}\n", .{result.err});
    try expect(std.mem.indexOf(u8, result.err, "zigame.input.rumble: no rumble pattern called \"canon\": there are cannon") != null);
}

test "a script names a pattern, its strength and whose controller, or says all of it in a table" {
    var game = try Game.init(input);
    defer game.deinit();
    const session = game.session;
    for ([_]struct { []const u8, haptics.Detail }{
        .{ "rumble('hit')", .{ .low = 0.8, .high = 0.7, .seconds = 0.19, .pattern = haptics.patternNamed("hit").? } },
        .{ "rumble('hit', 0.5)", .{ .low = 0.4, .high = 0.35, .seconds = 0.19, .strength = 0.5, .pattern = haptics.patternNamed("hit").? } },
        .{ "rumble('tap', 1, 2)", .{ .low = 0, .high = 0.35, .seconds = 0.04, .pad = 2, .pattern = haptics.patternNamed("tap").? } },
        .{ "player(2).rumble('tap')", .{ .low = 0, .high = 0.35, .seconds = 0.04, .player = 2, .pattern = haptics.patternNamed("tap").? } },
        .{ "player(2).rumble{ low = 1 }", .{ .low = 1, .high = 1, .seconds = 0.25, .player = 2 } },
        .{ "player(2).rumble(1, 0.5)", .{ .low = 1, .high = 0.5, .seconds = 0.25, .player = 2 } },
        .{ "rumble{ pattern = 'tap', strength = 1, pad = 3 }", .{ .low = 0, .high = 0.35, .seconds = 0.04, .pad = 3, .pattern = haptics.patternNamed("tap").? } },
        .{ "rumble{ low = 1, high = 0.25, seconds = 0.5 }", .{ .low = 1, .high = 0.25, .seconds = 0.5 } },
        .{ "rumble{ right = 1, seconds = 0.1 }", .{ .low = 0, .high = 0, .seconds = 0.1, .right = 1 } },
        .{ "rumble(0.75, 0.5, 0.25, 2)", .{ .low = 0.75, .high = 0.5, .seconds = 0.25, .pad = 2 } },
        .{ "rumble()", .{ .low = 0.5, .high = 0.5, .seconds = 0.25 } },
    }) |case| {
        const source = try std.fmt.allocPrint(allocator, "zigame.input.{s}", .{case[0]});
        defer allocator.free(source);
        var result = try session.ops().runLua(allocator, .{ .source = source, .running_only = true });
        defer result.deinit();
        errdefer std.debug.print("{s}: {s}\n", .{ source, result.err });
        try expectEqualStrings("", result.err);
        var wanted = case[1];
        wanted.from = .script;
        try expectEqual(wanted, try lastRow(session));
    }
    for ([_][2][]const u8{
        .{ "rumble('hit', 2)", "strength is from 0 to 1" },
        .{ "rumble('hit', 1, 9)", "pad is a controller number" },
        .{ "rumble{ left = 2 }", "left and right are the triggers' strengths" },
        .{ "rumble{ low = 'much' }", "low is a number" },
    }) |case| {
        const source = try std.fmt.allocPrint(allocator, "zigame.input.{s}", .{case[0]});
        defer allocator.free(source);
        var result = try session.ops().runLua(allocator, .{ .source = source, .running_only = true });
        defer result.deinit();
        errdefer std.debug.print("{s}: {s}\n", .{ source, result.err });
        try expect(std.mem.indexOf(u8, result.err, case[1]) != null);
    }
}

test "a player who wants less of it gets less, and one who wants none is left alone" {
    var game = try Game.init(input);
    defer game.deinit();
    const session = game.session;
    var pads = haptics.RecordingDevice{ .names = &.{"Pad"} };
    session.setHaptics(pads.device());
    defer session.setHaptics(null);
    player_ops.setOption(session, 1, .pad_rumble, 0.5);
    try expectEqual(@as(u8, 1), (try session.ops().rumble(.{ .low = 1, .high = 0.5, .seconds = 0.1 })).delivered);
    try expectEqual(haptics.Motors{ .low = 32768, .high = 16384, .duration_ms = 100 }, pads.calls[0].motors);
    // The trace has what the game asked for: a setting changes no test.
    try expectEqual(@as(f32, 1), (try lastRow(session)).low);
    player_ops.setOption(session, 1, .pad_rumble, 0);
    try expectEqual(@as(u8, 0), (try session.ops().rumble(.{ .pattern = "hit" })).delivered);
    try session.ops().step(20);
    try expectEqual(@as(usize, 1), pads.call_count);
}

test "the docs' table of patterns is the engine's own" {
    const engine_docs = @import("../project/engine_docs.zig");
    const text = (engine_docs.find("PROJECT_FORMAT.md") orelse return error.NoSuchDoc).bytes;
    for (&rumble_patterns.ready) |*pattern| {
        const row = try std.fmt.allocPrint(allocator, "| `{s}` | {s} |", .{ pattern.name, pattern.about });
        defer allocator.free(row);
        errdefer std.debug.print("no row: {s}\n", .{row});
        try expect(std.mem.indexOf(u8, text, row) != null);
    }
}

// ─── The triggers, the light, whose it is, how it turns ────────────────────

/// A game played with controllers that remember what they were told.
const Told = struct {
    game: Game,
    pads: haptics.RecordingDevice,

    /// `self` stays where it is: the session keeps a pointer to its pads.
    fn start(self: *Told, input_text: []const u8, controllers: []const []const u8) !void {
        self.* = .{ .game = try Game.init(input_text), .pads = .{ .names = controllers } };
        self.game.session.setHaptics(self.pads.device());
        try self.step(1);
    }

    fn deinit(self: *Told) void {
        self.game.session.setHaptics(null);
        self.game.deinit();
    }

    /// Frames of a host, which looks for controllers before each.
    fn step(self: *Told, frames: usize) !void {
        for (0..frames) |_| {
            self.game.session.controllers.sync(self.pads.device());
            try self.game.session.ops().step(1);
        }
    }

    fn lua(self: *Told, source: []const u8) !void {
        var result = try self.game.session.ops().runLua(allocator, .{ .source = source, .running_only = true });
        defer result.deinit();
        errdefer std.debug.print("{s}: {s}\n", .{ source, result.err });
        try expectEqualStrings("", result.err);
    }

    fn refuses(self: *Told, source: []const u8, reason: []const u8) !void {
        var result = try self.game.session.ops().runLua(allocator, .{ .source = source, .running_only = true });
        defer result.deinit();
        errdefer std.debug.print("{s}: \"{s}\", not \"{s}\"\n", .{ source, result.err, reason });
        try expect(std.mem.indexOf(u8, result.err, reason) != null);
    }

    /// The trace has these `pad` rows, oldest first, and no others.
    fn expectRows(self: *Told, wanted: []const []const u8) !void {
        const rows = try self.game.session.ops().events(allocator, .{ .kind = "pad", .max = 100 });
        defer Session.freeEventRecords(allocator, rows);
        errdefer for (rows) |*row| std.debug.print("{d} {s}\n", .{ row.frame, row.detail_json });
        try expectEqual(wanted.len, rows.len);
        for (wanted, rows) |text, *row| try expectEqualStrings(text, row.detail_json);
    }

    fn sides(self: *const Told, index: usize) [2]trigger_feel.Kind {
        return .{ self.pads.feels[index].left.kind, self.pads.feels[index].right.kind };
    }
};

const car =
    \\{ "contexts": [{ "name": "on_foot", "on": true }, { "name": "driving", "priority": 1, "alone": true }],
    \\  "fire":  { "keys": ["F"], "axes": ["righttrigger"], "dead_zone": 0.5, "contexts": ["on_foot"], "feel": "weapon" },
    \\  "gas":   { "keys": ["W"], "axes": ["righttrigger"], "dead_zone": 0.2, "contexts": ["driving"] },
    \\  "brake": { "keys": ["S"], "axes": ["lefttrigger"], "dead_zone": 0.2, "contexts": ["driving"],
    \\             "feel": { "kind": "resist", "from": 0.1, "strength": 1 } } }
;

const as_a_gun = "{\"player\":1,\"left\":\"none\",\"right\":\"weapon\"}";
const as_a_brake = "{\"player\":1,\"left\":{\"kind\":\"resist\",\"from\":0.1,\"strength\":1},\"right\":\"none\"}";
const as_any = "{\"player\":1,\"left\":\"none\",\"right\":\"none\"}";

test "a trigger feels as its action says while the action counts, and is told of a change once" {
    var told: Told = undefined;
    try told.start(car, &.{"Pad"});
    defer told.deinit();
    const session = told.game.session;
    try expectEqual([2]trigger_feel.Kind{ .none, .weapon }, told.sides(0));
    try expectEqual(trigger_feel.Feel{ .kind = .weapon }, told.pads.feels[0].right);
    try told.step(30);
    try expectEqual(@as(usize, 1), told.pads.told);
    try told.expectRows(&.{as_a_gun});

    // In the car the right trigger is the gas, which says nothing.
    try told.lua("zigame.input.enter_context('driving')");
    try told.step(2);
    try expectEqual([2]trigger_feel.Kind{ .resist, .none }, told.sides(0));
    try expectEqual(@as(f32, 0.1), told.pads.feels[0].left.from);

    // The player wants none of it, and then does.
    player_ops.setOption(session, 1, .pad_triggers, 0);
    try told.step(1);
    try expectEqual([2]trigger_feel.Kind{ .none, .none }, told.sides(0));
    player_ops.setOption(session, 1, .pad_triggers, 1);
    try told.step(1);
    try expectEqual([2]trigger_feel.Kind{ .resist, .none }, told.sides(0));
    try told.expectRows(&.{ as_a_gun, as_a_brake, as_any, as_a_brake });

    // Stop gives them back.
    try session.ops().setPlayState(.stopped);
    try expectEqual([2]trigger_feel.Kind{ .none, .none }, told.sides(0));
}

test "a player who moves fire to the other trigger feels the gun there, and a menu makes both like any" {
    var told: Told = undefined;
    try told.start(car, &.{"Pad"});
    defer told.deinit();
    const ops = told.game.session.ops();
    const answer = try ops.playerSettings(allocator, .{ .control = "fire", .input = "lefttrigger", .way = .both });
    defer answer.deinit();
    try expectEqualStrings("", answer.refused);
    try told.step(1);
    try expectEqual([2]trigger_feel.Kind{ .weapon, .none }, told.sides(0));
    try ops.showScreen(.{ .name = "controls" });
    try told.step(2);
    try expectEqual([2]trigger_feel.Kind{ .none, .none }, told.sides(0));
}

test "with haptics off no trigger pushes back, and nobody is told anything" {
    var told: Told = undefined;
    try told.start("{ \"haptics\": false, \"fire\": { \"axes\": [\"righttrigger\"], \"feel\": \"weapon\" } }", &.{"Pad"});
    defer told.deinit();
    try told.step(30);
    try expectEqual(@as(usize, 0), told.pads.told);
    try told.expectRows(&.{});
}

test "a game that says nothing of its controllers tells them nothing, and has no rows of it" {
    var told: Told = undefined;
    try told.start("{ \"fire\": { \"axes\": [\"righttrigger\"] } }", &.{ "Pad", "Other" });
    defer told.deinit();
    try told.step(60);
    try expectEqual(@as(usize, 0), told.pads.told);
    try expect(!told.game.session.pads.spoke);
    try told.expectRows(&.{});
    // A player who wants no light has none in this game either.
    player_ops.setOption(told.game.session, 1, .pad_light, 0);
    try told.step(2);
    try expectEqual([2]?pad_light.Color{ @splat(0), @splat(0) }, told.pads.lights[0..2].*);
    try expectEqual(@as(usize, 2), told.pads.told);
    player_ops.setOption(told.game.session, 1, .pad_light, 1);
    try told.step(2);
    try expectEqual([2]?pad_light.Color{ null, null }, told.pads.lights[0..2].*);
}

test "a script says how a trigger feels, until it says as before" {
    var told: Told = undefined;
    try told.start(car, &.{"Pad"});
    defer told.deinit();
    try told.lua("zigame.input.feel('fire', 'buzz', { hertz = 12, strength = 0.5 })");
    try told.step(1);
    try expectEqual(trigger_feel.Feel{ .kind = .buzz, .hertz = 12, .strength = 0.5 }, told.pads.feels[0].right);
    // Out of bullets: nothing pushes back at all.
    try told.lua("zigame.input.feel('fire', 'none')");
    try told.step(1);
    try expectEqual([2]trigger_feel.Kind{ .none, .none }, told.sides(0));
    try told.lua("zigame.input.player(1).feel('fire')");
    try told.step(1);
    try expectEqual([2]trigger_feel.Kind{ .none, .weapon }, told.sides(0));
    // An action without one has one too.
    try told.lua("zigame.input.feel('gas', 'resist') zigame.input.enter_context('driving')");
    try told.step(1);
    try expectEqual([2]trigger_feel.Kind{ .resist, .resist }, told.sides(0));

    try told.refuses("zigame.input.feel('fly', 'buzz')", "zigame.input.feel: \"fly\": the input map has no action called that");
    try told.refuses("zigame.input.feel('fire', 'soft')", "zigame.input.feel: a trigger feels none, resist, weapon or buzz");
    try told.refuses("zigame.input.feel('fire', 'buzz', { hertz = 900 })", "hertz 1 to 200");
    try told.refuses("zigame.input.feel('fire', 'buzz', { from = 'here' })", "from is a number");
}

test "a light is up for the time it was asked for, and then it is the player's own again" {
    var told: Told = undefined;
    try told.start("{ \"lights\": [\"#2b7bff\"], \"jump\": { \"keys\": [\"Space\"] } }", &.{"Pad"});
    defer told.deinit();
    const own = pad_light.Color{ 0x2b, 0x7b, 0xff };
    const red = pad_light.Color{ 0xff, 0x33, 0x00 };
    try expectEqual(own, told.pads.lights[0].?);
    try told.lua("zigame.input.light('#ff3300', 0.1)");
    var frames: usize = 0;
    try told.step(1);
    while (std.meta.eql(told.pads.lights[0], @as(?pad_light.Color, red))) : (frames += 1) {
        try expect(frames < 20);
        try told.step(1);
    }
    try expectEqual(@as(usize, 6), frames);
    try expectEqual(own, told.pads.lights[0].?);

    // One that stays, a flash over it, and the player's own.
    try told.lua("zigame.input.light('#20c060')");
    try told.step(60);
    try expectEqual(pad_light.Color{ 0x20, 0xc0, 0x60 }, told.pads.lights[0].?);
    // Half a flash is half way there.
    player_ops.setOption(told.game.session, 1, .flash, 0.5);
    try told.lua("zigame.input.light('#ff3300', 0.1)");
    try told.step(1);
    try expectEqual(pad_light.Color{ 0x90, 0x7a, 0x30 }, told.pads.lights[0].?);
    try told.step(6);
    try expectEqual(pad_light.Color{ 0x20, 0xc0, 0x60 }, told.pads.lights[0].?);
    try told.lua("zigame.input.light()");
    try told.step(1);
    try expectEqual(own, told.pads.lights[0].?);
    try told.expectRows(&.{
        "{\"player\":1,\"light\":\"#ff3300\",\"seconds\":0.1,\"from\":\"script\"}",
        "{\"player\":1,\"light\":\"#20c060\",\"seconds\":0,\"from\":\"script\"}",
        "{\"player\":1,\"light\":\"#ff3300\",\"seconds\":0.1,\"from\":\"script\"}",
        "{\"player\":1,\"light\":\"\",\"seconds\":0,\"from\":\"script\"}",
    });

    // Dark for one who wants it dark.
    player_ops.setOption(told.game.session, 1, .pad_light, 0);
    try told.step(1);
    try expectEqual(@as(pad_light.Color, @splat(0)), told.pads.lights[0].?);
    try told.game.session.ops().setPlayState(.stopped);
    try expectEqual(@as(?pad_light.Color, null), told.pads.lights[0]);

    try told.refuses("zigame.input.light('red')", "zigame.input.light: a colour is #rrggbb");
    try told.refuses("zigame.input.light('#ff0000', 90)", "zigame.input.light: seconds is 0 to 60");
}

test "a row of a reaction lights the controller of whoever drives its entity" {
    var told: Told = undefined;
    try told.start("{ \"local_players\": 2, \"join_screen\": false, \"lights\": [\"#2b7bff\", \"#ff4030\"], \"jump\": { \"keys\": [\"Space\"] } }", &.{ "Pad", "Other" });
    defer told.deinit();
    const blue: ?pad_light.Color = .{ 0x2b, 0x7b, 0xff };
    const red: ?pad_light.Color = .{ 0xff, 0x40, 0x30 };
    // Each has their own colour, and the small lights say whose it is.
    try expectEqual([2]?pad_light.Color{ blue, red }, told.pads.lights[0..2].*);
    try expectEqual([2]u8{ 1, 2 }, told.pads.players[0..2].*);

    const ops = told.game.session.ops();
    const flash = try ops.spawn(.{ .name = "Second", .components_json =
        \\{"Transform":{},"PlayerSlot":{"slot":2},"Timer":{"duration":0.05,"reactions":[
        \\  {"on":"timer","do":"pad_light","value":"#ffffff, 0.2"}]}}
    });
    try told.step(5);
    try expectEqual([2]?pad_light.Color{ blue, .{ 0xff, 0xff, 0xff } }, told.pads.lights[0..2].*);
    // A row with no colour gives the player's own back.
    try ops.setComponent(.{ .entity = flash, .component = "Timer", .fields_json =
        \\{"duration":0.05,"running":true,"reactions":[{"on":"timer","do":"pad_light"}]}
    });
    try told.step(5);
    try expectEqual([2]?pad_light.Color{ blue, red }, told.pads.lights[0..2].*);
    try told.expectRows(&.{
        "{\"player\":2,\"light\":\"#ffffff\",\"seconds\":0.2,\"from\":\"reaction\"}",
        "{\"player\":2,\"light\":\"\",\"seconds\":0,\"from\":\"reaction\"}",
    });
    // A player's own table of the script.
    try told.lua("zigame.input.player(2).light('#010203')");
    try told.step(1);
    try expectEqual([2]?pad_light.Color{ blue, .{ 1, 2, 3 } }, told.pads.lights[0..2].*);
    // Down to one player: both controllers are player 1's.
    try told.lua("zigame.input.local_players(1)");
    try told.step(2);
    try expectEqual([2]?pad_light.Color{ blue, blue }, told.pads.lights[0..2].*);
    try expectEqual([2]u8{ 1, 1 }, told.pads.players[0..2].*);
}

test "a controller plugged in later is told what the others know" {
    var told: Told = undefined;
    try told.start(car, &.{"Pad"});
    defer told.deinit();
    told.pads.names = &.{ "Pad", "Late" };
    try told.step(2);
    try expectEqual([2]trigger_feel.Kind{ .none, .weapon }, told.sides(1));
    // Out and in again: it has forgotten, so it is told again.
    told.pads.names = &.{"Pad"};
    try told.step(1);
    told.pads.feels[1] = .{};
    told.pads.names = &.{ "Pad", "Late" };
    try told.step(1);
    try expectEqual([2]trigger_feel.Kind{ .none, .weapon }, told.sides(1));
}

test "a controller feels itself turn only for a player who looks with it" {
    var told: Told = undefined;
    try told.start(
        \\{ "local_players": 2, "join_screen": false, "LookX": { "kind": "axis", "axes": ["rightx", "mousedx"] },
        \\  "LookY": { "kind": "axis", "axes": ["righty", "mousedy"] } }
    , &.{ "Pad", "Other" });
    defer told.deinit();
    try expectEqual([2]bool{ false, false }, told.pads.motion[0..2].*);
    player_ops.setOption(told.game.session, 2, .gyro_aim, 2);
    try told.step(1);
    try expectEqual([2]bool{ false, true }, told.pads.motion[0..2].*);
    player_ops.setOption(told.game.session, 2, .gyro_aim, 0);
    try told.step(1);
    try expectEqual([2]bool{ false, false }, told.pads.motion[0..2].*);
}
