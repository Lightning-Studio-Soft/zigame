//! The window's side of typing: `src/runtime/typing_host.zig`. No window here: what
//! of it is a decision.
const std = @import("std");
const sdl3 = @import("sdl3");
const input_map = @import("input_map.zig");
const typing_host = @import("typing_host.zig");

const testing = std.testing;

fn keyWith(key: sdl3.keycode.Keycode, mod: sdl3.keycode.KeyModifier) sdl3.events.Keyboard {
    return .{ .common = .{ .timestamp = 0 }, .id = null, .scancode = .v, .key = key, .mod = mod, .raw = 0, .down = true, .repeat = false };
}

test "runtime.typing_host: Ctrl+V, Cmd+V and Shift+Insert paste, and AltGr+V types" {
    try testing.expect(typing_host.isPaste(keyWith(.v, .{ .left_control = true })));
    try testing.expect(typing_host.isPaste(keyWith(.v, .{ .right_gui = true })));
    try testing.expect(typing_host.isPaste(keyWith(.insert, .{ .left_shift = true })));
    try testing.expect(!typing_host.isPaste(keyWith(.v, .{})));
    try testing.expect(!typing_host.isPaste(keyWith(.v, .{ .left_control = true, .right_alt = true })));
    try testing.expect(!typing_host.isPaste(keyWith(.insert, .{})));
    try testing.expect(!typing_host.isPaste(keyWith(.c, .{ .left_control = true })));
}

test "runtime.typing_host: the caret is told in the window's own units" {
    // A desktop at 175 %: 1,920 pixels are 1,097 units.
    try testing.expectEqual([4]i32{ 200, 100, 1, 20 }, typing_host.inWindow(.{ .x = 350, .y = 175, .w = 2, .h = 35 }, .{ 1920, 1080 }, .{ 1097, 617 }));
    try testing.expectEqual([4]i32{ 10, 20, 2, 30 }, typing_host.inWindow(.{ .x = 10, .y = 20, .w = 2, .h = 30 }, .{ 0, 0 }, .{ 0, 0 }));
}

test "runtime.typing_host: Ctrl and a letter is the letter written on the key" {
    const French = struct {
        fn written(name: []const u8) ?u8 {
            return switch (name[0]) {
                'Q' => 'A',
                'A' => 'Q',
                'W' => 'Z',
                'Z' => 'W',
                ';' => 'M',
                ',' => null,
                else => name[0],
            };
        }
    };
    var held = input_map.HostInput{};
    held.add("Q");
    held.add("Left Shift");
    typing_host.spell(&held, French.written);
    try testing.expect(held.contains("Q"));
    held.add("Left Ctrl");
    held.add(",");
    typing_host.spell(&held, French.written);
    try testing.expect(held.contains("A") and !held.contains("Q"));
    try testing.expect(held.contains("Left Shift") and held.contains("Left Ctrl") and held.contains(","));
}
