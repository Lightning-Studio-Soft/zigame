//! **A game played by ear** (`read_aloud_ops.zig`): what a person who turned
//! `read_aloud` on is told as they walk the menus of a running game, and that
//! nobody else hears a word. The voice only takes notes.
const std = @import("std");
const action_play_tests = @import("action_play_tests.zig");
const ops_mod = @import("ops.zig");
const player_ops = @import("player_ops.zig");
const read_aloud = @import("../ui/read_aloud.zig");
const voice_mod = @import("../runtime/voice.zig");

const Game = action_play_tests.Game;
const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const input =
    \\{ "jump": { "keys": ["Space"], "buttons": ["south"] }, "horn": { "keys": ["H"], "buttons": ["west"] },
    \\  "Horizontal": { "kind": "axis", "keys": ["D"], "negative_keys": ["A"], "axes": ["leftx"] } }
;

/// Someone who hears the menus, at a game with a voice.
const Hearer = struct {
    game: Game,
    voice: *voice_mod.RecordingVoice,
    /// How much of what was said the test has asked for.
    read: usize = 0,
    buffer: [4096]u8 = undefined,

    fn init(is_person: bool) !Hearer {
        var game = try Game.init(input);
        errdefer game.deinit();
        const voice = try allocator.create(voice_mod.RecordingVoice);
        errdefer allocator.destroy(voice);
        voice.* = .{};
        game.session.setVoice(voice.voice());
        game.session.local_people = is_person;
        try game.session.ops().setPlayState(.stopped);
        try game.session.ops().setPlayState(.playing);
        try game.session.ops().step(1);
        return .{ .game = game, .voice = voice };
    }

    fn deinit(self: *Hearer) void {
        self.game.session.setVoice(null);
        self.game.deinit();
        allocator.destroy(self.voice);
    }

    fn show(self: *Hearer, screen: []const u8) !void {
        try self.game.session.ops().showScreen(.{ .name = screen });
        try self.game.session.ops().step(4);
    }

    fn press(self: *Hearer, key: []const u8) !void {
        try self.game.press(key, 2);
        try self.game.session.ops().step(2);
    }

    fn lua(self: *Hearer, source: []const u8) !void {
        var result = try self.game.session.ops().runLua(allocator, .{ .source = source, .running_only = true });
        defer result.deinit();
        try expectEqualStrings("", result.err);
    }

    /// What was said since the last question, a line each.
    fn said(self: *Hearer) []const u8 {
        defer self.read = self.voice.count;
        return self.voice.since(self.read, &self.buffer);
    }
};

test "read_aloud: a player walks the pages of controls and options by ear" {
    var person = try Hearer.init(true);
    defer person.deinit();
    const session = person.game.session;
    // Nobody asked for it.
    try person.show("accessibility");
    try expectEqualStrings("", person.said());
    try expect(!session.read_aloud.speaking);
    try session.ops().hideScreen(.{ .name = "accessibility" });
    player_ops.setOption(session, 1, .read_aloud, 1);

    try person.show("controls");
    try expectEqualStrings("Controls. Keyboard. Jump. Space. Enter change, Delete clear, Page Up Page Down other pages\n", person.said());
    // The name once, and what it is worked with not again.
    try person.press("Right");
    try expectEqualStrings("Nothing\n", person.said());
    try person.press("Down");
    try expectEqualStrings("Horn. Nothing\n", person.said());
    try person.press("Left");
    try expectEqualStrings("H\n", person.said());
    // It waits for a key: the seconds that run down are not read.
    try person.press("Return");
    try session.ops().step(90);
    try expectEqualStrings("Press a key. Esc leaves it as it was. (10)\n", person.said());
    try person.press("Space");
    try expectEqualStrings("Space already does Jump. Swap\n", person.said());
    try person.press("Right");
    try expectEqualStrings("Take it\n", person.said());
}

