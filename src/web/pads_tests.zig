const std = @import("std");
const pads = @import("pads.zig");
const input_map = @import("../runtime/input_map.zig");
const action_map = @import("../runtime/action_map.zig");
const button_names = @import("../runtime/button_names.zig");
const haptics = @import("../runtime/haptics.zig");

test "every button name a browser pad reports is one the input map knows" {
    for (pads.standard_buttons) |name| {
        if (name) |button| try std.testing.expect(action_map.isKnownButton(button));
    }
}

test "every button the engine knows can be pressed from a browser pad, but the paddles no browser tells of" {
    for (action_map.gamepad_buttons) |known| {
        var found = false;
        for ([_]pads.Maker{ .xbox, .playstation }) |maker| {
            for (0..32) |bit| {
                var held = input_map.HostInput{};
                (pads.Report{ .buttons = @as(u32, 1) << @intCast(bit), .maker = maker }).collect(&held);
                found = found or held.contains(known);
            }
        }
        if (found == std.mem.startsWith(u8, known, "paddle")) {
            std.debug.print("\"{s}\" from a browser pad: {}\n", .{ known, found });
            return error.TestUnexpectedResult;
        }
    }
}

test "the button after the standard ones is the touchpad on a PlayStation controller, the share button on others" {
    const cases = [_]struct { pads.Maker, []const u8 }{ .{ .playstation, "touchpad" }, .{ .xbox, "misc1" }, .{ .nintendo, "misc1" }, .{ .unknown, "misc1" } };
    for (cases) |case| {
        var desk = pads.Desk{};
        desk.about[1].maker = case[0];
        // The page reports buttons; who made it was told before.
        desk.report(1, .{ .buttons = 1 << 17 });
        var held = input_map.HostInput{};
        desk.reports[1].?.collect(&held);
        try std.testing.expectEqual(@as(usize, 1), held.count);
        try std.testing.expect(held.contains(case[1]));
    }
}

test "a controller is called by its maker, and that is what the prompts go by" {
    const cases = [_]struct { u32, []const u8, button_names.Family }{
        .{ 0, "Controller 3", .xbox },
        .{ 1, "Xbox Controller 3", .xbox },
        .{ 2, "PlayStation Controller 3", .playstation },
        .{ 3, "Nintendo Controller 3", .nintendo },
        .{ 4, "Steam Deck Controller 3", .deck },
        // A page newer than this module may know another.
        .{ 9, "Controller 3", .xbox },
    };
    for (cases) |case| {
        var desk = pads.Desk{};
        desk.about[2] = .of(case[0], 0);
        desk.report(2, .{});
        desk.begin();
        var buffer: [haptics.max_name_len + 1]u8 = undefined;
        const name = pads.device(&desk).name(0, &buffer);
        try std.testing.expectEqualStrings(case[1], name);
        try std.testing.expectEqual(case[2], button_names.familyOfName(name));
    }
}

test "a rumble waits for the page, which takes it once; a controller without motors says it has none" {
    var desk = pads.Desk{};
    desk.about[0] = .of(1, 1);
    desk.about[3] = .of(2, 0);
    desk.report(0, .{});
    desk.report(3, .{});
    desk.begin();
    desk.end();
    const device = pads.device(&desk);
    // Plugged in until the next frame begins, though it has been used.
    try std.testing.expectEqual(@as(usize, 2), device.count());

    try std.testing.expect(device.rumbleAt(0, .{ .low = std.math.maxInt(u16), .high = 0, .left = 0, .right = 0, .duration_ms = 250 }));
    try std.testing.expect(!device.rumbleAt(1, .{ .low = 1000, .duration_ms = 250 }));
    try std.testing.expect(!device.rumbleAt(2, .{ .low = 1000, .duration_ms = 250 }));
    const taken = desk.takeRumble(0).?;
    try std.testing.expectEqual(pads.Rumble{ .low = 1, .seconds = 0.25 }, taken);
    try std.testing.expect(desk.takeRumble(0) == null);
    try std.testing.expect(desk.takeRumble(3) == null);
    try std.testing.expect(desk.takeRumble(pads.touch_pad) == null);

    // Not reported again: it is gone, and nothing reaches it.
    desk.begin();
    try std.testing.expectEqual(@as(usize, 0), device.count());
    try std.testing.expect(!device.rumbleAt(0, .{ .low = 1000, .duration_ms = 250 }));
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
