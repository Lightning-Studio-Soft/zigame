//! Whose controller is whose, with no controller: the devices are a table the
//! test plugs and unplugs (`Desk`), so the rules hold on a machine with real
//! ones in it.
const std = @import("std");
const local_players = @import("local_players.zig");
const haptics = @import("haptics.zig");
const input_map = @import("input_map.zig");

const Controllers = local_players.Controllers;
const OtherPlayers = local_players.OtherPlayers;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A desk with controllers on it. Each plugging-in is a new handle; the key is
/// the controller's own.
const Desk = struct {
    const Pad = struct { key: u64, handle: u64, name: []const u8 };

    pads: [12]Pad = undefined,
    count: usize = 0,
    handles: u64 = 100,

    fn plug(self: *Desk, key: u64, name: []const u8) void {
        self.handles += 1;
        self.pads[self.count] = .{ .key = key, .handle = self.handles, .name = name };
        self.count += 1;
    }

    fn unplug(self: *Desk, key: u64) void {
        for (self.pads[0..self.count], 0..) |pad, index| {
            if (pad.key != key) continue;
            for (index..self.count - 1) |at| self.pads[at] = self.pads[at + 1];
            self.count -= 1;
            return;
        }
        unreachable;
    }

    fn device(self: *Desk) haptics.Device {
        return .{ .ctx = self, .vtable = &.{ .count = countFn, .name = nameFn, .rumble = rumbleFn, .id = idFn } };
    }

    fn from(ctx: *anyopaque) *Desk {
        return @ptrCast(@alignCast(ctx));
    }
    fn countFn(ctx: *anyopaque) usize {
        return from(ctx).count;
    }
    fn nameFn(ctx: *anyopaque, index: usize, buffer: []u8) []const u8 {
        const text = from(ctx).pads[index].name;
        @memcpy(buffer[0..text.len], text);
        return buffer[0..text.len];
    }
    fn rumbleFn(_: *anyopaque, _: usize, _: haptics.Motors) bool {
        return true;
    }
    fn idFn(ctx: *anyopaque, index: usize) haptics.DeviceId {
        const pad = from(ctx).pads[index];
        return .{ .handle = pad.handle, .key = pad.key };
    }
};

/// Each row's player, 0 for nobody.
fn expectPlayers(controllers: *const Controllers, wanted: []const u8) !void {
    var buffer: [local_players.max_controllers]u8 = undefined;
    for (controllers.slice(), 0..) |row, index| buffer[index] = row.player;
    try std.testing.expectEqualSlices(u8, wanted, buffer[0..controllers.count]);
}

/// Press something on controller `number` and let it go.
fn touch(controllers: *Controllers, number: usize) void {
    var pad = input_map.HostInput{};
    var first = input_map.HostInput{};
    var others = OtherPlayers{};
    controllers.deliver(number, &pad, &first, &others, false);
    pad.add("south");
    controllers.deliver(number, &pad, &first, &others, false);
}

test "a one-player game: every controller is player 1" {
    var desk = Desk{};
    var controllers = Controllers{};
    desk.plug(1, "Xbox Pad");
    desk.plug(2, "DualSense");
    controllers.sync(desk.device());
    try expectPlayers(&controllers, &.{ 1, 1 });
    try std.testing.expectEqualStrings("DualSense", controllers.slice()[1].name());

    // …so both reach the set the keyboard fills, the larger push winning.
    var first = input_map.HostInput{};
    var others = OtherPlayers{};
    var pad = input_map.HostInput{};
    pad.add("south");
    pad.setAxis("leftx", 0.3);
    controllers.deliver(1, &pad, &first, &others, false);
    pad.clear();
    pad.setAxis("leftx", -0.9);
    controllers.deliver(2, &pad, &first, &others, false);
    try expect(first.contains("south"));
    try expectEqual(@as(f32, -0.9), first.axis("leftx"));
    for (&others.held) |*held| try expectEqual(@as(usize, 0), held.count + held.axis_count);
    // One player has nobody to move a controller to.
    try expect(!controllers.move(2, 2));
}

test "two controllers, two players: each drives its own, and a third drives nobody" {
    var desk = Desk{};
    var controllers = Controllers{};
    desk.plug(1, "A");
    desk.plug(2, "B");
    desk.plug(3, "C");
    controllers.sync(desk.device());
    controllers.setPlayers(2);
    try expectPlayers(&controllers, &.{ 1, 2, 0 });

    var first = input_map.HostInput{};
    var others = OtherPlayers{};
    const buttons = [_][]const u8{ "dpleft", "dpright", "south" };
    for (buttons, 1..) |button, number| {
        var pad = input_map.HostInput{};
        controllers.deliver(number, &pad, &first, &others, false);
        pad.add(button);
        controllers.deliver(number, &pad, &first, &others, false);
    }
    try expect(first.contains("dpleft"));
    try expectEqual(@as(usize, 1), first.count);
    try expect(others.heldBy(2).?.contains("dpright"));
    try expectEqual(@as(usize, 1), others.heldBy(2).?.count);

    // Four players and the spare one plays; one player again, all are player 1.
    controllers.setPlayers(3);
    try expectPlayers(&controllers, &.{ 1, 2, 3 });
    controllers.setPlayers(1);
    try expectPlayers(&controllers, &.{ 1, 1, 1 });
}

