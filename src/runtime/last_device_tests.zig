const std = @import("std");
const testing = std.testing;
const action_shape = @import("action_shape.zig");
const input = @import("../scripting/input.zig");
const last_device = @import("last_device.zig");

const Kind = last_device.Kind;

test "the device a player presses something on is the one in their hands" {
    var snapshot: input.InputSnapshot = .{};
    var last: last_device.LastDevice = .{};
    try testing.expect(!last.step(&snapshot));
    try snapshot.setKey("south", true);
    try testing.expect(last.step(&snapshot));
    try testing.expectEqual(Kind.pad, last.kind);
    snapshot.endFrame();
    try testing.expect(!last.step(&snapshot));
    try snapshot.setKey("W", true);
    try testing.expect(last.step(&snapshot));
    try testing.expectEqual(Kind.keyboard, last.kind);
}

test "a stick kept down is still the controller's, not a key" {
    var snapshot: input.InputSnapshot = .{};
    var last: last_device.LastDevice = .{};
    try snapshot.setKey("leftstick", true);
    try testing.expect(last.step(&snapshot));
    for (&action_shape.held_sticks) |*row| {
        snapshot.endFrame();
        try snapshot.setKey(row.name, true);
        try testing.expect(!last.step(&snapshot));
        try testing.expectEqual(Kind.pad, last.kind);
    }
}

test "a finger is the glass, whatever the button under it sends, until something else is picked up" {
    var snapshot: input.InputSnapshot = .{};
    var last: last_device.LastDevice = .{};
    // The button drawn for the jump sends a controller's, a tap the mouse's.
    for ([_][]const u8{ "south", "Mouse1" }) |sent| {
        last = .{};
        try snapshot.setKey(sent, true);
        try snapshot.setKey(last_device.touch_key, true);
        try snapshot.setAxis("leftx", 0.9);
        try testing.expect(last.step(&snapshot));
        try testing.expectEqual(Kind.touch, last.kind);
        snapshot.endFrame();
        try snapshot.setKey(sent, false);
        try snapshot.setKey(last_device.touch_key, false);
        try snapshot.setAxis("leftx", 0);
        // Let go: it is still what they play on, and the pointer that stays
        // where the finger was is no mouse.
        try testing.expect(!last.step(&snapshot));
        snapshot.endFrame();
        try testing.expect(!last.step(&snapshot));
        try testing.expectEqual(Kind.touch, last.kind);
    }
    try snapshot.setKey("east", true);
    try testing.expect(last.step(&snapshot));
    try testing.expectEqual(Kind.pad, last.kind);
}

test "a stick at rest and a nudged mouse are nobody's hands" {
    var snapshot: input.InputSnapshot = .{};
    var last: last_device.LastDevice = .{};
    try snapshot.setAxis("leftx", 0.2);
    try testing.expect(!last.step(&snapshot));
    try snapshot.setAxis("leftx", -0.8);
    try testing.expect(last.step(&snapshot));
    try snapshot.setAxis("leftx", 0);
    try snapshot.setAxis("MouseX", 300);
    try testing.expect(!last.step(&snapshot));
    try snapshot.setAxis("MouseX", 310);
    try testing.expect(!last.step(&snapshot));
    try snapshot.setAxis("MouseX", 330);
    try testing.expect(last.step(&snapshot));
    try testing.expectEqual(Kind.keyboard, last.kind);
}
