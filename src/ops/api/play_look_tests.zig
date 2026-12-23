//! The short text form of `play_look`'s moments and inputs (`play_look.zig`), which the
//! command line, `/play_look` and the tool's `input` strings share.
const std = @import("std");
const api = @import("../api.zig");
const play_look = @import("play_look.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "play_look reads an input word as a press, a count of frames, a hold or a release" {
    const press = play_look.parseInput("jump").?;
    try expectEqual(api.InputKind.action, press.kind);
    try expectEqual(api.InputPhase.press, press.phase);
    try expectEqual(@as(u32, 1), press.frames);

    const long = play_look.parseInput("jump:20").?;
    try expectEqualStrings("jump", long.name);
    try expectEqual(@as(u32, 20), long.frames);

    try expectEqual(api.InputPhase.hold, play_look.parseInput("up:hold").?.phase);
    try expectEqual(api.InputPhase.release, play_look.parseInput("up:release").?.phase);

    const key = play_look.parseInput("key:Left Shift:hold").?;
    try expectEqual(api.InputKind.key, key.kind);
    try expectEqualStrings("Left Shift", key.name);
    try expectEqual(api.InputPhase.hold, key.phase);
    try expectEqual(api.InputKind.gamepad_button, play_look.parseInput("gamepad_button:south").?.kind);

    // Nothing to press, no frames, a word that is no phase, and the kinds that need numbers.
    for ([_][]const u8{ "", "key:", "jump:0", "jump:soon", "gamepad_axis:left_x", "action_axis:Horizontal", "mouse_move:left" }) |wrong| {
        try expect(play_look.parseInput(wrong) == null);
    }
}

test "play_look reads a moment written as a line of words" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bad: []const u8 = "";
    const moment = try play_look.parseMoment(arena, "90 up:hold jump until=goal look=game,editor read=\"Hero 1.Transform.position\" name=landing perf", &bad);
    try expectEqual(@as(?u32, 90), moment.frames);
    try expectEqual(@as(usize, 2), moment.input.len);
    try expectEqualStrings("goal", moment.until);
    try expectEqual(@as(usize, 2), moment.look.len);
    try expectEqualStrings("editor", moment.look[1]);
    try expectEqualStrings("Hero 1.Transform.position", moment.read[0]);
    try expectEqualStrings("landing", moment.name);
    try expect(moment.perf);

    // Bare words keep the defaults: a look from the game's camera, one frame.
    const plain = try play_look.parseMoment(arena, "jump", &bad);
    try expectEqual(@as(u32, 1), plain.frameLimit());
    try expectEqualStrings("game", plain.look[0]);
    try expectEqual(@as(usize, 0), (try play_look.parseMoment(arena, "5 look=none", &bad)).look.len);
    // A wait with no limit of its own is ten seconds.
    try expectEqual(play_look.default_until_frames, (try play_look.parseMoment(arena, "until=goal", &bad)).frameLimit());

    try std.testing.expectError(error.BadMoment, play_look.parseMoment(arena, "90 jump:soon", &bad));
    try expectEqualStrings("jump:soon", bad);
    // Two numbers: which one was meant?
    try std.testing.expectError(error.BadMoment, play_look.parseMoment(arena, "90 30", &bad));
}
