const std = @import("std");
const done_once = @import("done_once.zig");
const EntityRef = @import("../ecs/entity_ref.zig").EntityRef;

const DoneOnce = done_once.DoneOnce;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const gun = EntityRef{ .entity = 4, .born = 11 };
const lever = EntityRef{ .entity = 5, .born = 12 };
const plate = EntityRef{ .entity = 6, .born = 13 };
const coin = EntityRef{ .entity = 7, .born = 14 };
const bullet = EntityRef{ .entity = 8, .born = 90 };
/// Ticks between two shots of the gun.
const period: u64 = 12;

/// Somebody at the lever: their key, and whether they stand in its box.
const Hand = struct {
    down: bool = true,
    inside: bool = true,

    fn call(ctx: *anyopaque, _: u8, _: EntityRef, inside: bool) bool {
        const self: *const Hand = @ptrCast(@alignCast(ctx));
        return self.down and (self.inside or !inside);
    }

    fn hook(self: *Hand) DoneOnce.Pulling {
        return .{ .ctx = self, .call = call };
    }
};

test "a gun nobody asks for is the host's rule's to fire, and one that is asked for is left to its player's machine" {
    var once = DoneOnce.init(std.testing.allocator);
    defer once.deinit();
    for ([_]u64{ 100, 112, 124 }) |tick| {
        try expect(once.isToDo(.shot, 2, gun, tick));
        once.byRule(.shot, 2, gun, tick, period, bullet);
    }
    // Asked for at 136, so the next is left to them, for eight ticks.
    try expect(once.isReady(2, gun, 136, period));
    once.byAction(.shot, 2, gun, 136, period);
    try expect(!once.isReady(2, gun, 147, period));
    for (148..148 + done_once.patience) |tick| try expect(!once.isToDo(.shot, 2, gun, tick));
    try expect(once.isToDo(.shot, 2, gun, 156));
    once.byRule(.shot, 2, gun, 156, period, null);
    try expect(once.isToDo(.shot, 2, gun, 168));
    // Another player's gun, and another thing on its id, are nothing to do with it.
    once.byAction(.shot, 2, gun, 168, period);
    try expect(once.isToDo(.shot, 3, gun, 169));
    try expect(once.isToDo(.shot, 2, .{ .entity = gun.entity, .born = 99 }, 169));
}

test "a shot the host's rule fired first is the action's that comes for it, once, and the gun keeps that player's time" {
    var once = DoneOnce.init(std.testing.allocator);
    defer once.deinit();
    once.byRule(.shot, 2, gun, 100, period, bullet);
    try expect(once.claim(.shot, 3, gun, 100, period) == null);
    try expect(once.claim(.shot, 2, gun, 112, period) == null);
    const claimed = once.claim(.shot, 2, gun, 104, period).?;
    try expectEqual(@as(?EntityRef, bullet), claimed.made);
    try expect(once.claim(.shot, 2, gun, 104, period) == null);
    try expect(!once.isReady(2, gun, 115, period));
    try expect(once.isReady(2, gun, 116, period));
    // They ask, so the next is left to them.
    try expect(!once.isToDo(.shot, 2, gun, 112));
}

test "one press pulls a lever once, whether the host's rule or the action is first" {
    var once = DoneOnce.init(std.testing.allocator);
    defer once.deinit();
    var hand = Hand{};
    // The rule first: the word of it comes two ticks later, and once more.
    try expect(once.isToDo(.pull, 2, lever, 100));
    once.byRule(.pull, 2, lever, 100, 0, null);
    once.begin(101, hand.hook());
    try expect(once.claim(.pull, 2, lever, 100, 0) != null);
    try expect(once.claim(.pull, 2, lever, 101, 0) != null);
    // Up at 105 and down again: the next pull, which the action does first.
    hand.down = false;
    once.begin(105, hand.hook());
    hand.down = true;
    try expect(once.claim(.pull, 2, lever, 104, 0) != null);
    // With the key up in 105 nobody pulls in it, whatever their machine says.
    try expect(once.claim(.pull, 2, lever, 105, 0) != null);
    try expect(once.claim(.pull, 2, lever, 106, 0) == null);
    once.byAction(.pull, 2, lever, 106, 0);
    try expect(!once.isToDo(.pull, 2, lever, 106));
    // A word of the first press that comes this late is still of that one.
    try expect(once.claim(.pull, 2, lever, 103, 0) != null);
}

test "who walks up to a lever with its key down pulls it when they get there, once, and again when they come back" {
    var once = DoneOnce.init(std.testing.allocator);
    defer once.deinit();
    // On their own screen they are in its box three ticks before the host has them there.
    var hand = Hand{ .inside = false };
    once.byAction(.pull, 2, lever, 100, 0);
    for (101..103) |tick| once.begin(tick, hand.hook());
    hand.inside = true;
    once.begin(103, hand.hook());
    try expect(!once.isToDo(.pull, 2, lever, 103));
    // Out of the box with the key down, and in again: the rule counts that.
    hand.inside = false;
    once.begin(110, hand.hook());
    hand.inside = true;
    once.begin(115, hand.hook());
    try expect(once.isToDo(.pull, 2, lever, 115));
}

test "one arrival works a plate once, whoever saw it first" {
    var once = DoneOnce.init(std.testing.allocator);
    defer once.deinit();
    // The action first: the host has them there four ticks later.
    try expect(once.claim(.step, 2, plate, 100, 0) == null);
    once.byAction(.step, 2, plate, 100, 0);
    // Asked again and again meanwhile it is still that one.
    for (101..104) |tick| try expect(once.claim(.step, 2, plate, tick, 0) != null);
    try expect(!once.isToDo(.step, 2, plate, 104));
    // The next arrival is another.
    try expect(once.isToDo(.step, 2, plate, 140));
    once.byRule(.step, 2, plate, 140, 0, null);
    try expect(once.claim(.step, 2, plate, 143, 0) != null);
    try expect(once.claim(.step, 2, plate, 160, 0) == null);
    // Somebody an action told of who never arrives is not waited for long.
    once.byAction(.step, 2, plate, 160, 0);
    try expect(once.isToDo(.step, 2, plate, 160 + done_once.arrival_ticks + 1));
}

test "a coin the host's rule gave is theirs when they ask, and the next coin on its id is another" {
    var once = DoneOnce.init(std.testing.allocator);
    defer once.deinit();
    once.byRule(.take, 2, coin, 100, 0, null);
    try expect(once.claim(.take, 3, coin, 101, 0) == null);
    try expect(once.claim(.take, 2, .{ .entity = coin.entity, .born = 50 }, 101, 0) == null);
    try expect(once.claim(.take, 2, coin, 101, 0) != null);
}

test "what was done is forgotten after a while, and with the player" {
    var once = DoneOnce.init(std.testing.allocator);
    defer once.deinit();
    var hand = Hand{ .down = false };
    once.byRule(.take, 2, coin, 100, 0, null);
    once.byAction(.shot, 2, gun, 100, 600);
    once.byRule(.take, 3, coin, 100, 0, null);
    once.forget(3);
    try expectEqual(@as(usize, 2), once.doings.items.len);
    once.begin(220, hand.hook());
    try expectEqual(@as(usize, 2), once.doings.items.len);
    // A slow gun's last shot is known for as long as it takes to load.
    once.begin(221, hand.hook());
    try expectEqual(@as(usize, 1), once.doings.items.len);
    try expect(!once.isReady(2, gun, 699, 600));
}