test "read_aloud: an option has its value and what it does, a page its name, and off is quiet at once" {
    var person = try Hearer.init(true);
    defer person.deinit();
    const session = person.game.session;
    player_ops.setOption(session, 1, .read_aloud, 1);
    try person.show("accessibility");
    try expectEqualStrings("Accessibility. Playing. One hand. Off. The whole game on one side of the controller, or of the keyboard.\n", person.said());
    for ([_][2][]const u8{
        .{ "Down", "Game speed. 100%. The whole game slower, for more time to act. Not in a network match.\n" },
        // It is as fast as it goes.
        .{ "Right", "" },
        .{ "Left", "95%\n" },
        // Quicker than it is said: it is said where it stops.
        .{ "Left", "" },
        .{ "Left", "" },
        .{ "", "85%\n" },
        .{ "PageDown", "Seeing. Text and icons. 100%. The size of words and pictures on every screen.\n" },
        .{ "Down", "Colours. As they are. Moves colours that look alike apart.\n" },
        .{ "PageDown", "Hearing. Read menus aloud. On. The system's own voice says what is under the cursor.\n" },
        // Above the first option are the tabs.
        .{ "Up", "Hearing\n" },
    }) |step| {
        errdefer std.debug.print("after {s}\n", .{step[0]});
        if (step[0].len != 0) try person.press(step[0]) else try session.ops().step(read_aloud.breath);
        try expectEqualStrings(step[1], person.said());
    }
    const before = person.voice.stops;
    player_ops.setOption(session, 1, .read_aloud, 0);
    try session.ops().step(2);
    try expectEqual(before + 1, person.voice.stops);
    try person.press("Down");
    try expectEqualStrings("", person.said());
}

test "read_aloud: a menu that goes and a game that stops are quiet" {
    var person = try Hearer.init(true);
    defer person.deinit();
    const session = person.game.session;
    player_ops.setOption(session, 1, .read_aloud, 1);
    try person.show("controls");
    try session.ops().hideScreen(.{ .name = "controls" });
    try session.ops().step(2);
    try expectEqual(@as(usize, 1), person.voice.stops);
    // It comes up as if for the first time.
    _ = person.said();
    try person.show("controls");
    try expect(std.mem.startsWith(u8, person.said(), "Controls. Keyboard. Jump."));
    try session.ops().setPlayState(.stopped);
    try expectEqual(@as(usize, 2), person.voice.stops);
}

test "read_aloud: a script's line is heard by who asked for it, after the menu or at once" {
    var person = try Hearer.init(true);
    defer person.deinit();
    const session = person.game.session;
    try person.lua("zigame.player.read_aloud('A door opens')");
    try expectEqualStrings("", person.said());
    player_ops.setOption(session, 1, .read_aloud, 1);
    try person.lua("zigame.player.read_aloud('A door opens [to the left]')");
    try person.lua("zigame.player.read_aloud('Look out!', { now = true })");
    try session.ops().setString(.{ .key = "climb", .value = "Press {action:jump} to climb" });
    try person.lua("zigame.player.read_aloud('@climb')");
    try expectEqualStrings("+ A door opens to the left\nLook out!\n+ Press Space to climb\n", person.said());
}

test "read_aloud: the trace has the words, and a run nobody plays says none aloud" {
    var person = try Hearer.init(false);
    defer person.deinit();
    const session = person.game.session;
    player_ops.setOption(session, 1, .read_aloud, 1);
    try person.show("controls");
    try expectEqual(@as(usize, 0), person.voice.count);
    const rows = try session.ops().events(allocator, .{ .kind = "read_aloud", .max = 8 });
    defer Session.freeEventRecords(allocator, rows);
    try expectEqual(@as(usize, 1), rows.len);
    try expectEqualStrings("controls", rows[0].entity_name);
    try expect(std.mem.startsWith(u8, rows[0].detail_json, "{\"text\":\"Controls. Keyboard. "));
}

test "read_aloud: a game that is heard and one that is not are the same game" {
    var digests: [2]u64 = undefined;
    for (&digests, [_]f32{ 0, 1 }) |*digest, on| {
        var person = try Hearer.init(true);
        defer person.deinit();
        const session = person.game.session;
        player_ops.setOption(session, 1, .read_aloud, on);
        try person.show("controls");
        for ([_][]const u8{ "Down", "Down", "Right", "Escape", "Space", "D" }) |key| try person.press(key);
        try expectEqual(@as(f64, 1), person.game.count("pressed_jump"));
        try expectEqual(on != 0, person.voice.count > 0);
        digest.* = session.stateDigest();
    }
    try expectEqual(digests[0], digests[1]);
}
