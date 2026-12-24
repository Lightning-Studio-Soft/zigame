//! **A game played with one hand**, through a session (`runtime/one_hand.zig`
//! has the rules): the buttons of one side, the tap of the stick that turns
//! them to the game's other half, the prompts that say where a button is now,
//! and a recording that plays the same.
const std = @import("std");
const action_play_tests = @import("action_play_tests.zig");
const harness = @import("../harness/harness.zig");
const input_frame = @import("../net/input_frame.zig");
const ops_mod = @import("ops.zig");
const prompt_ops = @import("prompt_ops.zig");
const ui = @import("../ui/mod.zig");

const Game = action_play_tests.Game;
const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Walks and looks, and has more on the controller than one side of it: both
/// shoulders and triggers, all four buttons and one press of a stick.
const input =
    \\{ "Horizontal": { "kind": "axis", "keys": ["D"], "negative_keys": ["A"], "axes": ["leftx"] },
    \\  "LookX": { "kind": "axis", "axes": ["rightx"] },
    \\  "jump": { "keys": ["Space"], "buttons": ["south"] }, "horn": { "keys": ["H"], "buttons": ["leftshoulder"] },
    \\  "aim": { "keys": ["Q"], "axes": ["lefttrigger"] }, "special": { "axes": ["righttrigger"] },
    \\  "use": { "buttons": ["east"] }, "out": { "buttons": ["west"] }, "save": { "buttons": ["north"] }, "ess": { "buttons": ["rightshoulder"] },
    \\  "dodge": { "keys": ["E"], "buttons": ["leftstick"] } }
;

const Played = struct {
    game: Game,

    fn init(hand: []const u8) !Played {
        var game = try Game.init(input);
        errdefer game.deinit();
        const settings = try game.session.ops().playerSettings(allocator, .{ .option = "one_hand", .value = hand });
        defer settings.deinit();
        try expectEqualStrings("", settings.refused);
        try game.session.ops().step(1);
        return .{ .game = game };
    }

    fn deinit(self: *Played) void {
        self.game.deinit();
    }

    /// A button down for `frames`, then up for two.
    fn press(self: *Played, button: []const u8, frames: u32) !void {
        const ops = self.game.session.ops();
        try ops.injectInput(.{ .kind = .gamepad_button, .name = button, .frames = frames });
        try ops.step(frames + 2);
    }

    /// A trigger or a stick pushed all the way, or let go: it stays there
    /// until it is told otherwise.
    fn push(self: *Played, name: []const u8, value: f32) !void {
        const ops = self.game.session.ops();
        try ops.injectInput(.{ .kind = .gamepad_axis, .name = name, .value = value });
        try ops.step(2);
    }

    /// A trigger pulled and let go.
    fn pull(self: *Played, name: []const u8) !void {
        try self.push(name, 1);
        try self.push(name, 0);
    }

    fn axis(self: *Played, name: []const u8) f32 {
        return self.game.session.playerInput(1).?.axis(name);
    }

    fn expectPrompt(self: *Played, name: []const u8, wanted: []const u8) !void {
        var buffer: [256]u8 = undefined;
        var plain: [256]u8 = undefined;
        const line = prompt_ops.value(self.game.session, name, &buffer) orelse return error.NoSuchPrompt;
        try expectEqualStrings(wanted, ui.button_run.plain(line, .{}, &plain));
    }
};

test "one hand: the left side moves and jumps, a tap of its stick looks, and a prompt says where a button is now" {
    var played = try Played.init("left");
    defer played.deinit();
    const game = &played.game;
    try played.press("leftshoulder", 2);
    try expectEqual(@as(f64, 1), game.count("pressed_jump"));
    try expectEqual(@as(f64, 0), game.count("pressed_horn"));
    try played.push("leftx", 1);
    try expectEqual(@as(f32, 1), played.axis("Horizontal"));
    try expectEqual(@as(f32, 0), played.axis("LookX"));
    try played.push("leftx", 0);
    try played.expectPrompt("action:jump", "[LB]");
    try played.expectPrompt("action:Horizontal", "[Left stick]");
    // In the other half: the stick is tapped first.
    try played.expectPrompt("action:LookX", "[LS][Left stick]");
    try played.expectPrompt("action:horn", "[LS][LB]");
    try played.expectPrompt("action:dodge", "hold [LS]");

    try played.press("leftstick", 3);
    try expectEqual(@as(f64, 0), game.count("pressed_dodge"));
    try played.push("leftx", 1);
    try expectEqual(@as(f32, 0), played.axis("Horizontal"));
    try expectEqual(@as(f32, 1), played.axis("LookX"));
    try played.push("leftx", 0);
    try played.press("leftshoulder", 2);
    try expectEqual(@as(f64, 1), game.count("pressed_horn"));
    try expectEqual(@as(f64, 1), game.count("pressed_jump"));
    try played.expectPrompt("action:horn", "[LB]");
    try played.expectPrompt("action:Horizontal", "[LS][Left stick]");

    // Kept down, the stick is the game's own press of it and turns nothing.
    try played.press("leftstick", 24);
    try expectEqual(@as(f64, 1), game.count("pressed_dodge"));
    try played.expectPrompt("action:horn", "[LB]");
    // And back.
    try played.press("leftstick", 3);
    try played.press("leftshoulder", 2);
    try expectEqual(@as(f64, 2), game.count("pressed_jump"));
}

