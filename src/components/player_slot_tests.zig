//! `PlayerSlot`: its default, its range, and the descriptor it exposes.
const std = @import("std");
const player_slot = @import("player_slot.zig");
const field_access = @import("../ecs/field_access.zig");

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
