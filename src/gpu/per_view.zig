//! **What a renderer remembers from one frame of a view to the next.** Two halves
//! of a split screen, or a scene and its preview, are drawn in turns by the same
//! renderer, and what one of them saw last says nothing about the other.
const std = @import("std");
const air = @import("air.zig");

/// The name of a picture taken by itself, which is no view of the window's.
pub const picture: u32 = std.math.maxInt(u32) - 1;

/// One `T` for each view drawn lately. The one not drawn for longest makes room.
pub fn PerView(comptime T: type) type {
    return struct {
        slots: [air.max_views + 1]Slot = @splat(.{}),
        turn: u64 = 0,

        const Self = @This();
        const Slot = struct { view: u32 = 0, used: u64 = 0, value: ?T = null };

        /// Keep `now` for `view`, and hand back what was kept for it before.
        pub fn swap(self: *Self, view: u32, now: T) ?T {
            self.turn += 1;
            var place = &self.slots[0];
            for (&self.slots) |*slot| {
                if (slot.value != null and slot.view == view) {
                    // Read before the slot is written: it is where `now` goes.
                    const before = slot.value;
                    slot.value = now;
                    slot.used = self.turn;
                    return before;
                }
                if (slot.used < place.used) place = slot;
            }
            place.* = .{ .view = view, .used = self.turn, .value = now };
            return null;
        }
    };
}

test "per view: each view gets its own back, and the one not drawn for longest makes room" {
    var kept: PerView(u32) = .{};
    try std.testing.expectEqual(@as(?u32, null), kept.swap(0, 10));
    try std.testing.expectEqual(@as(?u32, null), kept.swap(1, 20));
    try std.testing.expectEqual(@as(?u32, 10), kept.swap(0, 11));
    try std.testing.expectEqual(@as(?u32, 20), kept.swap(1, 21));
    for (2..kept.slots.len) |view| _ = kept.swap(@intCast(view), 0);
    // One more than there is room for: view 0 goes.
    try std.testing.expectEqual(@as(?u32, null), kept.swap(9, 90));
    try std.testing.expectEqual(@as(?u32, 21), kept.swap(1, 22));
    try std.testing.expectEqual(@as(?u32, null), kept.swap(0, 12));
}
