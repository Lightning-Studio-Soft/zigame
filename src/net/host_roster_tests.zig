//! Tests for `host_roster.zig`: what the host holds for what a client has.
const std = @import("std");
const description = @import("description.zig");
const roster = @import("roster.zig");
const EntityRef = @import("../ecs/entity_ref.zig").EntityRef;
const HostRoster = @import("host_roster.zig").HostRoster;
const World = @import("../ecs/world.zig").World;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

fn written(parts: []EntityRef, bytes: []u8) description.Written {
    return .{ .bytes = bytes, .parts = parts, .left_out = false };
}

test "a client has what it was told of, and has it here once it says so" {
    var has = HostRoster.init(allocator);
    defer has.deinit();
    try has.fromScene(.{ .entity = 4, .born = 40 }, &.{});
    try expect(has.has(4) and has.isHere(4));
    const world = World.init(allocator);

    var text = "a thing".*;
    var parts = [_]EntityRef{ .{ .entity = 21, .born = 900 }, .{ .entity = 22, .born = 901 } };
    const told = written(&parts, &text);
    try has.want(20, false);
    try expect(!has.has(20));
    try has.spawn(.{ .entity = 20, .born = 200 }, &told, 50, false);
    has.wanted.clearRetainingCapacity();
    try has.spawn(.{ .entity = 30, .born = 300 }, &written(&.{}, &text), 50, false);
    try expect(has.has(20) and !has.isHere(20) and has.has(30) and !has.isHere(30));
    try expectEqual(@as(usize, 3), has.count());
    // Its parts are there with it, told from others on the same ids.
    try expect(has.hasPart(21, 900) and has.hasPart(22, 901));
    try expect(!has.hasPart(21, 899) and !has.hasPart(20, 900));

    has.heard(0);
    try expect(!has.isHere(20));
    has.heard(1);
    try expect(has.isHere(20) and !has.isHere(30));
    has.heard(2);
    try expect(has.isHere(30));

    // Gone, and with it its parts; the one after it on its id is another.
    try has.gone(&world, 20, 60);
    try expect(!has.has(20) and !has.hasPart(21, 900));
    try has.spawn(.{ .entity = 20, .born = 200 }, &written(&.{}, &text), 60, false);
    has.heard(3);
    try expect(!has.isHere(20));
    has.heard(4);
    try expect(has.isHere(20));
}

test "an id a client names is the thing it was told of, there or gone, and else nobody" {
    var has = HostRoster.init(allocator);
    defer has.deinit();
    const world = World.init(allocator);
    try has.fromScene(.{ .entity = 4, .born = 40 }, &.{});
    try expectEqual(EntityRef{ .entity = 4, .born = 40 }, has.meant(4, 0).?);
    try expect(has.meant(4, 1) == null);
    try has.keepOut(9);
    try expect(has.meant(9, 0) == null and has.meant(9, 1) == null);

    var text = "a thing".*;
    var parts = [_]EntityRef{.{ .entity = 21, .born = 900 }};
    try has.spawn(.{ .entity = 20, .born = 200 }, &written(&parts, &text), 50, false);
    try expectEqual(EntityRef{ .entity = 20, .born = 200 }, has.meant(20, 1).?);
    try expectEqual(EntityRef{ .entity = 21, .born = 900 }, has.meant(21, 1).?);
    // It asks about the one it has, by the entry that told it: never by a guess.
    try expect(has.meant(20, 0) == null and has.meant(21, 0) == null and has.meant(20, 2) == null);

    // Another on its id: what is on its way is about the first.
    try has.gone(&world, 20, 60);
    try has.spawn(.{ .entity = 20, .born = 777 }, &written(&.{}, &text), 60, false);
    try expectEqual(EntityRef{ .entity = 20, .born = 200 }, has.meant(20, 1).?);
    try expectEqual(EntityRef{ .entity = 20, .born = 777 }, has.meant(20, 3).?);
}

test "what a client does not have is not told gone, and what is kept from it can come later" {
    var has = HostRoster.init(allocator);
    defer has.deinit();
    const world = World.init(allocator);
    try has.keepOut(9);
    try has.want(10, false);
    try has.gone(&world, 9, 5);
    try has.gone(&world, 10, 5);
    try expectEqual(@as(u32, 0), has.teller.count);
    try expectEqual(@as(usize, 0), has.wanted.items.len);
    try expect(!has.out.contains(9));

    try has.fromScene(.{ .entity = 11, .born = 110 }, &.{});
    try has.left(11, 6);
    try expectEqual(@as(u32, 1), has.teller.count);
    try expect(!has.has(11) and has.out.contains(11));
    try has.want(11, true);
    try expect(!has.out.contains(11) and has.wanted.items[0].back);
}

test "of a thing that goes a client is told which of its parts stay, and has those on" {
    var has = HostRoster.init(allocator);
    defer has.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    var parts: [3]EntityRef = undefined;
    for (&parts) |*part| part.* = .of(&world, try world.createEntity());
    var text = "a thing".*;
    const Case = struct { goes: usize, stays: std.meta.Tag(roster.Stays) };
    // All of them are there; then one is gone and its id is another's; then all.
    for ([_]Case{ .{ .goes = 0, .stays = .all }, .{ .goes = 1, .stays = .these }, .{ .goes = 3, .stays = .none } }) |case| {
        const told = try allocator.dupe(EntityRef, &parts);
        defer allocator.free(told);
        try has.spawn(.{ .entity = 20, .born = 200 }, &written(told, &text), 50, false);
        for (parts[0..case.goes]) |part| {
            if (part.isAlive(&world)) world.destroyEntity(part.entity);
        }
        if (case.goes == 1) try expectEqual(parts[0].entity, try world.createEntity());
        try has.gone(&world, 20, 60);
        for (parts, 0..) |part, index| try expectEqual(index >= case.goes, has.hasPart(part.entity, part.born));

        var listener = roster.Listener.init(allocator);
        defer listener.deinit();
        const message = has.teller.front(1 << 16);
        try listener.take(message);
        var last: ?roster.Entry = null;
        while (try listener.next()) |entry| last = entry;
        const stays = last.?.what.gone.stays;
        try expectEqual(case.stays, std.meta.activeTag(stays));
        if (stays == .these) try std.testing.expectEqualSlices(u32, &.{ parts[1].entity, parts[2].entity }, stays.these);
    }
}

test "what it is told is paid for, and what costs more than there is makes the next ones wait" {
    var has = HostRoster.init(allocator);
    defer has.deinit();
    var prng = std.Random.DefaultPrng.init(1);
    var noise: [3000]u8 = undefined;
    prng.random().bytes(&noise);
    has.allowance = 750;
    try has.spawn(.{ .entity = 1, .born = 10 }, &written(&.{}, &noise), 1, false);
    try expect(has.allowance < -2200 and has.spent > 3000);
    try expectEqual(has.teller.unsent(), has.spent);
    const before = has.spent;
    const world = World.init(allocator);
    try has.gone(&world, 1, 2);
    try expectEqual(before + 2, has.spent);
    try expect(has.spent <= roster.max_description);
}
