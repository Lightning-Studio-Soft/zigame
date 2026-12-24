//! `assets/detail_map.zig`: what a level of a normal map leaves out is in it.
const std = @import("std");
const detail_map = @import("detail_map.zig");
const mip_chain = @import("mip_chain.zig");

const allocator = std.testing.allocator;

/// A chain over a normal map `side` texels a side whose slope at a texel is
/// `slope(x, y)`.
fn chainOf(comptime side: u32, comptime slope: fn (x: usize, y: usize) [2]f32) !mip_chain.Chain {
    const rgba = try allocator.alloc(u8, side * side * 4);
    for (0..side * side) |index| {
        const lean = slope(index % side, index / side);
        const long = @sqrt(lean[0] * lean[0] + lean[1] * lean[1] + 1);
        for (rgba[index * 4 ..][0..3], [_]f32{ lean[0] / long, lean[1] / long, 1 / long }) |*byte, value| byte.* = @intFromFloat(@round((value + 1) * 127.5));
        rgba[index * 4 + 3] = 255;
    }
    // It keeps `rgba`.
    var chain = try mip_chain.build(allocator, rgba, side, side, .linear, true);
    errdefer chain.deinit(allocator);
    try detail_map.spread(allocator, &chain);
    return chain;
}

/// The slope a texel says, and how far the ones under it are from it.
fn read(texel: []const u8) [3]f32 {
    const across = @as(f32, @floatFromInt(texel[0])) / 127.5 - 1;
    const down = @as(f32, @floatFromInt(texel[1])) / 127.5 - 1;
    const up = @sqrt(1 - across * across - down * down);
    return .{ across / up, down / up, @as(f32, @floatFromInt(texel[2])) / 255 };
}

test "detail_map: grit that evens out is in what a level leaves out, whichever way it leans" {
    const Grit = struct {
        /// 0.4 one way and the other, a texel each.
        fn checks(x: usize, y: usize) [2]f32 {
            return if ((x + y) % 2 == 0) .{ 0.4, 0 } else .{ -0.4, 0 };
        }
        /// Ridges two texels wide, across the other way, on a slope.
        fn ridges(_: usize, y: usize) [2]f32 {
            return .{ 0.2, 0.3 + @as(f32, if (y % 4 < 2) 0.25 else -0.25) };
        }
    };
    var checks = try chainOf(64, Grit.checks);
    defer checks.deinit(allocator);
    var ridges = try chainOf(64, Grit.ridges);
    defer ridges.deinit(allocator);
    for (checks.levels(), ridges.levels(), 0..) |one, other, index| {
        const check = read(one.rgba[0..4]);
        try std.testing.expectApproxEqAbs(@as(f32, if (index == 0) 0.4 else 0), check[0], 0.01);
        try std.testing.expectApproxEqAbs(@as(f32, if (index == 0) 0 else 0.4), check[2], 0.01);
        const ridge = read(other.rgba[0..4]);
        try std.testing.expectApproxEqAbs(@as(f32, 0.2), ridge[0], 0.01);
        try std.testing.expectApproxEqAbs(@as(f32, if (index < 2) 0.55 else 0.3), ridge[1], 0.012);
        try std.testing.expectApproxEqAbs(@as(f32, if (index < 2) 0 else 0.25), ridge[2], 0.012);
    }
}

test "detail_map: an even slope leaves nothing out, at any size of picture" {
    const Even = struct {
        fn slope(_: usize, _: usize) [2]f32 {
            return .{ -0.3, 0.1 };
        }
    };
    inline for (.{ 1, 2, 5, 48 }) |side| {
        var chain = try chainOf(side, Even.slope);
        defer chain.deinit(allocator);
        for (chain.levels()) |level| for (0..level.width * level.height) |index| {
            const under = read(level.rgba[index * 4 ..][0..4]);
            try std.testing.expectApproxEqAbs(@as(f32, -0.3), under[0], 0.01);
            try std.testing.expectApproxEqAbs(@as(f32, 0.1), under[1], 0.01);
            try std.testing.expect(under[2] < 0.01);
        };
    }
}

test "detail_map: a picture that is no normal map stays in range" {
    var chain = chain: {
        const rgba = try allocator.alloc(u8, 32 * 32 * 4);
        var random = std.Random.DefaultPrng.init(7);
        random.random().bytes(rgba);
        break :chain try mip_chain.build(allocator, rgba, 32, 32, .linear, true);
    };
    defer chain.deinit(allocator);
    try detail_map.spread(allocator, &chain);
    for (chain.levels()) |level| for (0..level.width * level.height) |index| try std.testing.expectEqual(@as(u8, 255), level.rgba[index * 4 + 3]);
}
