const std = @import("std");
const testing = std.testing;
const input = @import("../scripting/input.zig");
const input_map = @import("input_map.zig");
const control_listen = @import("control_listen.zig");
const player_settings = @import("player_settings.zig");

const Listen = control_listen.Listen;

/// A player's hands on real devices: what a host reports each frame.
const Hands = struct {
    snapshot: input.InputSnapshot = .{},
    feed: input_map.KeyFeed = .{},
    held: input_map.HostInput = .{},

    fn step(self: *Hands, listen: *Listen) control_listen.Answer {
        self.feed.apply(&self.snapshot, &self.held);
        const answer = listen.step(&self.snapshot);
        self.snapshot.endFrame();
        self.held.clear();
        return answer;
    }
};

fn expectHeard(expected: []const u8, sign: i8, answer: control_listen.Answer) !void {
    try testing.expect(answer == .heard);
    try testing.expectEqualStrings(expected, answer.heard.getName());
    try testing.expectEqual(sign, answer.heard.sign);
}

test "the press that opened the page is not the answer, the next one is" {
    var hands: Hands = .{};
    var before: Listen = .{ .device = .keyboard };
    hands.held.add("Return");
    _ = hands.step(&before);
    var listen: Listen = .{ .device = .keyboard };
    hands.held.add("Return");
    try testing.expect(hands.step(&listen) == .waiting);
    try testing.expect(hands.step(&listen) == .waiting);
    hands.held.add("K");
    try expectHeard("K", 1, hands.step(&listen));
}

test "a key with Ctrl is both, and Ctrl alone is itself once it is let go" {
    var hands: Hands = .{};
    var listen: Listen = .{ .device = .keyboard };
    hands.held.add("Left Ctrl");
    try testing.expect(hands.step(&listen) == .waiting);
    hands.held.add("Left Ctrl");
    hands.held.add("S");
    try expectHeard("Left Ctrl+S", 1, hands.step(&listen));

    var alone: Listen = .{ .device = .keyboard };
    var other: Hands = .{};
    other.held.add("Left Shift");
    try testing.expect(other.step(&alone) == .waiting);
    other.held.add("Left Shift");
    try testing.expect(other.step(&alone) == .waiting);
    try expectHeard("Left Shift", 1, other.step(&alone));
}

test "a key whose name has a space is heard by that name" {
    var hands: Hands = .{};
    var listen: Listen = .{ .device = .keyboard };
    hands.held.add("Keypad 1");
    try expectHeard("Keypad 1", 1, hands.step(&listen));
}

test "a stick kept down, which a player with one hand presses with, is no key" {
    for (std.enums.values(player_settings.Device)) |device| {
        var snapshot: input.InputSnapshot = .{};
        var listen: Listen = .{ .device = device };
        try snapshot.setKey("leftstickhold", true);
        try testing.expect(listen.step(&snapshot) == .waiting);
    }
}

test "a stick has to rest before it counts, and the way it is pushed is heard" {
    var hands: Hands = .{};
    var listen: Listen = .{ .device = .pad };
    // Still pushed from walking down to this button.
    hands.held.setAxis("lefty", 1);
    try testing.expect(hands.step(&listen) == .waiting);
    hands.held.setAxis("lefty", 0.1);
    try testing.expect(hands.step(&listen) == .waiting);
    hands.held.setAxis("lefty", -0.9);
    hands.held.setAxis("leftx", 0.65);
    try expectHeard("lefty", -1, hands.step(&listen));

    var trigger: Listen = .{ .device = .pad };
    var other: Hands = .{};
    try testing.expect(other.step(&trigger) == .waiting);
    other.held.setAxis("righttrigger", 0.8);
    try expectHeard("righttrigger", 1, other.step(&trigger));
}

test "each device waits for its own, and the wheel is the mouse's" {
    var hands: Hands = .{};
    var keys: Listen = .{ .device = .keyboard };
    var pad: Listen = .{ .device = .pad };
    hands.held.add("west");
    try testing.expect(hands.step(&keys) == .waiting);
    _ = hands.step(&keys);
    hands.held.add("K");
    try testing.expect(hands.step(&pad) == .waiting);
    _ = hands.step(&pad);
    hands.held.add("west");
    try expectHeard("west", 1, hands.step(&pad));
    hands.held.setAxis("MouseWheel", -1);
    try expectHeard("MouseWheel", -1, hands.step(&keys));
    hands.held.add("Mouse2");
    try expectHeard("Mouse2", 1, hands.step(&keys));
}

test "a finger on the glass gives up, and what it presses is no answer" {
    for ([_][2][]const u8{ .{ "Mouse1", "keyboard" }, .{ "south", "pad" } }) |row| {
        const device = std.meta.stringToEnum(player_settings.Device, row[1]).?;
        var hands: Hands = .{};
        // The tap that opened the wait is still down.
        var before: Listen = .{ .device = device };
        hands.held.add(row[0]);
        hands.held.add("Touch");
        _ = hands.step(&before);
        var listen: Listen = .{ .device = device };
        hands.held.add(row[0]);
        hands.held.add("Touch");
        try testing.expect(hands.step(&listen) == .waiting);
        try testing.expect(hands.step(&listen) == .waiting);
        hands.held.add(row[0]);
        hands.held.add("Touch");
        try testing.expect(hands.step(&listen) == .cancelled);
    }
}

test "Esc, Start and waiting too long give up" {
    for ([_][]const u8{ "Escape", "start" }) |name| {
        for (std.enums.values(player_settings.Device)) |device| {
            var hands: Hands = .{};
            var listen: Listen = .{ .device = device };
            hands.held.add(name);
            try testing.expect(hands.step(&listen) == .cancelled);
        }
    }
    var hands: Hands = .{};
    var listen: Listen = .{ .device = .pad };
    try testing.expectEqual(@as(u8, 10), listen.secondsLeft());
    for (0..control_listen.patience) |_| try testing.expect(hands.step(&listen) == .waiting);
    try testing.expectEqual(@as(u8, 0), listen.secondsLeft());
    try testing.expect(hands.step(&listen) == .cancelled);
}
