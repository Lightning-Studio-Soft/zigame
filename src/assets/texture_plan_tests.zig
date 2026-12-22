//! `assets/texture_plan.zig`: everything when there is room, what the screen
//! asks for when there is not, and what goes first when there is less than that.
const std = @import("std");
const texture_plan = @import("texture_plan.zig");

const Item = texture_plan.Item;
const expectEqual = std.testing.expectEqual;

/// A square picture in blocks, a byte a pixel, `side` a power of two.
fn item(side: u32, held: u8, need: u8) Item {
    var out = Item{ .bytes = @splat(0), .last = @intCast(std.math.log2_int(u32, side) - 7), .held = held, .need = need };
    var level: usize = std.math.log2_int(u32, side) + 1;
    var total: u32 = 0;
    while (level > 0) {
        level -= 1;
        const width = @max(side >> @intCast(level), 4);
        total += width * width;
        out.bytes[level] = total;
    }
    return out;
}

fn planned(items: []const Item, room: u64, first: []u8) texture_plan.Sum {
    var places: [64]texture_plan.Place = undefined;
    const sum = texture_plan.plan(items, room, first[0..items.len], places[0..items.len]);
    var total: u64 = 0;
    for (items, first[0..items.len]) |*one, level| {
        std.debug.assert(level <= one.last);
        total += one.bytes[level];
    }
    std.debug.assert(total == sum.planned);
    return sum;
}

const mega = 1 << 20;

test "texture_plan: with room for all of them, every texture is whole, asked for or not" {
    const items = [_]Item{ item(4096, 5, 5), item(1024, 3, 1), item(128, 0, 0) };
    var first: [3]u8 = undefined;
    const sum = planned(&items, 25 * mega, &first);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0 }, &first);
    try std.testing.expect(sum.whole);
    try expectEqual(@as(u64, 0), sum.short());
}

test "texture_plan: with less room each has what the screen asks for, and nothing is loaded that nobody asked for" {
    const items = [_]Item{ item(4096, 5, 2), item(4096, 5, 5), item(4096, 5, 0), item(1024, 3, 1) };
    var first: [4]u8 = undefined;
    const sum = planned(&items, 40 * mega, &first);
    try std.testing.expectEqualSlices(u8, &.{ 2, 5, 0, 1 }, &first);
    try std.testing.expect(!sum.whole);
    try expectEqual(sum.wanted, sum.planned);
}

test "texture_plan: a picture larger than the graphics card takes is whole without the levels that are too large" {
    var huge = item(16384, 7, 0);
    huge.finest = 1;
    const items = [_]Item{ huge, item(1024, 3, 0) };
    var first: [2]u8 = undefined;
    const sum = planned(&items, 100 * mega, &first);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0 }, &first);
    try std.testing.expect(sum.whole);
    // Short of room it goes on from there.
    const less = planned(&items, 30 * mega, &first);
    try std.testing.expectEqualSlices(u8, &.{ 2, 0 }, &first);
    try expectEqual(@as(u64, huge.bytes[1]) + items[1].bytes[0], less.wanted);
    try expectEqual(less.wanted - less.planned, less.short());
    // Nor is it given one because everything else would make way for it.
    huge.cover = 1;
    var crowd: [21]Item = @splat(item(4096, 5, 0));
    crowd[0] = huge;
    var each: [crowd.len]u8 = undefined;
    _ = planned(&crowd, 360 * mega, &each);
    try expectEqual(@as(u8, 1), each[0]);
}

test "texture_plan: what is loaded stays while there is room, the longest unused goes first" {
    var items = [_]Item{ item(4096, 0, 5), item(4096, 0, 5), item(4096, 0, 5), item(4096, 5, 0) };
    items[0].idle = 40;
    items[1].idle = 900;
    items[2].idle = 3;
    var first: [4]u8 = undefined;
    // Room for the one that is wanted, two more and a little of the third.
    _ = planned(&items, 68 * mega, &first);
    try std.testing.expectEqualSlices(u8, &.{ 0, 2, 0, 0 }, &first);
    // For the one, and half of another: as much of it as fits.
    _ = planned(&items, 30 * mega, &first);
    try expectEqual(@as(u8, 0), first[3]);
    try expectEqual(@as(u8, 1), first[2]);
    try std.testing.expect(first[1] > 1 and first[0] > 1);
}

test "texture_plan: what room is left goes to the level the screen asks for next, the soonest first, then to what is loaded" {
    // Two that get nearer, one that does not, and one from before.
    var items = [_]Item{ item(4096, 2, 2), item(4096, 2, 2), item(4096, 2, 2), item(4096, 0, 5) };
    items[0].next = 0.6;
    items[1].next = 0.1;
    items[2].next = 2.3;
    var first: [4]u8 = undefined;
    // What is asked for takes 4.0 MB, and a next level 4 more.
    _ = planned(&items, 8 * mega + mega / 2, &first);
    try std.testing.expectEqualSlices(u8, &.{ 2, 1, 2, 3 }, &first);
    _ = planned(&items, 12 * mega + mega / 2, &first);
    try std.testing.expectEqualSlices(u8, &.{ 1, 1, 2, 3 }, &first);
    // Never further ahead than that.
    _ = planned(&items, 60 * mega, &first);
    try std.testing.expectEqualSlices(u8, &.{ 1, 1, 2, 0 }, &first);
}

