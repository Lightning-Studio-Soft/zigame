const std = @import("std");
const pads = @import("pads.zig");
const input_map = @import("../runtime/input_map.zig");
const action_map = @import("../runtime/action_map.zig");

test "every button name a browser pad reports is one the input map knows" {
    for (pads.standard_buttons) |name| {
        if (name) |button| try std.testing.expect(action_map.isKnownButton(button));
    }
}

test "every button the engine knows can be pressed from a browser pad" {
    for (action_map.gamepad_buttons) |known| {
        var found = false;
        for (pads.standard_buttons) |name| {
            if (name) |button| found = found or std.mem.eql(u8, button, known);
        }
        if (!found) {
            std.debug.print("no Standard Gamepad button reports \"{s}\"\n", .{known});
            return error.TestUnexpectedResult;
        }
    }
}

test "a report becomes the same held names and axes an SDL controller gives" {
    var held = input_map.HostInput{};
    const report = pads.Report{
        // south (0), start (9), dpright (15), and both trigger bits (6, 7).
        .buttons = (1 << 0) | (1 << 9) | (1 << 15) | (1 << 6) | (1 << 7),
        .left_x = 0.75,
        .left_y = -1,
        .right_trigger = 0.5,
    };
    report.collect(&held);
    try std.testing.expect(held.contains("south"));
    try std.testing.expect(held.contains("start"));
    try std.testing.expect(held.contains("dpright"));
    // The triggers are axes, never buttons.
    try std.testing.expectEqual(@as(usize, 3), held.count);
    try std.testing.expectEqual(@as(f32, 0.75), held.axis("leftx"));
    try std.testing.expectEqual(@as(f32, -1), held.axis("lefty"));
    try std.testing.expectEqual(@as(f32, 0.5), held.axis("righttrigger"));
    try std.testing.expectEqual(@as(f32, 0), held.axis("rightx"));
}

test "a resting stick reports nothing, and a broken one cannot report NaN" {
    var held = input_map.HostInput{};
    const report = pads.Report{ .left_x = 0.01, .left_y = std.math.nan(f32), .right_x = 3 };
    report.collect(&held);
    try std.testing.expectEqual(@as(usize, 0), held.count);
    // Below the noise floor and NaN both vanish; 3 is clamped to a full push.
    try std.testing.expectEqual(@as(usize, 1), held.axis_count);
    try std.testing.expectEqual(@as(f32, 1), held.axis("rightx"));
}

test "two pads on one stick: the larger push wins, as with two SDL pads" {
    var held = input_map.HostInput{};
    (pads.Report{ .left_x = 0.3 }).collect(&held);
    (pads.Report{ .left_x = -0.9 }).collect(&held);
    try std.testing.expectEqual(@as(f32, -0.9), held.axis("leftx"));
}
