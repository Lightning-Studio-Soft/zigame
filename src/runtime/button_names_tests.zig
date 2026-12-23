const std = @import("std");
const testing = std.testing;
const action_map = @import("action_map.zig");
const button_names = @import("button_names.zig");
const player_options = @import("player_options.zig");
const player_settings = @import("player_settings.zig");

const Family = button_names.Family;

fn expectSaid(expected: []const u8, device: player_settings.Device, input: []const u8, family: Family) !void {
    const binding = player_settings.readInput(device, input).?;
    var buffer: [96]u8 = undefined;
    try testing.expectEqualStrings(expected, button_names.say(&binding, family, .{}, &buffer));
}

test "the same button has the name its maker prints on it" {
    try expectSaid("A", .pad, "south", .xbox);
    try expectSaid("Cross", .pad, "south", .playstation);
    try expectSaid("B", .pad, "south", .nintendo);
    try expectSaid("A", .pad, "south", .deck);
    try expectSaid("LT", .pad, "lefttrigger", .xbox);
    try expectSaid("L2", .pad, "lefttrigger", .playstation);
    try expectSaid("ZL", .pad, "lefttrigger", .nintendo);
    try expectSaid("Options", .pad, "start", .playstation);
    try expectSaid("Plus", .pad, "start", .nintendo);
}

test "a key says what is printed on it, a mouse button what a hand does" {
    try expectSaid("Enter", .keyboard, "Return", .keyboard);
    try expectSaid("Ctrl + S", .keyboard, "Left Ctrl+S", .keyboard);
    try expectSaid("Left click", .keyboard, "Mouse1", .keyboard);
    try expectSaid("Left arrow", .keyboard, "Left", .keyboard);
    try expectSaid("Ö", .keyboard, "Ö", .keyboard);
    try expectSaid("Num +", .keyboard, "Keypad +", .keyboard);
}

test "a stick says which way it is pushed" {
    try expectSaid("Left stick up", .pad, "-lefty", .xbox);
    try expectSaid("Left stick down", .pad, "lefty", .xbox);
    try expectSaid("Right stick left", .pad, "-rightx", .playstation);
    try expectSaid("LB + A", .pad, "leftshoulder+south", .xbox);
}

test "turning the controller is no button, and says so" {
    for ([_][]const u8{ "gyrox", "GyroY" }) |name| {
        const look = button_names.lookOf(name, name[0] == 'G', .playstation, .{});
        try testing.expectEqualStrings("Tilt", look.word);
        try testing.expectEqualStrings("Tilt", look.legend);
        try testing.expect(look.shape != .key);
        try testing.expectEqual(look, button_names.wholeStick(name, .{}).?);
        // It is a setting of the player's own, and no input a control is given.
        try testing.expect(player_settings.readInput(.pad, name) == null);
    }
}

test "every button of a controller has a picture and a word on every make" {
    for (action_map.gamepad_buttons ++ [_][]const u8{ "lefttrigger", "righttrigger" }) |name| {
        for (std.enums.values(Family)) |family| {
            if (!family.isPad()) continue;
            const look = button_names.lookOf(name, false, family, .{});
            try testing.expect(look.shape != .key);
            try testing.expect(look.word.len != 0);
            // Letters or a drawing, never both and never neither.
            // Letters or a sign; a small button has its name beside the sign.
            try testing.expect((look.legend.len != 0) != (look.mark != .none) or look.shape == .small);
        }
    }
}

test "a game says a button's name in its own language" {
    const french = struct {
        fn lookup(_: ?*const anyopaque, key: []const u8) ?[]const u8 {
            if (std.mem.eql(u8, key, "buttons.enter")) return "Entrée";
            if (std.mem.eql(u8, key, "buttons.left_stick_up")) return "Stick gauche haut";
            return null;
        }
    };
    const words: player_options.Words = .{ .lookup = french.lookup };
    try testing.expectEqualStrings("Entrée", button_names.lookOf("Return", false, .keyboard, words).legend);
    try testing.expectEqualStrings("Stick gauche haut", button_names.lookOf("lefty", true, .xbox, words).word);
    // What is only letters is the same everywhere.
    try testing.expectEqualStrings("LB", button_names.lookOf("leftshoulder", false, .xbox, words).word);
}