test "one controller, two players: the keyboard is player 1 and the controller player 2" {
    var desk = Desk{};
    var controllers = Controllers{};
    controllers.setPlayers(2);
    desk.plug(1, "A");
    controllers.sync(desk.device());
    try expectPlayers(&controllers, &.{2});

    // Nobody has touched it: the second one to arrive deals them again.
    desk.plug(2, "B");
    controllers.sync(desk.device());
    try expectPlayers(&controllers, &.{ 1, 2 });
}

test "a controller plugged in mid-game takes the first free player and moves nobody" {
    var desk = Desk{};
    var controllers = Controllers{};
    controllers.setPlayers(2);
    desk.plug(1, "A");
    controllers.sync(desk.device());
    touch(&controllers, 1);
    desk.plug(2, "B");
    controllers.sync(desk.device());
    // Player 1 had only the keyboard; now it has both.
    try expectPlayers(&controllers, &.{ 2, 1 });
}

test "unplugged and plugged back in, a controller keeps its player" {
    var desk = Desk{};
    var controllers = Controllers{};
    desk.plug(1, "A");
    desk.plug(2, "B");
    controllers.sync(desk.device());
    controllers.setPlayers(2);
    touch(&controllers, 1);

    desk.unplug(1);
    controllers.sync(desk.device());
    try expect(!controllers.slice()[0].connected);
    try expect(controllers.slice()[1].connected);
    try expect(!controllers.drives(1));
    // B is the host's first device now, and still controller 2, player 2.
    try expectPlayers(&controllers, &.{ 1, 2 });
    try expectEqual(@as(?usize, 2), controllers.numberOf(desk.pads[0].handle));

    desk.plug(1, "A");
    controllers.sync(desk.device());
    try expectPlayers(&controllers, &.{ 1, 2 });
    try expect(controllers.slice()[0].connected);
    try expectEqual(@as(usize, 2), controllers.count);
}

test "another controller takes the place of the one that left" {
    var desk = Desk{};
    var controllers = Controllers{};
    desk.plug(1, "A");
    desk.plug(2, "B");
    controllers.sync(desk.device());
    controllers.setPlayers(2);
    touch(&controllers, 1);
    // A's battery dies; the person picks up C.
    desk.unplug(1);
    controllers.sync(desk.device());
    desk.plug(3, "C");
    controllers.sync(desk.device());
    try expectPlayers(&controllers, &.{ 0, 2, 1 });
    // A comes back charged: everybody has one.
    desk.plug(1, "A");
    controllers.sync(desk.device());
    try expectPlayers(&controllers, &.{ 0, 2, 1 });
    try expect(controllers.slice()[0].connected);
}

test "a controller moved to another player stays there, plugged out and in" {
    var desk = Desk{};
    var controllers = Controllers{};
    desk.plug(1, "A");
    desk.plug(2, "B");
    controllers.sync(desk.device());
    controllers.setPlayers(2);
    try expect(controllers.move(1, 2));
    try expect(controllers.move(2, 1));
    try expectPlayers(&controllers, &.{ 2, 1 });
    // The same number again is not a new deal (a scene script asks every time).
    controllers.setPlayers(2);
    try expectPlayers(&controllers, &.{ 2, 1 });

    desk.unplug(1);
    controllers.sync(desk.device());
    desk.plug(1, "A");
    controllers.sync(desk.device());
    try expectPlayers(&controllers, &.{ 2, 1 });

    try expect(controllers.move(1, 0));
    try expectPlayers(&controllers, &.{ 0, 1 });
    try expect(!controllers.move(3, 1));
    try expect(!controllers.move(0, 1));
    try expect(!controllers.move(1, 3));
}

test "the button that chose Two players is not the second player's first press" {
    var desk = Desk{};
    var controllers = Controllers{};
    desk.plug(1, "A");
    controllers.sync(desk.device());
    var pad = input_map.HostInput{};
    pad.add("south");
    var first = input_map.HostInput{};
    var others = OtherPlayers{};
    controllers.deliver(1, &pad, &first, &others, false);
    try expect(first.contains("south"));

    // The menu answers the press: from here the pad is player 2.
    controllers.setPlayers(2);
    for (0..3) |_| {
        first.clear();
        others.clear();
        controllers.deliver(1, &pad, &first, &others, false);
        try expectEqual(@as(usize, 0), first.count + others.heldBy(2).?.count);
    }
    pad.clear();
    controllers.deliver(1, &pad, &first, &others, false);
    pad.add("south");
    controllers.deliver(1, &pad, &first, &others, false);
    try expect(others.heldBy(2).?.contains("south"));
    try expectEqual(@as(usize, 0), first.count);
}

