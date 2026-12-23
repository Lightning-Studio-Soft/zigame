//! Tests for colours some eyes cannot tell apart (`runtime/color_vision.zig`).
const std = @import("std");
const color_vision = @import("color_vision.zig");
const player_options = @import("player_options.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// What a game uses for "good" and "bad", and what each kind of eye makes one
/// colour of: about as bright as each other, and the hue the only difference.
const pairs = [_]struct { kind: color_vision.Kind, first: [3]u8, second: [3]u8 }{
    .{ .kind = .deutan, .first = .{ 190, 110, 60 }, .second = .{ 110, 145, 50 } },
    .{ .kind = .protan, .first = .{ 215, 90, 60 }, .second = .{ 95, 125, 55 } },
    .{ .kind = .tritan, .first = .{ 70, 130, 200 }, .second = .{ 60, 145, 130 } },
};

test "two colours those eyes cannot tell apart are told apart after the player's own change" {
    for (pairs) |pair| {
        const plain = color_vision.difference(pair.first, pair.second);
        const seen = color_vision.differenceSeen(pair.kind, &color_vision.unchanged, pair.first, pair.second);
        const mode: color_vision.Mode = switch (pair.kind) {
            .protan => .protan,
            .deutan => .deutan,
            .tritan => .tritan,
        };
        const helped = color_vision.differenceSeen(pair.kind, &color_vision.correction(mode, 1), pair.first, pair.second);
        std.testing.expect(plain > 30 and seen < 12 and helped > seen * 2 and helped > 15) catch |err| {
            std.debug.print("{t}: {d:.1} apart, {d:.1} to those eyes, {d:.1} with the change\n", .{ pair.kind, plain, seen, helped });
            return err;
        };
    }
}

test "off is unchanged to the bit, and so is a strength of nothing" {
    try expect(color_vision.isUnchanged(&color_vision.correction(.off, 1)));
    try expect(color_vision.isUnchanged(&color_vision.correction(.deutan, 0)));
    try expect(color_vision.isUnchanged(&color_vision.correction(.deutan, std.math.nan(f32))));
    try expect(!color_vision.isUnchanged(&color_vision.correction(.deutan, 0.1)));
    var picture = [_]u8{ 12, 200, 77, 128, 0, 255, 1, 255 };
    const before = picture;
    color_vision.throughPicture(&color_vision.correction(.off, 1), &picture);
    try std.testing.expectEqualSlices(u8, &before, &picture);
    color_vision.throughPicture(&color_vision.correction(.contrast, 1), &picture);
    try expect(!std.mem.eql(u8, &before, &picture));
    try expectEqual(@as(u8, 128), picture[3]);
}

test "greys stay greys, and white stays white, whatever the change" {
    for ([_]color_vision.Mode{ .protan, .deutan, .tritan }) |mode| {
        const matrix = color_vision.correction(mode, 1);
        for ([_]u8{ 0, 40, 128, 200, 255 }) |level| {
            const out = color_vision.throughBytes(&matrix, .{ level, level, level });
            for (out) |channel| try expect(@abs(@as(i16, channel) - level) <= 2);
        }
    }
    const contrast = color_vision.correction(.contrast, 1);
    try expectEqual([3]u8{ 255, 255, 255 }, color_vision.throughBytes(&contrast, .{ 255, 255, 255 }));
    // Dark goes darker and light lighter, about the middle.
    try expect(color_vision.throughBytes(&contrast, .{ 90, 90, 90 })[0] < 80);
    try expect(color_vision.throughBytes(&contrast, .{ 180, 180, 180 })[0] > 190);
}

test "the option's choices are these modes, in this order" {
    const choices = player_options.Option.colors.info().kind.choice;
    const modes = std.enums.values(color_vision.Mode);
    try expectEqual(modes.len, choices.len);
    for (modes, choices) |mode, choice| try std.testing.expectEqualStrings(@tagName(mode), choice.word);
}

test "words are read best in black on white, and not at all in their own colour" {
    try std.testing.expectApproxEqAbs(@as(f32, 21), color_vision.contrast(.{ 0, 0, 0 }, .{ 255, 255, 255 }), 0.01);
    try std.testing.expectEqual(@as(f32, 1), color_vision.contrast(.{ 90, 12, 200 }, .{ 90, 12, 200 }));
    // The grey the guideline names as the lightest on white that will do.
    try std.testing.expectApproxEqAbs(@as(f32, 4.54), color_vision.contrast(.{ 118, 118, 118 }, .{ 255, 255, 255 }), 0.01);
}

test "a byte comes back from linear light as it went in" {
    for (0..256) |level| {
        const byte: u8 = @intCast(level);
        try expectEqual([3]u8{ byte, byte, byte }, color_vision.throughBytes(&color_vision.unchanged, .{ byte, byte, byte }));
    }
}
