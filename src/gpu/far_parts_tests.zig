//! How the rays for what is far away are cut into work.
const std = @import("std");
const far_parts = @import("far_parts.zig");
const light_picture = @import("light_picture.zig");
const light_probes = @import("light_probes.zig");

const testing = std.testing;
const sizes = [_][2]u32{ .{ 64, 64 }, .{ 640, 320 }, .{ 1280, 720 }, .{ 1920, 1080 }, .{ 2560, 1440 }, .{ 3840, 2160 }, .{ 7680, 4320 } };

fn roomOf(quality: light_probes.Quality, sides: [2]u32) light_picture.Room {
    const shape = quality.shape();
    return .of(shape.texels()[1], sides[0], sides[1], shape.coarse, shape.coarsest, light_probes.largest_side);
}

fn raysOf(quality: light_probes.Quality, sides: [2]u32) u64 {
    const shape = quality.shape();
    return light_picture.mostFarRays(roomOf(quality, sides), shape.asks.every_other, light_picture.farRays(shape)[1]);
}

test "far_parts: of the largest pictures too no part has more than a slow card does in time" {
    for (std.enums.values(light_probes.Quality)) |quality| for (sizes) |sides| {
        const asks = quality.shape().asks.every_other;
        const places = light_picture.farPlaces(roomOf(quality, sides), asks);
        const window = far_parts.ofWindow(places);
        try testing.expect(window.most <= far_parts.texels_at_once and @as(u64, window.parts) * window.most >= places);
        // Up to 1280 x 720 a window sends all of its rays in the submission they always were in.
        if (sides[0] <= 1280) try testing.expectEqual(1, window.parts);

        const rays = raysOf(quality, sides);
        const first = far_parts.first(rays);
        const fast = far_parts.after(rays, first, 0);
        for ([_]far_parts.Cut{ first, fast }, [_]u32{ far_parts.rays_at_first, far_parts.rays_at_once }, [_]u32{ far_parts.in_a_row_at_first, far_parts.in_a_row }) |cut, most, in_a_row| {
            try testing.expect(std.math.isPowerOfTwo(cut.parts));
            try testing.expect(cut.most <= most and @as(u64, cut.parts) * cut.most >= rays);
            // The rays of a texel follow each other.
            try testing.expect(far_parts.of_texel / cut.parts <= in_a_row);
        }
    };
}

// Every part waits for its turn on a card that others draw on. By the rays there are for a large picture, whose texels can't send
// more than 64 each, one of 192 x 128 went out in 2304 of them at `high`.
test "far_parts: a small still picture has few parts" {
    for (std.enums.values(light_probes.Quality)) |quality| {
        const rays = raysOf(quality, .{ 192, 128 });
        const first = far_parts.first(rays);
        try testing.expect(first.parts <= 32);
        try testing.expectEqual(8, far_parts.after(rays, first, 0).parts);
    }
}

test "far_parts: a still picture's later passes follow what the first one took" {
    for (std.enums.values(light_probes.Quality)) |quality| {
        const rays = raysOf(quality, .{ 640, 320 });
        const first = far_parts.first(rays);
        const fewest = far_parts.after(rays, first, 0);
        try testing.expect(fewest.parts < first.parts);
        for ([_]u64{ 1, 2 * std.time.ns_per_ms }) |took| try testing.expectEqual(fewest, far_parts.after(rays, first, took));
        // A slow card goes on with parts that take as long as wanted, or half of that.
        for ([_]u64{ 15, 30 }) |milliseconds| {
            const parts = far_parts.after(rays, first, milliseconds * std.time.ns_per_ms).parts;
            const each_ns = milliseconds * std.time.ns_per_ms * first.parts / parts;
            try testing.expect(each_ns <= far_parts.wanted_ns and each_ns > far_parts.wanted_ns / 2);
        }
        // What waits behind another program's work isn't cut into ever smaller ones.
        for ([_]u64{ 90 * std.time.ns_per_ms, 30 * std.time.ns_per_s, std.math.maxInt(u64) }) |took| try testing.expectEqual(first, far_parts.after(rays, first, took));
    }
}
