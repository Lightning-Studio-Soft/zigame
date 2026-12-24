//! Where a window goes when a hand takes it (docs/UI.md -> "Windows a player arranges").
const std = @import("std");
const windows = @import("windows.zig");

const Box = windows.Box;
const Grip = windows.Grip;
const Limits = windows.Limits;
const Place = windows.Place;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const full = Limits{ .room = .{ 1920, 1080 }, .least = .{ 200, 120 } };
const bag = Box{ .at = .{ 1300, 200 }, .size = .{ 500, 600 } };

fn expectBox(expected: Box, found: Box) !void {
    for (0..2) |axis| {
        try std.testing.expectApproxEqAbs(expected.at[axis], found.at[axis], 0.01);
        try std.testing.expectApproxEqAbs(expected.size[axis], found.size[axis], 0.01);
    }
}

test "ui.windows: one nobody touched is where its file has it, outside the screen or not" {
    const outside = Box{ .at = .{ -3000, 5000 }, .size = .{ 10, 10 } };
    try expectEqual(outside, windows.boxOf(outside, .{}, &full));
    try expectEqual(outside, windows.boxOf(outside, .{ .is_locked = true }, &full));
    try expect((Place{}).isAsWritten());
    try expect(!(Place{ .is_locked = true }).isAsWritten());
}

test "ui.windows: it is dragged where the hand goes, and written down as how far that is from its own place" {
    const moved = windows.dragged(bag, .{}, .{ -400, 90 }, &full, &.{}, 8);
    try expectBox(.{ .at = .{ 900, 290 }, .size = bag.size }, moved);
    const place = windows.placeOf(bag, moved, .{}, .{});
    try expectEqual(Place{ .offset = .{ -400, 90 } }, place);
    try expectBox(moved, windows.boxOf(bag, place, &full));
    // On a wider screen, where its file has it further right, it goes along.
    const wide = Limits{ .room = .{ 2580, 1080 } };
    try expectBox(.{ .at = .{ 1560, 290 }, .size = bag.size }, windows.boxOf(.{ .at = .{ 1960, 200 }, .size = bag.size }, place, &wide));
}

test "ui.windows: one a player moved is wholly on the screen, however small that has become" {
    const far = Place{ .offset = .{ 4000, 4000 } };
    try expectBox(.{ .at = .{ 1420, 480 }, .size = bag.size }, windows.boxOf(bag, far, &full));
    try expectBox(.{ .at = .{ 0, 0 }, .size = bag.size }, windows.boxOf(bag, .{ .offset = .{ -4000, -4000 } }, &full));
    try expectBox(.{ .at = .{ 1420, 480 }, .size = bag.size }, windows.dragged(bag, .{}, .{ 900, 900 }, &full, &.{}, 8));
    const small = Limits{ .room = .{ 1440, 1080 }, .least = .{ 200, 120 } };
    try expectBox(.{ .at = .{ 940, 260 }, .size = bag.size }, windows.boxOf(bag, .{ .offset = .{ -100, 60 } }, &small));
    const big = windows.boxOf(bag, .{ .size = .{ 1900, 1400 } }, &small);
    try expectBox(.{ .at = .{ 0, 0 }, .size = .{ 1440, 1080 } }, big);
    // Of one that is bigger, for it is as its file says, the corner with its title.
    const phone = Limits{ .room = .{ 480, 1080 } };
    try expectBox(.{ .at = .{ 0, 260 }, .size = bag.size }, windows.boxOf(bag, .{ .offset = .{ -100, 60 } }, &phone));
}

