//! Which panes and waters lie before an effect, without a graphics card.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const behind = @import("effects_behind.zig");
const Box = @import("culling.zig").Box;

const testing = std.testing;
const Pane = behind.Pane;
const Cloud = behind.Cloud;
const Eye = behind.Eye;

/// At the origin, looking along -z.
const eye: Eye = .{ .place = .{ 0, 0, 0 }, .right = .{ 1, 0, 0 }, .up = .{ 0, 1, 0 }, .forward = .{ 0, 0, -1 } };

/// Whether `pane` lies before what fills `radius` around `place`.
fn hides(pane: Pane, who: *const Eye, place: [3]f32, radius: f32) bool {
    return pane.hides(who, place, @splat(radius));
}

/// A sheet `wide` by `high`, a hand thick, that faces along z at `place`.
fn glassAt(place: [3]f32, wide: f32, high: f32) Pane {
    return .of(.{ .min = .{ -0.5, -0.5, -0.5 }, .max = .{ 0.5, 0.5, 0.5 } }, zm.mul(zm.scaling(wide, high, 0.1), zm.translation(place[0], place[1], place[2])));
}

test "effects: a pane lies before one when the way to it leads through the pane" {
    const fire: [3]f32 = .{ 0, 0, -6 };
    try testing.expect(hides(glassAt(.{ 0, 0, -3 }, 2, 2), &eye, fire, 1));
    try testing.expect(!hides(glassAt(.{ 0, 0, -9 }, 8, 8), &eye, fire, 1));
    // Beside it, and behind whoever looks.
    try testing.expect(!hides(glassAt(.{ 4, 0, -3 }, 2, 2), &eye, fire, 1));
    try testing.expect(!hides(glassAt(.{ 0, 0, 3 }, 2, 2), &eye, fire, 1));
    // Before one side of it only, and a bottle before the middle of a wall
    // of smoke or off it.
    try testing.expect(hides(glassAt(.{ 1.2, 0, -3 }, 2, 2), &eye, fire, 1));
    const wall: [3]f32 = .{ 0, 0, -20 };
    for ([_]f32{ 0, 1.1, -1.7 }) |aside| try testing.expect(hides(glassAt(.{ aside, 0.5, -5 }, 0.2, 0.3), &eye, wall, 8));
    try testing.expect(!hides(glassAt(.{ 1.1, 0.5, -30 }, 0.2, 0.3), &eye, wall, 8));
}

test "effects: water lies before what burns under it, not before a fire on its shore, wherever its middle is" {
    // Sixty metres of water with waves half a metre high, one metre down.
    const box: Box = .{ .min = .{ -30, -0.25, -30 }, .max = .{ 30, 0.25, 30 } };
    for ([_]f32{ -20, -29, 5 }) |middle| {
        const lake: Pane = .of(box, zm.translation(0, -1, middle));
        // Its flames begin at the water.
        const fire: [3]f32 = .{ 0, -0.5, -12 };
        const sunk: [3]f32 = .{ 0, -2.5, -12 };
        try testing.expect(!hides(lake, &eye, fire, 0.5));
        try testing.expect(hides(lake, &eye, sunk, 0.5));
        // And the other way round for a diver.
        const diver: Eye = .{ .place = .{ 0, -4, 0 }, .right = eye.right, .up = eye.up, .forward = eye.forward };
        try testing.expect(hides(lake, &diver, fire, 0.5));
        try testing.expect(!hides(lake, &diver, sunk, 0.5));
    }
}

test "effects: glass all around one lies before it, but not for an eye that is in there with it" {
    const dome: Pane = .of(.{ .min = .{ -1, -1, -1 }, .max = .{ 1, 1, 1 } }, zm.mul(zm.scaling(3, 3, 3), zm.translation(0, 0, -8)));
    try testing.expect(hides(dome, &eye, .{ 0, 0, -8 }, 1));
    const guest: Eye = .{ .place = .{ 0, 0, -6 }, .right = eye.right, .up = eye.up, .forward = eye.forward };
    try testing.expect(!hides(dome, &guest, .{ 0, 0, -8 }, 1));
    try testing.expect(hides(dome, &guest, .{ 0, 0, -14 }, 1));
}

test "effects: a pane is found however it stands, and for a camera without perspective" {
    // A door ajar.
    const turned = zm.mul(zm.mul(zm.scaling(1.2, 2.2, 0.05), zm.rotationY(1.1)), zm.translation(0.3, 0, -4));
    const door: Pane = .of(.{ .min = .{ -0.5, -0.5, -0.5 }, .max = .{ 0.5, 0.5, 0.5 } }, turned);
    try testing.expect(hides(door, &eye, .{ 0, 0, -7 }, 0.6));
    try testing.expect(!hides(door, &eye, .{ 0, 0, -2 }, 0.6));
    var flat = eye;
    flat.perspective = false;
    flat.place = .{ 50, 0, 10 };
    const fire: [3]f32 = .{ 53, 0, -6 };
    try testing.expect(hides(glassAt(.{ 53, 0, -3 }, 2, 2), &flat, fire, 1));
    try testing.expect(!hides(glassAt(.{ 53, 0, -9 }, 2, 2), &flat, fire, 1));
    try testing.expect(!hides(glassAt(.{ 58, 0, -3 }, 2, 2), &flat, fire, 1));
}

