const std = @import("std");
const navigation = @import("navigation.zig");
const layout = @import("layout.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Three buttons in a column and one off to the side, which is what a menu
/// with a "back" in the corner looks like.
fn menu() [4]layout.Node {
    return .{
        .{ .entity = 1, .kind = .button, .name = "Play", .focusable = true, .rect = .{ .x = 400, .y = 100, .w = 200, .h = 50 } },
        .{ .entity = 2, .kind = .button, .name = "Options", .focusable = true, .rect = .{ .x = 400, .y = 200, .w = 200, .h = 50 } },
        .{ .entity = 3, .kind = .button, .name = "Quit", .focusable = true, .rect = .{ .x = 400, .y = 300, .w = 200, .h = 50 } },
        .{ .entity = 4, .kind = .button, .name = "Back", .focusable = true, .rect = .{ .x = 40, .y = 200, .w = 120, .h = 50 } },
    };
}

test "the focus starts on the topmost widget" {
    const nodes = menu();
    try expectEqual(@as(u32, 1), navigation.first(&nodes).?);
    // Nothing focusable, nothing focused.
    const empty = [_]layout.Node{.{ .entity = 9, .kind = .text, .rect = .{ .w = 10, .h = 10 } }};
    try expect(navigation.first(&empty) == null);
}

test "down and up walk the column and stop at the ends" {
    const nodes = menu();
    try expectEqual(@as(u32, 2), navigation.move(&nodes, 1, .down).?);
    try expectEqual(@as(u32, 3), navigation.move(&nodes, 2, .down).?);
    // Past the end: nothing, so the focus stays where it is.
    try expect(navigation.move(&nodes, 3, .down) == null);
    try expectEqual(@as(u32, 2), navigation.move(&nodes, 3, .up).?);
    try expect(navigation.move(&nodes, 1, .up) == null);
}

test "a widget straight ahead beats a nearer one off to the side" {
    const nodes = menu();
    // From Play, `down` could reach Options (100 px down, dead ahead) or Back
    // (100 px down but 320 px across). The cross-axis weight settles it.
    try expectEqual(@as(u32, 2), navigation.move(&nodes, 1, .down).?);
    // Sideways from Options reaches Back and nothing else.
    try expectEqual(@as(u32, 4), navigation.move(&nodes, 2, .left).?);
    try expect(navigation.move(&nodes, 2, .right) == null);
}

test "a walk from nowhere lands on the first widget" {
    const nodes = menu();
    try expectEqual(@as(u32, 1), navigation.move(&nodes, 999, .down).?);
}

test "the pointer picks the widget under it, and the topmost of two" {
    var nodes = menu();
    try expectEqual(@as(u32, 2), navigation.hit(&nodes, 500, 220).?);
    try expect(navigation.hit(&nodes, 5, 5) == null);
    // A widget drawn later wins: the list is walked backwards.
    nodes[3].rect = .{ .x = 400, .y = 200, .w = 200, .h = 50 };
    try expectEqual(@as(u32, 4), navigation.hit(&nodes, 500, 220).?);
}

test "a widget that is not focusable is not reachable by any route" {
    var nodes = menu();
    nodes[1].focusable = false;
    try expectEqual(@as(u32, 3), navigation.move(&nodes, 1, .down).?);
    try expect(navigation.hit(&nodes, 500, 220) == null);
    try expect(!navigation.isFocusable(&nodes, 2));
    try expect(navigation.isFocusable(&nodes, 3));
}

test "a held direction steps once, waits, then repeats at a steady rhythm" {
    var repeat = navigation.Repeat{};
    const down_only = [4]bool{ false, true, false, false };
    var steps: u32 = 0;
    var fired_at: [8]u32 = @splat(0);
    const held_frames = navigation.repeat_delay_frames + 2 * navigation.repeat_interval_frames + 1;
    for (1..held_frames + 1) |frame| {
        const fire = repeat.step(down_only);
        try expect(!fire[0] and !fire[2] and !fire[3]);
        if (fire[1]) {
            fired_at[steps] = @intCast(frame);
            steps += 1;
        }
    }
    // Frame 1, then after the delay, then once per interval.
    try expectEqual(@as(u32, 4), steps);
    try expectEqual(@as(u32, 1), fired_at[0]);
    try expectEqual(navigation.repeat_delay_frames + 1, fired_at[1]);
    try expectEqual(navigation.repeat_delay_frames + 1 + navigation.repeat_interval_frames, fired_at[2]);
    // Let go for one frame: the next press is a press again, at once.
    _ = repeat.step(@splat(false));
    try expect(repeat.step(down_only)[1]);
    try expect(!repeat.step(down_only)[1]);
    repeat.reset();
    try expect(repeat.step(down_only)[1]);
}