test "ui.windows: an edge is dragged and the one across from it stays, between the least and the most" {
    const limits = Limits{ .room = .{ 1920, 1080 }, .least = .{ 300, 200 }, .most = .{ 600, 0 } };
    try expectBox(.{ .at = .{ 1300, 200 }, .size = .{ 600, 640 } }, windows.dragged(bag, .{ .x = 1, .y = 1 }, .{ 500, 40 }, &limits, &.{}, 0));
    try expectBox(.{ .at = .{ 1500, 200 }, .size = .{ 300, 600 } }, windows.dragged(bag, .{ .x = -1 }, .{ 900, 40 }, &limits, &.{}, 0));
    try expectBox(.{ .at = .{ 1300, 100 }, .size = .{ 500, 700 } }, windows.dragged(bag, .{ .y = -1 }, .{ 70, -100 }, &limits, &.{}, 0));
    const place = windows.placeOf(bag, .{ .at = .{ 1500, 200 }, .size = .{ 300, 600 } }, .{}, .{ .x = -1 });
    try expectEqual(Place{ .offset = .{ 200, 0 }, .size = .{ 300, 0 } }, place);
}

test "ui.windows: near an edge of the screen or of a window beside it it stands at that" {
    // 1300 + 115 = 1415, whose far edge is 5 from the screen's.
    try expectBox(.{ .at = .{ 1420, 200 }, .size = bag.size }, windows.dragged(bag, .{}, .{ 115, 0 }, &full, &.{}, 8));
    try expectBox(.{ .at = .{ 1409, 200 }, .size = bag.size }, windows.dragged(bag, .{}, .{ 109, 0 }, &full, &.{}, 8));
    const hero = Box{ .at = .{ 700, 206 }, .size = .{ 400, 300 } };
    // Beside the hero's window, and level with its top.
    try expectBox(.{ .at = .{ 1100, 206 }, .size = bag.size }, windows.dragged(bag, .{}, .{ -203, 3 }, &full, &.{hero}, 8));
    // One at the other end of the screen is no neighbour.
    const below = Box{ .at = .{ 1093, 900 }, .size = .{ 100, 100 } };
    try expectBox(.{ .at = .{ 1097, 200 }, .size = bag.size }, windows.dragged(bag, .{}, .{ -203, 0 }, &full, &.{below}, 8));
    // Nothing is stood at when it does not snap.
    try expectBox(.{ .at = .{ 1415, 200 }, .size = bag.size }, windows.dragged(bag, .{}, .{ 115, 0 }, &full, &.{}, 0));
    // An edge snaps as well.
    try expectBox(.{ .at = bag.at, .size = .{ 620, 600 } }, windows.dragged(bag, .{ .x = 1 }, .{ 114, 0 }, &full, &.{}, 8));
}

test "ui.windows: a place is in quarters, and nothing in it is more than a file can say" {
    try expectEqual(Place{ .offset = .{ 10.25, -3.5 }, .size = .{ 0, 200 } }, (Place{ .offset = .{ 10.3, -3.49 }, .size = .{ -4, 200.1 } }).rounded());
    try expectEqual(Place{ .offset = .{ 0, 65536 } }, (Place{ .offset = .{ std.math.nan(f32), 1e30 } }).rounded());
}

test "ui.windows: the one pressed last is over the others, and one put back where its file has it is not kept" {
    var screen = windows.Windows{};
    defer screen.deinit(allocator);
    try expect(try screen.raise(allocator, 4));
    try expect(try screen.raise(allocator, 7));
    try expect(!try screen.raise(allocator, 7));
    try expect(try screen.raise(allocator, 4));
    try expect(screen.heightOf(4) > screen.heightOf(7) and screen.heightOf(9) == 0);
    try screen.put(allocator, 4, .{ .offset = .{ 5, 5 } });
    try expectEqual([2]f32{ 5, 5 }, screen.placeOf(4).offset);
    screen.held = .{ .entity = 4, .box = bag, .before = screen.placeOf(4) };
    try screen.put(allocator, 4, .{ .offset = .{ 50, 50 } });
    screen.letGo(allocator, false);
    try expectEqual([2]f32{ 5, 5 }, screen.placeOf(4).offset);
    try expectEqual(@import("../ecs/sparse_set.zig").null_entity, screen.changed);
    screen.held = .{ .entity = 4, .box = bag, .before = screen.placeOf(4) };
    try screen.put(allocator, 4, .{});
    screen.letGo(allocator, true);
    try expectEqual(@as(u32, 4), screen.changed);
    try expectEqual(@as(usize, 0), screen.places.count());
}