test "effects: a mesh nobody knows the box of lies before one when it is nearer, one without a size nowhere" {
    const fire: [3]f32 = .{ 0, 0, -6 };
    try testing.expect(hides(.of(null, zm.translation(0, 0, -4)), &eye, fire, 1));
    try testing.expect(!hides(.of(null, zm.translation(0, 0, -7)), &eye, fire, 1));
    try testing.expect(!hides(glassAt(.{ 0, 0, -4 }, 0, 0), &eye, fire, 1));
}

test "effects: a box pressed flat by its scale is a sheet like any other" {
    const cube: Box = .{ .min = .{ -0.5, -0.5, -0.5 }, .max = .{ 0.5, 0.5, 0.5 } };
    // Water, its middle far off to one side.
    const lake: Pane = .of(cube, zm.mul(zm.scaling(60, 0, 60), zm.translation(20, -1, -20)));
    try testing.expect(hides(lake, &eye, .{ 0, -2.5, -12 }, 0.5));
    try testing.expect(!hides(lake, &eye, .{ 0, -0.5, -12 }, 0.5));
    // A pane that stands across the way, turned.
    const wall: Pane = .of(cube, zm.mul(zm.mul(zm.scaling(20, 20, 0), zm.rotationY(0.6)), zm.translation(6, 0, -8)));
    try testing.expect(hides(wall, &eye, .{ 0, 0, -9 }, 0.5));
    try testing.expect(!hides(wall, &eye, .{ 0, 0, -3 }, 0.5));
}

test "effects: the box of one is where most of it is seen, not as far as its last spark flies" {
    var fire: Cloud = .{};
    try testing.expectEqual(@as([3]f32, @splat(0)), fire.box().half);
    // Far from the middle of the world, as in a large level.
    fire.add(.{ 40_000, 2, -8_000 }, .{ 2, 2, 2 }, 9);
    var box = fire.box();
    try testing.expectApproxEqAbs(@as(f32, 40_000), box.middle[0], 0.01);
    for (box.half) |half| try testing.expectApproxEqAbs(@as(f32, 2), half, 0.01);
    fire.add(.{ 40_000, 2, -8_000 }, .{ 30, 30, 30 }, 0.02);
    box = fire.box();
    try testing.expect(box.half[0] > 2 and box.half[0] < 2.6);
    // Two that weigh the same: as wide as both.
    fire = .{};
    fire.add(.{ -4, 0, 0 }, .{ 0, 0, 0 }, 1);
    fire.add(.{ 4, 0, 0 }, .{ 0, 0, 0 }, 1);
    // What weighs nothing, or is no number, is not there.
    fire.add(.{ 900, 0, 0 }, .{ 1, 1, 1 }, 0);
    fire.add(.{ 900, 0, 0 }, .{ 1, 1, 1 }, std.math.nan(f32));
    box = fire.box();
    try testing.expectApproxEqAbs(@as(f32, 0), box.middle[0], 1e-4);
    try testing.expect(box.half[0] > 4 and box.half[0] < 8);
    try testing.expectApproxEqAbs(@as(f32, 0), box.half[1], 1e-4);
}

test "effects: those behind the same mesh are one layer, and what nothing lies over is the last" {
    var room: [behind.most_layers - 1]u32 = undefined;
    var before = [_]u32{ 4, behind.none, 0, 4, 9 };
    try testing.expectEqualSlices(u32, &.{ 0, 4, 9 }, behind.layers(&before, &room));
    try testing.expectEqualSlices(u32, &.{ 1, 3, 0, 1, 2 }, &before);
    var free = [_]u32{ behind.none, behind.none };
    try testing.expectEqualSlices(u32, &.{}, behind.layers(&free, &room));
    try testing.expectEqualSlices(u32, &.{ 0, 0 }, &free);
}

test "effects: where too many meshes lie before them, the farthest are one layer, ahead of all that lies over them" {
    var dice = std.Random.DefaultPrng.init(3);
    const random = dice.random();
    for (0..500) |_| {
        var asked: [24]u32 = undefined;
        for (&asked) |*one| one.* = if (random.uintLessThan(u32, 4) == 0) behind.none else random.uintLessThan(u32, 30);
        var got = asked;
        var room: [behind.most_layers - 1]u32 = undefined;
        const meshes = behind.layers(&got, &room);
        // The right answer the long way round.
        var all: std.bit_set.IntegerBitSet(30) = .empty;
        for (asked) |one| if (one != behind.none) all.set(one);
        var wanted: [30]u32 = undefined;
        var count: usize = 0;
        var each = all.iterator(.{});
        while (each.next()) |one| : (count += 1) wanted[count] = @intCast(one);
        while (count > room.len) : (count -= 1) std.mem.copyForwards(u32, wanted[1 .. count - 1], wanted[2..count]);
        try testing.expectEqualSlices(u32, wanted[0..count], meshes);
        for (asked, got) |one, layer| {
            if (one == behind.none) {
                try testing.expectEqual(meshes.len, layer);
                continue;
            }
            try testing.expect(meshes[layer] <= one);
            try testing.expect(layer + 1 == meshes.len or meshes[layer + 1] > one);
        }
    }
}
