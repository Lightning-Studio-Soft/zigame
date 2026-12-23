//! The clouds' own numbers: as much of the land is covered as asked for, the
//! shade falls only under a cloud, and nothing jumps where the pattern starts
//! over.
const std = @import("std");
const clouds = @import("clouds.zig");
const cloud_cover = @import("cloud_cover.zig");

const expect = std.testing.expect;
const expectApprox = std.testing.expectApproxEqAbs;

const plain = clouds.Sky{
    .coverage = 0.45,
    .heap = 0.5,
    .bottom = 1200,
    .top = 3200,
    .density = 1,
    .color = .{ 1, 1, 1 },
    .detail = 0.5,
    .high = 0,
    .shadow = 1,
    .moved = .{ 0, 0 },
    .seed = 1,
};

/// The share of the pattern's places a cloud stands over.
fn covered(sky: clouds.Sky) f32 {
    const look = cloud_cover.lookup(&sky, .{});
    const side = 160;
    var count: u32 = 0;
    for (0..side) |x| for (0..side) |z| {
        const at = [3]f32{ @as(f32, @floatFromInt(x)) * (32768.0 / @as(f32, side)), 0, @as(f32, @floatFromInt(z)) * (32768.0 / @as(f32, side)) };
        if (cloud_cover.cover(&look, at) > 0) count += 1;
    };
    return @as(f32, @floatFromInt(count)) / (side * side);
}

test "clouds stand over as much of the land as their coverage says" {
    for ([_]f32{ 0.15, 0.3, 0.5, 0.7, 0.85 }) |asked| {
        // One seed's sky has more than another's: the mean of a few.
        var sum: f32 = 0;
        for (1..7) |seed| {
            var sky = plain;
            sky.coverage = asked;
            sky.seed = @intCast(seed);
            sum += covered(sky) / 6;
        }
        errdefer std.debug.print("asked for {d}, got {d}\n", .{ asked, sum });
        try expectApprox(asked, sum, 0.08);
    }
    var none = plain;
    none.coverage = 0;
    none.high = 1;
    try std.testing.expectEqual(@as(f32, 0), covered(none));
    var all = plain;
    all.coverage = 1;
    try std.testing.expectEqual(@as(f32, 1), covered(all));
}

test "the pattern goes on where it starts over, and moves with the wind" {
    const look = cloud_cover.lookup(&plain, .{});
    for (0..40) |index| {
        const at = [3]f32{ @as(f32, @floatFromInt(index)) * 317, 0, @as(f32, @floatFromInt(index)) * 611 };
        try expectApprox(cloud_cover.cover(&look, at), cloud_cover.cover(&look, .{ at[0] + 32768, 0, at[2] - 32768 }), 0.01);
    }
    var drifted = plain;
    drifted.moved = .{ 500, 250 };
    const later = cloud_cover.lookup(&drifted, .{});
    const up = [3]f32{ 0, 1, 0 };
    for (0..40) |index| {
        const x = @as(f32, @floatFromInt(index)) * 700;
        try expectApprox(cloud_cover.shade(&look, .{ x, 0, 90 }, up), cloud_cover.shade(&later, .{ x + 500, 0, 340 }, up), 0.02);
    }
}

test "the sun is dimmed under a cloud and nowhere else, less through a thin one, and not over them" {
    const look = cloud_cover.lookup(&plain, .{});
    const up = [3]f32{ 0, 1, 0 };
    var darkest: f32 = 1;
    var bright: u32 = 0;
    for (0..60) |x| for (0..60) |z| {
        const point = [3]f32{ @as(f32, @floatFromInt(x)) * 400, 0, @as(f32, @floatFromInt(z)) * 400 };
        const light = cloud_cover.shade(&look, point, up);
        try expect(light >= 0 and light <= 1);
        if (cloud_cover.cover(&look, point) == 0) try std.testing.expectEqual(@as(f32, 1), light);
        if (light > 0.99) bright += 1;
        darkest = @min(darkest, light);
        try std.testing.expectEqual(@as(f32, 1), cloud_cover.shade(&look, .{ point[0], 3300, point[2] }, up));
    };
    try expect(darkest < 0.1);
    try expect(bright > 1500 and bright < 3400);

    var closed = plain;
    closed.coverage = 1;
    var thin = closed;
    thin.density = 0.1;
    var half = closed;
    half.shadow = 0.5;
    const full = cloud_cover.shade(&cloud_cover.lookup(&closed, .{}), .{ 0, 0, 0 }, up);
    try expect(full < cloud_cover.shade(&cloud_cover.lookup(&thin, .{}), .{ 0, 0, 0 }, up));
    try expectApprox((1 + full) / 2, cloud_cover.shade(&cloud_cover.lookup(&half, .{}), .{ 0, 0, 0 }, up), 1e-5);
    // The mean of the land is between a cloud's shade and the open sun.
    try expect(cloud_cover.meanShade(&plain) > 0.5 and cloud_cover.meanShade(&plain) < 0.7);
    try expect(cloud_cover.meanShade(&closed) < 0.02);
}

