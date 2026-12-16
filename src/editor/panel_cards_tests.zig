//! The property panel's card memory and spacers as numbers (`panel_cards.zig`).
const std = @import("std");
const panel_cards = @import("panel_cards.zig");
const transcript_window = @import("transcript_window.zig");

const Card = panel_cards.Card;
const Heights = panel_cards.Heights;
const SpacerCards = panel_cards.SpacerCards;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "each card has its own key, stable whatever else the entity carries" {
    try expectEqual(@as(usize, 0), Card.key(.prefab));
    try expectEqual(@as(usize, 1), Card.key(.import));
    try expectEqual(@as(usize, 2), Card.key(.{ .component = 0 }));
    try expectEqual(@as(usize, 42), Card.key(.{ .component = 40 }));
    try expectEqual(@as(usize, 42), panel_cards.keyCount(40));
}

test "heights are remembered for one owner and forgotten for another" {
    var heights: Heights = .{};
    defer heights.deinit(allocator);
    const cube: panel_cards.Owner = .{ .entity = 7, .selected = 1, .width = 300 };
    try expect(heights.sync(allocator, 10, cube));
    try expectEqual(@as(f32, 0), heights.get(4));
    heights.note(4, 120);
    try expect(heights.sync(allocator, 10, cube));
    try expectEqual(@as(f32, 120), heights.get(4));
    // A quarter pixel of width is the same panel; more is a rewrap.
    try expect(heights.sync(allocator, 10, .{ .entity = 7, .selected = 1, .width = 300.2 }));
    try expectEqual(@as(f32, 120), heights.get(4));
    try expect(heights.sync(allocator, 10, .{ .entity = 7, .selected = 1, .width = 320 }));
    try expectEqual(@as(f32, 0), heights.get(4));
    heights.note(4, 90);
    // Another entity, or the same one in a set, draws other cards.
    try expect(heights.sync(allocator, 10, .{ .entity = 8, .selected = 1, .width = 320 }));
    try expectEqual(@as(f32, 0), heights.get(4));
    heights.note(4, 90);
    try expect(heights.sync(allocator, 10, .{ .entity = 8, .selected = 3, .width = 320 }));
    try expectEqual(@as(f32, 0), heights.get(4));
    // A registry that grew keeps what was measured and adds unmeasured keys.
    heights.note(4, 50);
    try expect(heights.sync(allocator, 14, .{ .entity = 8, .selected = 3, .width = 320 }));
    try expectEqual(@as(f32, 50), heights.get(4));
    try expectEqual(@as(f32, 0), heights.get(13));
    // Out of range reads nothing and writes nothing.
    heights.note(99, 10);
    try expectEqual(@as(f32, 0), heights.get(99));
}

test "a spacer's cards sit exactly where the walk laid the run out" {
    const heights = [_]f32{ 100, 40, 60, 200, 30 };
    const gap: f32 = 8;
    const scale: f32 = 1.75;
    // Everything below the band from the second card on.
    var walker: transcript_window.Walker = .{
        .heights = &heights,
        .top = 10,
        .gap = gap,
        .scale = scale,
        .band = .aroundBy(10, 100, 0),
    };
    const Rows = struct {
        pub fn canSkip(_: @This(), _: usize) bool {
            return true;
        }
    };
    var y_next: f32 = walker.top;
    var steps: usize = 0;
    while (true) {
        const start = walker.cursor orelse walker.top;
        const step = walker.next(Rows{}) orelse break;
        steps += 1;
        switch (step) {
            .draw => |index| {
                try expectEqual(y_next, start);
                y_next += (heights[index] + gap) * scale;
            },
            .spacer => |run| {
                try expectEqual(y_next, start);
                var places = SpacerCards.init(&heights, run.first, run.count, start, gap, scale);
                var last_bottom: f32 = start;
                var seen: usize = 0;
                while (places.next()) |place| {
                    try expectEqual(run.first + seen, place.index);
                    try expectEqual(y_next, place.y);
                    try expectEqual(heights[place.index] * scale, place.h);
                    last_bottom = place.y + place.h;
                    y_next += (heights[place.index] + gap) * scale;
                    seen += 1;
                }
                try expectEqual(run.count, seen);
                // The spacer is as tall as the cards and the gaps between them.
                try std.testing.expectApproxEqAbs(last_bottom - start, run.height * scale, 0.5);
            },
        }
    }
    try expect(steps >= 2);
}

test "the band margin is two wheel notches at any scale" {
    try expectEqual(@as(f32, 160), panel_cards.bandMargin(1));
    try expectEqual(@as(f32, 280), panel_cards.bandMargin(1.75));
    try expectEqual(@as(f32, 160), panel_cards.bandMargin(0));
}