test "one hand: what is held as the stick turns is no press of the other half, and what is in both goes on" {
    var played = try Played.init("right");
    defer played.deinit();
    const game = &played.game;
    // The right shoulder jumps, and is the horn after the tap: held over it,
    // it honks only once it was let go.
    try game.session.ops().injectInput(.{ .kind = .gamepad_button, .name = "rightshoulder", .frames = 14 });
    try played.press("rightstick", 3);
    try game.session.ops().step(4);
    try expectEqual(@as(f64, 1), game.count("pressed_jump"));
    try expectEqual(@as(f64, 0), game.count("pressed_horn"));
    try game.session.ops().step(10);
    try expectEqual(@as(f64, 0), game.count("pressed_horn"));
    try played.press("rightshoulder", 2);
    try expectEqual(@as(f64, 1), game.count("pressed_horn"));
    // A key is one in both halves: the aim it holds is one aim.
    try game.session.ops().injectInput(.{ .kind = .key, .name = "Q", .frames = 20 });
    try played.press("rightstick", 3);
    try game.session.ops().step(18);
    try expectEqual(@as(f64, 1), game.count("pressed_aim"));
    try expectEqual(@as(f64, 20), game.count("held_aim"));
}

test "one hand: what one press turned on stays on as the stick turns, and the next press of it turns it off" {
    var played = try Played.init("left");
    defer played.deinit();
    const ops = played.game.session.ops();
    const settings = try ops.playerSettings(allocator, .{ .option = "hold.once", .value = "on" });
    settings.deinit();
    const snapshot = played.game.session.playerInput(1).?;
    // A press in the other half, what it leaves on there and back here, and
    // the press that ends it.
    const Step = struct { turn: bool, pull: bool, aims: bool };
    for ([_]Step{
        .{ .turn = true, .pull = true, .aims = true },
        .{ .turn = true, .pull = false, .aims = true },
        .{ .turn = true, .pull = true, .aims = false },
    }, 0..) |step, number| {
        errdefer std.debug.print("step {d}: aim is down: {}, pressed {d} times, held for {d} frames\n", .{
            number, snapshot.actionDown("aim"), played.game.count("pressed_aim"), played.game.count("held_aim"),
        });
        if (step.turn) try played.press("leftstick", 3);
        if (step.pull) try played.pull("lefttrigger");
        try ops.step(8);
        try expectEqual(step.aims, snapshot.actionDown("aim"));
        try expectEqual(@as(f64, 1), played.game.count("pressed_aim"));
    }
}

test "one hand: a menu is the same hand's, and its stick turns nothing meanwhile" {
    var played = try Played.init("left");
    defer played.deinit();
    const session = played.game.session;
    try session.ops().showScreen(.{ .name = "accessibility" });
    try session.ops().step(2);
    try played.press("leftstick", 3);
    // Back is the trigger, since the shoulder presses.
    try played.pull("lefttrigger");
    try expect(session.screens.front() == null);
    try played.press("leftshoulder", 2);
    try expectEqual(@as(f64, 1), played.game.count("pressed_jump"));
}

test "one hand: a match sends the same actions, whichever half they were pressed in" {
    var played = try Played.init("left");
    defer played.deinit();
    const session = played.game.session;
    const live = session.playerInput(1).?;
    const horn = input_frame.InputFrame.buttonIndex(&session.input_map, "horn").?;
    const jump = input_frame.InputFrame.buttonIndex(&session.input_map, "jump").?;
    for (0..2) |half| {
        if (half == 1) for ([_]bool{ true, false }) |down| {
            try live.setKey("leftstick", down);
            try expectEqual(@as(u64, 0), session.captureInputFrame(1).buttons);
        };
        try live.setKey("leftshoulder", true);
        const frame = session.captureInputFrame(1);
        // The same press of the same button, and the frame says which action.
        try expectEqual(half == 0, frame.buttons >> jump & 1 != 0);
        try expectEqual(half == 1, frame.buttons >> horn & 1 != 0);
        try live.setKey("leftshoulder", false);
        _ = session.captureInputFrame(1);
    }
}

test "one hand: a recording of it plays the same for somebody with both" {
    var game = try Game.init(input);
    defer game.deinit();
    const session = game.session;
    const ops = session.ops();
    session.local_people = true;
    try ops.setPlayState(.stopped);
    const settings = try ops.playerSettings(allocator, .{ .option = "one_hand", .value = "right" });
    settings.deinit();
    try ops.setPlayState(.playing);
    var recording = try harness.Replay.init(allocator, .{ .project = "Buttons", .scene = "scenes/main.json", .seed = session.seed, .actions = true });
    defer recording.deinit();
    session.recorder = &recording;
    var keys: action_play_tests.HostKeys = .{ .session = session };
    const presses = [_]struct { at: usize, key: []const u8 }{
        .{ .at = 4, .key = "rightshoulder" },  .{ .at = 12, .key = "rightstick" },
        .{ .at = 20, .key = "rightshoulder" }, .{ .at = 30, .key = "rightstick" },
        .{ .at = 40, .key = "rightshoulder" },
    };
    for (0..50) |frame| {
        keys.held.clear();
        for (presses) |press| if (frame >= press.at and frame < press.at + 3) keys.held.add(press.key);
        try keys.feed(&recording);
        try recording.addDigest(session.frame, session.stateDigest());
        try ops.step(1);
    }
    try recording.addDigest(session.frame, session.stateDigest());
    session.recorder = null;
    try expectEqual(@as(f64, 2), game.count("pressed_jump"));
    try expectEqual(@as(f64, 1), game.count("pressed_horn"));
    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try session.project.writeFile("replays/one_hand.replay", text);
    const both = try ops.playerSettings(allocator, .{ .reset = .all });
    both.deinit();
    const again = try ops.replay(allocator, .{ .path = "replays/one_hand.replay" });
    defer Session.freeReplayResult(allocator, again);
    try expectEqual(@as(?u64, null), again.diverged_frame);
    try action_play_tests.expectSameSeen(session, "replays/one_hand.replay", again.final_digest);
}
