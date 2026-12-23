//! What waits for the page's voice (`spoken.zig`).
const std = @import("std");
const Spoken = @import("spoken.zig").Spoken;
const voice_mod = @import("../runtime/voice.zig");

const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;

test "spoken: the page takes each line once, and what was cut short is never handed over" {
    var spoken: Spoken = .{};
    const voice = spoken.voice();
    try expect(spoken.take() == null);
    voice.say("Paused. Resume", .now);
    voice.say("Player 2 is here", .after);
    try expectEqualStrings("!Paused. Resume", spoken.take().?.slice());
    try expectEqualStrings("+Player 2 is here", spoken.take().?.slice());
    try expect(spoken.take() == null);

    voice.say("Resume", .now);
    voice.say("later", .after);
    voice.say("Options", .now);
    try expectEqualStrings("!Options", spoken.take().?.slice());
    try expect(spoken.take() == null);
    voice.say("Leave", .now);
    voice.stop();
    try expectEqualStrings("!", spoken.take().?.slice());
    try expect(spoken.take() == null);
}

test "spoken: a page that never asks keeps the last few, and the longest line fits" {
    var spoken: Spoken = .{};
    const voice = spoken.voice();
    var buffer: [8]u8 = undefined;
    for (0..20) |number| voice.say(std.fmt.bufPrint(&buffer, "line {d}", .{number}) catch unreachable, .after);
    try std.testing.expectEqual(@as(usize, Spoken.max_lines), spoken.count);
    try expectEqualStrings("+line 16", spoken.take().?.slice());
    voice.say(&@as([voice_mod.max_words]u8, @splat('w')), .now);
    try std.testing.expectEqual(@as(usize, voice_mod.max_words + 1), spoken.take().?.len);
}