test "a prompt shows what is printed on this person's key, where the map names its place" {
    var prints: button_names.Prints = .{};
    prints.set("W", 'Z');
    prints.set("q", 'A');
    prints.set(";", 'M');
    prints.set(";", 0xd6);
    // Not what is on a key: its digit stays, a word is no letter, and an
    // accent alone, a space or a control character says nothing.
    prints.set("1", '&');
    prints.set("Space", 'X');
    prints.set("E", 0x301);
    prints.set("R", ' ');
    prints.set("T", 0x7);
    prints.set("Y", 0x1f600);
    const Keyboard = struct {
        fn printed(ctx: ?*const anyopaque, name: []const u8) ?[]const u8 {
            const own: *const button_names.Prints = @ptrCast(@alignCast(ctx.?));
            return own.of(name);
        }
    };
    const words: player_options.Words = .{ .ctx = &prints, .printed = Keyboard.printed };
    const shown = [_][2][]const u8{ .{ "W", "Z" }, .{ "w", "Z" }, .{ "Q", "A" }, .{ ";", "Ö" }, .{ "1", "1" }, .{ "Space", "Space" }, .{ "E", "E" }, .{ "R", "R" }, .{ "T", "T" }, .{ "Y", "Y" }, .{ "D", "D" } };
    for (shown) |row| {
        const look = button_names.lookOf(row[0], false, .keyboard, words);
        try testing.expectEqualStrings(row[1], look.legend);
        try testing.expectEqualStrings(row[1], look.word);
    }
    // However many a page tells, there is room for a keyboard and no more.
    for (0x21..0x7f) |name| prints.set(&.{@as(u8, @intCast(name))}, 'x');
    try testing.expect(prints.count <= button_names.Prints.max_rows);
}

test "a controller's own name says whose buttons it has" {
    try testing.expectEqual(Family.playstation, button_names.familyOfName("DualSense Wireless Controller"));
    try testing.expectEqual(Family.playstation, button_names.familyOfName("PS4 Controller"));
    try testing.expectEqual(Family.playstation, button_names.familyOfName("Wireless Controller"));
    try testing.expectEqual(Family.nintendo, button_names.familyOfName("Nintendo Switch Pro Controller"));
    try testing.expectEqual(Family.deck, button_names.familyOfName("Steam Deck Controller"));
    try testing.expectEqual(Family.xbox, button_names.familyOfName("Xbox Wireless Controller"));
    try testing.expectEqual(Family.xbox, button_names.familyOfName("8BitDo Ultimate"));
}

test "a picture read back out of a line has the words of the button it was made for" {
    const names = [_][]const u8{ "south", "east", "back", "start", "guide", "leftstick", "leftshoulder", "righttrigger", "dpup", "dpleft", "Mouse1", "Mouse3", "Space", "Return", "Up", "G" };
    for (names) |name| {
        for (std.enums.values(button_names.Family)) |family| {
            const look = button_names.lookOf(name, false, family, .{});
            errdefer std.debug.print("{s} on {t}\n", .{ name, family });
            try testing.expectEqualStrings(look.word, button_names.wordOf(look.shape, look.mark, look.legend, .{}));
        }
    }
    for ([_][]const u8{ "leftx", "lefty", "rightx", "righty", "MouseWheel" }) |name| {
        for ([_]bool{ false, true }) |negative| {
            const look = button_names.lookOf(name, negative, .xbox, .{});
            try testing.expectEqualStrings(look.word, button_names.wordOf(look.shape, look.mark, look.legend, .{}));
        }
    }
    for ([_][2][]const u8{ .{ "righty", "Right stick" }, .{ "MouseDX", "Mouse" }, .{ "mousedy", "Mouse" }, .{ "MouseWheel", "Mouse wheel" } }) |row| {
        const whole = button_names.wholeStick(row[0], .{}).?;
        try testing.expectEqualStrings(row[1], whole.word);
        try testing.expectEqualStrings(row[1], button_names.wordOf(whole.shape, whole.mark, whole.legend, .{}));
    }
    try testing.expect(button_names.wholeStick("lefttrigger", .{}) == null);
}
