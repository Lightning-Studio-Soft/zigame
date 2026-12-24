//! Tests for the `Talk` component: whose focus is where, and what was said.
const std = @import("std");
const talk_mod = @import("talk.zig");

const Talk = talk_mod.Talk;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "each player walks over the answers that are offered, and stops at the ends" {
    var talk: Talk = .{ .state = .on, .line = 0 };
    try expectEqual(null, talk.focusOf(0));
    talk.offered = 0b110110;
    // Everybody starts on the first one there is.
    try expectEqual(@as(?u8, 1), talk.focusOf(0));
    try expectEqual(@as(?u8, 1), talk.focusOf(15));
    talk.moveFocus(3, 1);
    talk.moveFocus(3, 1);
    try expectEqual(@as(?u8, 4), talk.focusOf(3));
    try expectEqual(@as(?u8, 1), talk.focusOf(0));
    talk.moveFocus(3, 1);
    talk.moveFocus(3, 1);
    try expectEqual(@as(?u8, 5), talk.focusOf(3));
    talk.moveFocus(0, -1);
    try expectEqual(@as(?u8, 1), talk.focusOf(0));
    // One that is gone meanwhile: the next that is there.
    talk.offered = 0b000110;
    try expectEqual(@as(?u8, 1), talk.focusOf(3));
    try std.testing.expectEqualStrings("0005", talk.focus[0..talk.focus_len]);
}

test "what was said once is kept in a text a save can hold" {
    var talk: Talk = .{};
    try expect(!talk.wasSaid(0) and !talk.wasSaid(127));
    for ([_]u8{ 0, 5, 7, 127 }) |once| talk.noteSaid(once);
    for (0..talk_mod.max_onces) |once| {
        const wanted = once == 0 or once == 5 or once == 7 or once == 127;
        try expectEqual(wanted, talk.wasSaid(@intCast(once)));
    }
    try std.testing.expectEqualStrings("1a000000000000000000000000000008", talk.said[0..talk.said_len]);
    // A text somebody edited says less, and breaks nothing.
    talk.said[1] = 'z';
    try expect(!talk.wasSaid(5) and talk.wasSaid(0));
    talk.noteSaid(5);
    try expect(talk.wasSaid(5) and !talk.wasSaid(7));
}

test "a line that begins has nobody's answer, and what was said stays" {
    var talk: Talk = .{ .state = .on, .line = 2, .offered = 3, .ready = 1, .time = 4 };
    talk.setFocus(1, 1);
    talk.picked[1] = 1;
    talk.noteSaid(2);
    talk.openLine();
    try expectEqual(@as(i32, 0), talk.offered);
    try expectEqual(@as(i32, 0), talk.ready);
    try expectEqual(@as(f64, 0), talk.time);
    try expectEqual(talk_mod.no_pick, talk.picked[1]);
    try expectEqual(@as(u8, 0), talk.focus_len);
    try expect(talk.wasSaid(2));
    try expectEqual(@as(?usize, 2), talk.current());
    talk.state = .leaving;
    try expectEqual(null, talk.current());
}