test "texture_plan: of two levels that are asked for next, the one that is loaded stays, unless the other is much sooner" {
    var items = [_]Item{ item(4096, 1, 2), item(4096, 2, 2) };
    items[0].next = 0.3;
    items[1].next = 0.1;
    var first: [2]u8 = undefined;
    _ = planned(&items, 7 * mega, &first);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2 }, &first);
    items[0].next = 0.5;
    _ = planned(&items, 7 * mega, &first);
    try std.testing.expectEqualSlices(u8, &.{ 2, 1 }, &first);
}

test "texture_plan: short of room, levels go where the screen loses least, and it always fits" {
    var items = [_]Item{ item(4096, 5, 0), item(4096, 5, 0), item(4096, 5, 0) };
    items[0].cover = 0.5;
    items[1].cover = 0.001;
    items[2].cover = 0.05;
    var first: [3]u8 = undefined;
    var sum = planned(&items, 55 * mega, &first);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 0 }, &first);
    try std.testing.expect(sum.short() > 0);
    // Less and less of it: the one that covers most keeps most.
    var room: u64 = 60 * mega;
    while (room > mega) : (room -= mega) {
        sum = planned(&items, room, &first);
        try std.testing.expect(sum.planned <= room);
        try std.testing.expect(first[0] <= first[2] and first[2] <= first[1]);
    }
    // Room for nothing: each is down to its smallest, never less.
    sum = planned(&items, 0, &first);
    try std.testing.expectEqualSlices(u8, &.{ 5, 5, 5 }, &first);
}

test "texture_plan: two alike do not change places when the camera moves a step" {
    var items = [_]Item{ item(4096, 0, 0), item(4096, 1, 0) };
    items[0].cover = 0.10;
    items[1].cover = 0.11;
    var first: [2]u8 = undefined;
    _ = planned(&items, 30 * mega, &first);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1 }, &first);
    // They do when it is worth it.
    items[1].cover = 0.4;
    _ = planned(&items, 30 * mega, &first);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0 }, &first);
}

test "texture_plan: what is blurred on the screen loads first, what nobody asked for last" {
    var near = item(4096, 5, 0);
    near.cover = 0.3;
    var far = item(4096, 5, 3);
    far.cover = 0.3;
    var small = near;
    small.cover = 0.01;
    var unseen = item(4096, 5, 5);
    unseen.cover = 0;
    const urgency = texture_plan.urgency;
    // Two levels of it cost a hundredth of all five.
    try std.testing.expect(urgency(&far, 3) > urgency(&near, 0));
    try std.testing.expect(urgency(&near, 0) > urgency(&small, 0));
    try std.testing.expect(urgency(&small, 0) > urgency(&unseen, 0));
    try std.testing.expect(urgency(&unseen, 4) < 1);
    // Also between two that are hardly to be seen.
    var speck = item(4096, 1, 0);
    speck.cover = 0.0002;
    var dot = speck;
    dot.cover = 0.0001;
    try std.testing.expect(urgency(&speck, 0) > urgency(&dot, 0));
    // Between the two, what the screen asks for next.
    var soon = item(4096, 1, 1);
    soon.next = 0;
    soon.cover = 0.3;
    var later = soon;
    later.next = 0.9;
    try std.testing.expect(urgency(&dot, 0) > urgency(&soon, 0));
    try std.testing.expect(urgency(&soon, 0) > urgency(&later, 0));
    unseen.cover = 1;
    try std.testing.expect(urgency(&later, 0) > urgency(&unseen, 0));
}

test "texture_plan: a thousand textures of any kind are planned within the room" {
    var random = std.Random.DefaultPrng.init(4);
    const all = try std.testing.allocator.alloc(Item, 1000);
    defer std.testing.allocator.free(all);
    const first = try std.testing.allocator.alloc(u8, all.len);
    defer std.testing.allocator.free(first);
    const places = try std.testing.allocator.alloc(texture_plan.Place, all.len);
    defer std.testing.allocator.free(places);
    for (0..20) |round| {
        var smallest: u64 = 0;
        for (all) |*one| {
            one.* = item(@as(u32, 128) << random.random().intRangeAtMost(u5, 0, 6), 0, 0);
            one.held = random.random().intRangeAtMost(u8, 0, one.last);
            one.need = random.random().intRangeAtMost(u8, 0, one.last);
            one.cover = random.random().float(f32);
            one.next = random.random().float(f32) * 2;
            one.idle = random.random().int(u8);
            smallest += one.bytes[one.last];
        }
        const room = @as(u64, round + 1) * 200 * mega;
        const sum = texture_plan.plan(all, room, first, places);
        var total: u64 = 0;
        for (all, first) |*one, level| total += one.bytes[level];
        try expectEqual(total, sum.planned);
        try std.testing.expect(total <= @max(room, smallest));
        // Nothing asked for is left out while there is room for it.
        if (sum.wanted <= room) for (all, first) |*one, level| try std.testing.expect(level <= one.need);
    }
}