test "a closed sky lights evenly and grey, a few clouds nearly as before" {
    const before = [9][4]f32{ .{ 1, 2, 3, 0 }, .{ 0.5, 0.5, 0.9, 0 }, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 }, .{ 0.1, 0.1, 0.1, 0 } };
    const up = [3]f32{ 0, 1, 0 };
    const from = cloud_cover.Under{ .light = .{ 0.3, 0.31, 0.33 }, .gain = 0.2 };
    var none = before;
    cloud_cover.overcast(&none, &from, up, 0);
    try std.testing.expectEqual(before, none);
    var all = before;
    cloud_cover.overcast(&all, &from, up, 1);
    try expect(all[0][2] - all[0][0] < 0.2 and all[0][1] < before[0][1]);
    // Along the up axis alone: from above what the clouds send, from below less.
    for ([_][3]f32{ all[2][0..3].*, all[3][0..3].*, all[8][0..3].* }) |sideways| try std.testing.expectEqual([3]f32{ 0, 0, 0 }, sideways);
    const facing_up = all[0][1] * 0.282095 + all[1][1] * 0.488603;
    const facing_down = all[0][1] * 0.282095 - all[1][1] * 0.488603;
    try expectApprox(from.light[1] * from.onGround(), facing_up, 1e-4);
    try expectApprox(from.light[1] * 0.25, facing_down, 1e-4);
    var closed = plain;
    closed.coverage = 1;
    try expect(cloud_cover.closed(&closed) > 0.95 and cloud_cover.closed(&plain) < 0.25);
    closed.shadow = 0;
    try std.testing.expectEqual(@as(f32, 0), cloud_cover.closed(&closed));
}

test "a closed sky is the clouds' own light: brighter upwards, dark under the horizon, and snow is nearly as bright" {
    const snow = 0.88;
    for ([_]f32{ 0.15, 0.5, 0.85 }) |kind| for ([_]f32{ 0.5, 1, 2.4 }) |density| for ([_]f32{ -0.1, 0.1, 0.5, 1 }) |sun_up| {
        var sky = plain;
        sky.coverage = 0.96;
        sky.heap = kind;
        sky.density = density;
        const from = cloud_cover.under(&sky, &cloud_cover.lookup(&sky, .{}), .{ 3, 2.9, 2.7 }, sun_up, .{ 0.4, 0.45, 0.55 }, .{ 0.1, 0.1, 0.12 });
        const overhead = from.at(1, 0);
        const low = from.at(0.1, 0);
        for (overhead, low, from.at(-0.2, 0), from.light) |top, side, below, light| {
            try expect(light > 0 and top >= side and below < side * 0.5);
            errdefer std.debug.print("kind {d}, density {d}, sun {d}: snow {d:.3} of the sky overhead\n", .{ kind, density, sun_up, snow * light * from.onGround() / top });
            try expect(snow * light * from.onGround() >= 0.8 * top);
        }
        // What is rough sees more of it at once.
        try expect(from.at(-0.2, 1)[0] > from.at(-0.2, 0)[0] and from.at(1, 1)[0] <= overhead[0]);
    };
}

test "the sky over the clouds lights nothing under a closed layer, and everything over one" {
    var layer = plain;
    layer.coverage = 0.97;
    try std.testing.expectEqual(@as(f32, 1), cloud_cover.shut(&layer, 0));
    try std.testing.expectEqual(@as(f32, 0), cloud_cover.shut(&layer, 5000));
    try expect(cloud_cover.shut(&plain, 0) < 0.25);
    layer.shadow = 0;
    try std.testing.expectEqual(@as(f32, 0), cloud_cover.shut(&layer, 0));
}

test "only a closed layer over the eye goes on to where the sky ends" {
    try std.testing.expectEqual(@as(f32, 0), cloud_cover.veil(&plain, 0));
    var closed = plain;
    closed.coverage = 0.95;
    try std.testing.expectEqual(@as(f32, 1), cloud_cover.veil(&closed, 2));
    try expectApprox(0.5, cloud_cover.veil(&closed, 2200), 1e-5);
    try std.testing.expectEqual(@as(f32, 0), cloud_cover.veil(&closed, 9000));
    // From an open sky to a closed one it comes by degrees.
    closed.coverage = 0.875;
    try expectApprox(0.5, cloud_cover.veil(&closed, 2), 1e-5);
}

test "a small planet has small clouds, as thick to the light as large ones" {
    const flat = cloud_cover.lookup(&plain, .{});
    const small = cloud_cover.lookup(&plain, .{ .centre = .{ 1, 2, 3 }, .radius = 2000 });
    try expectApprox(@as(f32, 0.1), small.moved[3], 1e-6);
    try expectApprox(flat.cover[3] * 10, small.cover[3], 1e-6);
    try std.testing.expectEqual([4]f32{ 1, 2, 3, 2000 }, small.planet);
    try std.testing.expectEqual(@as(f32, 1), (cloud_cover.Ground{ .radius = 6_360_000 }).scale());
    // Whatever a seed is, the shader gets a whole number it can hold.
    var odd = plain;
    odd.seed = -1;
    try std.testing.expectEqual(@as(f32, 65535), cloud_cover.lookup(&odd, .{}).moved[2]);
}

test "a lower quality is a smaller picture and fewer samples, and auto is by the card" {
    const Quality = cloud_cover.Quality;
    var before: u64 = 0;
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        const picture = quality.picture(false);
        const size = picture.size(.{ 1920, 1080 });
        const work = @as(u64, size[0]) * size[1] * picture.samples;
        try expect(work > before * 2);
        before = work;
    }
    try std.testing.expectEqual(Quality.high.picture(false), Quality.auto.picture(false));
    try std.testing.expectEqual(Quality.low.picture(true), Quality.auto.picture(true));
    try std.testing.expectEqual([2]u32{ 1, 1 }, Quality.low.picture(false).size(.{ 1, 1 }));
}
