const std = @import("std");
const motion = @import("motion.zig");

const punch: motion.Buttons = 1;
const kick: motion.Buttons = 2;

const Letters = struct {
    pub fn buttonBit(_: Letters, letter: u8) ?motion.Buttons {
        return switch (letter) {
            'P' => punch,
            'K' => kick,
            else => null,
        };
    }
};
const buttonOf: Letters = .{};

/// Push `directions` one frame each, then `extra` frames of the last one with
/// `held` on the final frame.
fn feed(buffer: *motion.Buffer, directions: []const motion.Direction, final_buttons: motion.Buttons) void {
    for (directions, 0..) |dir, index| {
        const held: motion.Buttons = if (index + 1 == directions.len) final_buttons else 0;
        buffer.push(dir, held);
    }
}

test "the stick reads as numpad relative to the fighter's facing" {
    try std.testing.expectEqual(@as(motion.Direction, 5), motion.direction(.{}, .right));
    try std.testing.expectEqual(@as(motion.Direction, 6), motion.direction(.{ .right = true }, .right));
    try std.testing.expectEqual(@as(motion.Direction, 4), motion.direction(.{ .right = true }, .left));
    try std.testing.expectEqual(@as(motion.Direction, 6), motion.direction(.{ .left = true }, .left));
    try std.testing.expectEqual(@as(motion.Direction, 3), motion.direction(.{ .down = true, .right = true }, .right));
    try std.testing.expectEqual(@as(motion.Direction, 1), motion.direction(.{ .down = true, .right = true }, .left));
    try std.testing.expectEqual(@as(motion.Direction, 9), motion.direction(.{ .up = true, .right = true }, .right));
    try std.testing.expectEqual(@as(motion.Direction, 2), motion.direction(.{ .down = true }, .left));
}

test "opposite directions cancel (SOCD neutral)" {
    try std.testing.expectEqual(@as(motion.Direction, 5), motion.direction(.{ .left = true, .right = true }, .right));
    try std.testing.expectEqual(@as(motion.Direction, 5), motion.direction(.{ .up = true, .down = true }, .right));
    try std.testing.expectEqual(@as(motion.Direction, 2), motion.direction(.{ .left = true, .right = true, .down = true }, .left));
}

test "the buffer derives pressed and released edges" {
    var buffer: motion.Buffer = .{};
    buffer.push(5, punch);
    try std.testing.expectEqual(punch, buffer.at(0).pressed);
    buffer.push(5, punch | kick);
    try std.testing.expectEqual(kick, buffer.at(0).pressed);
    try std.testing.expectEqual(@as(motion.Buttons, 0), buffer.at(0).released);
    buffer.push(5, kick);
    try std.testing.expectEqual(punch, buffer.at(0).released);
    try std.testing.expectEqual(@as(motion.Buttons, 0), buffer.at(0).pressed);
}

test "the buffer answers neutral past what it recorded and wraps its ring" {
    var buffer: motion.Buffer = .{};
    try std.testing.expectEqual(@as(motion.Direction, 5), buffer.at(0).direction);
    for (0..motion.capacity + 10) |index| buffer.push(@intCast(1 + index % 9), 0);
    // The newest frame is the last pushed; `capacity` back is out of range.
    try std.testing.expectEqual(@as(motion.Direction, @intCast(1 + (motion.capacity + 9) % 9)), buffer.at(0).direction);
    try std.testing.expectEqual(@as(motion.Direction, @intCast(1 + (motion.capacity + 8) % 9)), buffer.at(1).direction);
    try std.testing.expectEqual(@as(motion.Direction, 5), buffer.at(motion.capacity).direction);
}

test "236P matches a clean quarter circle" {
    var buffer: motion.Buffer = .{};
    feed(&buffer, &.{ 5, 2, 3, 6 }, punch);
    try std.testing.expect(motion.matches(&buffer, .{ .steps = &motion.quarter_circle_forward, .buttons = punch }));
    try std.testing.expect(!motion.matches(&buffer, .{ .steps = &motion.quarter_circle_forward, .buttons = kick }));
    try std.testing.expect(!motion.matches(&buffer, .{ .steps = &motion.quarter_circle_back, .buttons = punch }));
}