test "in a network match every controller is the local player's" {
    var desk = Desk{};
    var controllers = Controllers{};
    desk.plug(1, "A");
    desk.plug(2, "B");
    controllers.sync(desk.device());
    controllers.setPlayers(2);
    var pad = input_map.HostInput{};
    pad.add("south");
    var first = input_map.HostInput{};
    var others = OtherPlayers{};
    controllers.deliver(2, &pad, &first, &others, true);
    try expect(first.contains("south"));
    try expectEqual(@as(usize, 0), others.heldBy(2).?.count);
}

test "more controllers than there is room for are left out, and a place that frees up is used" {
    var desk = Desk{};
    var controllers = Controllers{};
    for (1..10) |key| desk.plug(key, "Pad");
    controllers.sync(desk.device());
    try expectEqual(local_players.max_controllers, controllers.count);
    desk.unplug(2);
    controllers.sync(desk.device());
    try expectEqual(local_players.max_controllers, controllers.count);
    for (controllers.slice()) |row| try expect(row.connected);
    try expectEqual(@as(u64, 9), controllers.slice()[1].id.key);
}

test "a long name is cut between letters" {
    var controllers = Controllers{};
    _ = controllers.plugIn(.{}, "Manette de jeu sans fil équipée é");
    try expectEqual(@as(usize, 30), controllers.slice()[0].name().len);
    _ = controllers.plugIn(.{}, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaé");
    try expect(std.unicode.utf8ValidateSlice(controllers.slice()[1].name()));
    try expectEqual(@as(usize, 30), controllers.slice()[1].name().len);
}

test "no order of plugging, unplugging, moving and choosing players breaks the table" {
    var prng = std.Random.DefaultPrng.init(0x9ad5);
    const random = prng.random();
    var desk = Desk{};
    var controllers = Controllers{};
    var here: [10]bool = @splat(false);
    for (0..4000) |_| {
        const key = random.uintLessThan(usize, here.len);
        switch (random.uintLessThan(u8, 8)) {
            0 => controllers.setPlayers(random.int(u8)),
            1 => _ = controllers.move(random.uintLessThan(usize, 12), random.uintLessThan(u8, 12)),
            2 => touch(&controllers, random.uintLessThan(usize, 10)),
            else => {
                here[key] = !here[key];
                if (here[key]) desk.plug(key + 1, "Pad") else desk.unplug(key + 1);
                controllers.sync(desk.device());
            },
        }
        try expect(controllers.players >= 1 and controllers.players <= local_players.max_players);
        for (controllers.slice()) |row| {
            try expect(row.player <= controllers.players);
            if (controllers.players == 1) try expectEqual(@as(u8, 1), row.player);
        }
    }
}

test "a rumble reaches the controllers of the player it names, and player 1's when it names nobody" {
    var pads = haptics.RecordingDevice{ .names = &.{ "A", "B", "C" } };
    var controllers = Controllers{};
    const Got = struct {
        fn of(table: *const Controllers, device: *haptics.RecordingDevice, request: haptics.Rumble, local: ?u8) ![]const u8 {
            device.clear();
            const delivery = table.rumble(device.device(), request, local);
            try expectEqual(device.call_count, delivery.delivered);
            const Static = struct {
                var text: [8]u8 = undefined;
            };
            for (device.slice(), 0..) |call, index| Static.text[index] = 'A' + @as(u8, @intCast(call.index));
            return Static.text[0..device.call_count];
        }
    };
    const expectText = std.testing.expectEqualStrings;
    // One player: everyone's, before a host has ever listed them and after.
    try expectText("ABC", try Got.of(&controllers, &pads, .{}, null));
    controllers.sync(pads.device());
    try expectText("ABC", try Got.of(&controllers, &pads, .{}, null));
    try expectText("B", try Got.of(&controllers, &pads, .{ .pad = 2 }, null));
    try expectText("", try Got.of(&controllers, &pads, .{ .player = 2 }, null));

    controllers.setPlayers(2);
    try expectText("A", try Got.of(&controllers, &pads, .{}, null));
    try expectText("A", try Got.of(&controllers, &pads, .{ .player = 1 }, null));
    try expectText("B", try Got.of(&controllers, &pads, .{ .player = 2 }, null));
    try expectText("C", try Got.of(&controllers, &pads, .{ .pad = 3 }, null));

    // A leaves: the numbers stay theirs, and player 1 has none to rumble.
    pads.names = &.{ "B", "C" };
    controllers.sync(pads.device());
    try expectText("", try Got.of(&controllers, &pads, .{}, null));
    try expectText("A", try Got.of(&controllers, &pads, .{ .pad = 2 }, null));
    try expectText("", try Got.of(&controllers, &pads, .{ .pad = 1 }, null));

    // In a match they are all the local player's, whichever that is.
    try expectText("AB", try Got.of(&controllers, &pads, .{}, 2));
    try expectText("AB", try Got.of(&controllers, &pads, .{ .player = 2 }, 2));
    try expectText("", try Got.of(&controllers, &pads, .{ .player = 1 }, 2));
}
