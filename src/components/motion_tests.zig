const std = @import("std");
const motion = @import("motion.zig");

const Motion = motion.Motion;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "components.motion: a row that says no more fades in over a quarter of a second" {
    const move = motion.Move{};
    try expectEqual(motion.On.show, move.on);
    try expectEqual(motion.Kind.fade, move.kind);
    try expectEqual(@as(f32, 0.25), move.seconds);
    try expectEqual(@as(f32, 0), move.amountOf());
}

test "components.motion: every kind has its own measure, and what is written goes before it" {
    const Kind = motion.Kind;
    for (std.enums.values(Kind)) |kind| {
        const move = motion.Move{ .kind = kind };
        const amount = move.amountOf();
        switch (kind) {
            .fade, .count => try expectEqual(@as(f32, 0), amount),
            .grow, .blink => try expect(amount > 0 and amount < 1),
            .pulse => try expect(amount > 1),
            .slide, .shake => try expect(move.byOf()[0] != 0 or move.byOf()[1] != 0),
        }
        try expectEqual(kind == .pulse or kind == .blink or kind == .shake, kind.comesBack());
    }
    const written = motion.Move{ .kind = .slide, .amount = 0, .by = .{ -300, 0, 0, 0 } };
    try expectEqual([2]f32{ -300, 0 }, written.byOf());
    try expectEqual(@as(f32, 0), written.amountOf());
}

test "components.motion: a widget has as many as fit, and says when there is no more room" {
    var made = Motion{};
    for (0..motion.max_moves) |_| try expect(made.add(.{ .on = .hover, .kind = .grow }));
    try expect(!made.add(.{}));
    try expectEqual(motion.max_moves, made.getMoves().len);
    try expect(made.has(.hover) and !made.has(.show));
    // A count a file made up reads no further than there are rows.
    made.move_count = 200;
    try expectEqual(motion.max_moves, made.getMoves().len);
}

test "components.motion: what it waits for and what it watches are lines of their own" {
    var move = motion.Move{ .on = .fall, .kind = .shake };
    move.setWhen("{health} < 25");
    move.setOf("{health}");
    try std.testing.expectEqualStrings("{health} < 25", move.getWhen());
    try std.testing.expectEqualStrings("{health}", move.getOf());
    // Everything an author sets has a tooltip of its own.
    for (motion.rows[0].fields) |field| try expect(field.tooltip.len > 20);
}
