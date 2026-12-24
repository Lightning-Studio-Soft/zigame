//! `PlayerSlot`: its default, its range, and the descriptor it exposes.
const std = @import("std");
const player_slot = @import("player_slot.zig");
const field_access = @import("../ecs/field_access.zig");
const CharacterBody = @import("character_body.zig").CharacterBody;
const World = @import("../ecs/world.zig").World;

const PlayerSlot = player_slot.PlayerSlot;

test "PlayerSlot defaults to player 1 and exposes one ranged field" {
    const value = PlayerSlot{};
    try std.testing.expectEqual(@as(u8, 1), value.slot);
    try std.testing.expectEqual(@as(usize, 1), player_slot.meta.fields.len);
    const descriptor = &player_slot.meta.fields[0];
    try std.testing.expectEqualStrings("slot", descriptor.name);
    try std.testing.expectEqual(@as(f64, 1), descriptor.min);
    try std.testing.expectEqual(@as(f64, 16), descriptor.max);
    try std.testing.expect(!descriptor.signed);
}

test "the slot is read and written through its descriptor" {
    var value = PlayerSlot{ .slot = 3 };
    const bytes: [*]u8 = @ptrCast(&value);
    const descriptor = &player_slot.meta.fields[0];
    try std.testing.expectEqual(@as(i64, 3), field_access.readInt(bytes, descriptor));
    try field_access.writeInt(bytes, descriptor, 7);
    try std.testing.expectEqual(@as(u8, 7), value.slot);
}

test "a player is the one of theirs that walks or steers, else the oldest" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    // The second player's chest and flag, who they are, and one more of them.
    var made: [5]u32 = undefined;
    for ([_]u8{ 2, 2, 1, 2, 2 }, &made) |slot, *entity| {
        entity.* = try world.createEntity();
        try world.setComponent(entity.*, PlayerSlot, .{ .slot = slot });
    }
    const expectEqual = std.testing.expectEqual;
    try expectEqual(made[0], player_slot.playerOf(&world, 2).?);
    for (made[2..]) |walks| try world.setComponent(walks, CharacterBody, .{});
    try expectEqual(made[2], player_slot.playerOf(&world, 1).?);
    try expectEqual(made[3], player_slot.playerOf(&world, 2).?);
    world.destroyEntity(made[3]);
    try expectEqual(made[4], player_slot.playerOf(&world, 2).?);
    for ([_]u8{ 0, 3 }) |nobody| try std.testing.expect(player_slot.playerOf(&world, nobody) == null);
}