test "236P tolerates held directions and a late button inside the windows" {
    var buffer: motion.Buffer = .{};
    feed(&buffer, &.{ 2, 2, 2, 3, 3, 6, 6, 6, 5, 5, 5 }, 0);
    buffer.push(5, punch); // four frames of neutral after the 6: inside the press window
    try std.testing.expect(motion.matches(&buffer, .{ .steps = &motion.quarter_circle_forward, .buttons = punch }));
}

test "236P fails when the motion is too slow or the press too late" {
    var slow: motion.Buffer = .{};
    slow.push(2, 0);
    slow.push(3, 0);
    for (0..20) |_| slow.push(5, 0); // 20 frames between 3 and 6: past the 10-frame window
    slow.push(6, punch);
    try std.testing.expect(!motion.matches(&slow, .{ .steps = &motion.quarter_circle_forward, .buttons = punch }));

    var late: motion.Buffer = .{};
    feed(&late, &.{ 2, 3, 6 }, 0);
    for (0..12) |_| late.push(5, 0);
    late.push(5, punch);
    try std.testing.expect(!motion.matches(&late, .{ .steps = &motion.quarter_circle_forward, .buttons = punch }));
}

test "a command needs the button on the newest frame, not a held one" {
    var buffer: motion.Buffer = .{};
    feed(&buffer, &.{ 2, 3, 6 }, punch);
    buffer.push(6, punch); // still held: no new press
    try std.testing.expect(!motion.matches(&buffer, .{ .steps = &motion.quarter_circle_forward, .buttons = punch }));
}

test "negative edge completes a command on the release" {
    // Punch pressed early and held through the motion, let go on the 6.
    var held: motion.Buffer = .{};
    held.push(5, punch);
    held.push(2, punch);
    held.push(3, punch);
    held.push(6, 0); // released on the 6
    try std.testing.expect(motion.matches(&held, .{ .steps = &motion.quarter_circle_forward, .buttons = punch, .negative_edge = true }));
    try std.testing.expect(!motion.matches(&held, .{ .steps = &motion.quarter_circle_forward, .buttons = punch }));
}

test "623 is told apart from 236 by order" {
    var buffer: motion.Buffer = .{};
    feed(&buffer, &.{ 5, 6, 2, 3 }, punch);
    try std.testing.expect(motion.matches(&buffer, .{ .steps = &motion.dragon_punch, .buttons = punch }));
    try std.testing.expect(!motion.matches(&buffer, .{ .steps = &motion.quarter_circle_forward, .buttons = punch }));
}

test "a charge needs its direction held long enough" {
    var charged: motion.Buffer = .{};
    for (0..45) |_| charged.push(4, 0);
    charged.push(6, punch);
    try std.testing.expect(motion.matches(&charged, .{ .steps = &motion.charge_back_forward, .buttons = punch }));

    var short: motion.Buffer = .{};
    for (0..30) |_| short.push(4, 0);
    short.push(6, punch);
    try std.testing.expect(!motion.matches(&short, .{ .steps = &motion.charge_back_forward, .buttons = punch }));

    // Down-back charges as back too.
    var crouching: motion.Buffer = .{};
    for (0..20) |_| crouching.push(4, 0);
    for (0..25) |_| crouching.push(1, 0);
    crouching.push(6, punch);
    try std.testing.expect(motion.matches(&crouching, .{ .steps = &motion.charge_back_forward, .buttons = punch }));
}

test "a young buffer never matches frames that were not recorded" {
    var buffer: motion.Buffer = .{};
    buffer.push(5, punch);
    // A 5-only step would otherwise be found in the neutral padding.
    const neutral_first = [_]motion.Step{ .{ .directions = motion.bit(5) }, .{ .directions = motion.bit(5) } };
    try std.testing.expect(!motion.matches(&buffer, .{ .steps = &neutral_first, .buttons = punch }));
}

