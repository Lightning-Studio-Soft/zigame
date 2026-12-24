//! Tests for the light of a controller (`runtime/pad_light.zig`).
const std = @import("std");
const pad_light = @import("pad_light.zig");

const Ask = pad_light.Ask;
const Color = pad_light.Color;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "a colour is six digits and comes back as it was" {
    var buffer: [7]u8 = undefined;
    for ([_][]const u8{ "#000000", "#ff3300", "#2b7bff" }) |text| {
        try std.testing.expectEqualStrings(text, pad_light.write(pad_light.parse(text).?, &buffer));
    }
    try expectEqual(@as(?Color, .{ 0xAB, 0xCD, 0xEF }), pad_light.parse("#ABCDEF"));
    for ([_][]const u8{ "", "#", "red", "#fff", "ff3300", "#ff33000", "#ff330g", "#ff33 0", "#+f+f+f" }) |wrong| {
        errdefer std.debug.print("{s}\n", .{wrong});
        try expectEqual(@as(?Color, null), pad_light.parse(wrong));
    }
}

test "a row asks for a colour, for a colour that is over in a moment, or for the player's own" {
    try expectEqual(@as(?Ask, .{ .color = .{ 255, 51, 0 } }), pad_light.parseAsk("#ff3300"));
    try expectEqual(@as(?Ask, .{ .color = .{ 255, 51, 0 }, .seconds = 0.3 }), pad_light.parseAsk(" #ff3300 , 0.3 "));
    try expectEqual(@as(?Ask, .{}), pad_light.parseAsk(""));
    for ([_][]const u8{ "red", ", 0.3", "#ff3300, soon", "#ff3300, -1", "#ff3300, 61", "#ff3300, nan", "#ff3300, inf", "#ff3300, 1, 2" }) |wrong| {
        errdefer std.debug.print("{s}\n", .{wrong});
        try expectEqual(@as(?Ask, null), pad_light.parseAsk(wrong));
    }
}

test "a flash is over after its time and shows what was there before it" {
    var light: pad_light.Light = .{};
    try expect(light.isPlain());
    light.ask(.{ .color = .{ 0, 255, 0 } });
    light.ask(.{ .color = .{ 255, 0, 0 }, .seconds = 0.1 });
    for (0..6) |_| {
        try expectEqual(@as(?Color, .{ 255, 0, 0 }), light.now());
        light.step(1.0 / 60.0);
    }
    try expectEqual(@as(?Color, .{ 0, 255, 0 }), light.now());
    // Another steady one ends a flash, and nothing at all is the player's own.
    light.ask(.{ .color = .{ 1, 1, 1 }, .seconds = 5 });
    light.ask(.{ .color = .{ 2, 2, 2 } });
    try expectEqual(@as(?Color, .{ 2, 2, 2 }), light.now());
    light.ask(.{});
    try expect(light.isPlain());
}

test "a project gives up to eight players a colour each" {
    var colors: pad_light.Colors = .{};
    try expectEqual(@as(?Color, null), colors.of(1));
    try expect(colors.add("#2b7bff"));
    try expect(!colors.add("blue"));
    try expect(colors.add("#ff4030"));
    try expectEqual(@as(?Color, .{ 0xff, 0x40, 0x30 }), colors.of(2));
    try expectEqual(@as(?Color, null), colors.of(3));
    try expectEqual(@as(?Color, null), colors.of(0));
    for (2..pad_light.max_colors) |_| try expect(colors.add("#000000"));
    try expect(!colors.add("#000000"));
    try expectEqual(@as(u8, 8), colors.count);
}