test "notation parses into steps and buttons" {
    var steps: [8]motion.Step = undefined;
    const qcf = try motion.parse("236P", &steps, buttonOf);
    try std.testing.expectEqual(@as(usize, 3), qcf.steps.len);
    try std.testing.expectEqual(motion.bit(2), qcf.steps[0].directions);
    try std.testing.expectEqual(motion.bit(6), qcf.steps[2].directions);
    try std.testing.expectEqual(punch, qcf.buttons);

    const plain = try motion.parse("5K", &steps, buttonOf);
    try std.testing.expectEqual(@as(usize, 0), plain.steps.len);
    try std.testing.expectEqual(kick, plain.buttons);

    const charge = try motion.parse("[4]6P", &steps, buttonOf);
    try std.testing.expectEqual(@as(usize, 2), charge.steps.len);
    try std.testing.expectEqual(@as(u8, 40), charge.steps[0].min_hold);
    try std.testing.expect(charge.steps[0].directions & motion.bit(1) != 0);

    const both = try motion.parse("214~PK", &steps, buttonOf);
    try std.testing.expect(both.negative_edge);
    try std.testing.expectEqual(punch | kick, both.buttons);

    try std.testing.expectError(error.BadCommand, motion.parse("236", &steps, buttonOf));
    try std.testing.expectError(error.BadCommand, motion.parse("236X", &steps, buttonOf));
    try std.testing.expectError(error.BadCommand, motion.parse("[4P", &steps, buttonOf));
    var two: [2]motion.Step = undefined;
    try std.testing.expectError(error.TooManySteps, motion.parse("41236P", &two, buttonOf));
}

test "a parsed command matches like the built-in one" {
    var steps: [8]motion.Step = undefined;
    const command = try motion.parse("41236K", &steps, buttonOf);
    var buffer: motion.Buffer = .{};
    feed(&buffer, &.{ 5, 4, 1, 2, 3, 6 }, kick);
    try std.testing.expect(motion.matches(&buffer, command));
    try std.testing.expect(motion.matches(&buffer, .{ .steps = &motion.half_circle_forward, .buttons = kick }));
}

test "a press inside the leniency still comes out, once" {
    var buffer: motion.Buffer = .{};
    feed(&buffer, &.{ 2, 3, 6 }, punch);
    buffer.push(6, punch);
    buffer.push(5, 0);
    const command: motion.Command = .{ .steps = &motion.quarter_circle_forward, .buttons = punch };
    try std.testing.expect(!motion.matches(&buffer, command));
    try std.testing.expectEqual(@as(?usize, 2), motion.find(&buffer, command, 4));
    try std.testing.expectEqual(@as(?usize, null), motion.find(&buffer, command, 1));
    buffer.consume(2);
    try std.testing.expectEqual(@as(?usize, null), motion.find(&buffer, command, 4));
    // A fresh press after the spent one counts again.
    buffer.push(2, 0);
    buffer.push(3, 0);
    buffer.push(6, punch);
    try std.testing.expectEqual(@as(?usize, 0), motion.find(&buffer, command, 4));
}

test "two buttons together need both held and one new" {
    var steps: [8]motion.Step = undefined;
    const throw = try motion.parse("PK", &steps, buttonOf);
    try std.testing.expect(throw.all_buttons);
    var buffer: motion.Buffer = .{};
    buffer.push(5, punch);
    try std.testing.expect(!motion.matches(&buffer, throw));
    buffer.push(5, punch | kick);
    try std.testing.expect(motion.matches(&buffer, throw));
}

test "a command normal reads the direction on the press frame, down as its row" {
    var steps: [8]motion.Step = undefined;
    const crouch_kick = try motion.parse("2K", &steps, buttonOf);
    var down_forward: motion.Buffer = .{};
    down_forward.push(3, kick);
    try std.testing.expect(motion.matches(&down_forward, crouch_kick));
    var released_down: motion.Buffer = .{};
    released_down.push(2, 0);
    released_down.push(5, kick);
    try std.testing.expect(!motion.matches(&released_down, crouch_kick));

    var forward_steps: [8]motion.Step = undefined;
    const forward_kick = try motion.parse("6K", &forward_steps, buttonOf);
    var diagonal: motion.Buffer = .{};
    diagonal.push(3, kick);
    try std.testing.expect(!motion.matches(&diagonal, forward_kick));
}
