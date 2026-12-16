//! The plan of a round outline (`text_outline.zig`), checked without a GPU by
//! doing what the GPU does with it: a single pixel copied at every offset of
//! every pass, which is the hardest shape to grow (a dot has no thickness to
//! hide a gap between two copies).
const std = @import("std");
const text_outline = @import("text_outline.zig");

const allocator = std.testing.allocator;

/// One pixel grown by `plan`'s passes on a square grid wide enough for it: a
/// pixel is set when any copy covers it. Caller frees.
fn grownDot(plan: *const text_outline.Plan) !struct { cells: []bool, side: usize, centre: i32 } {
    const margin: i32 = @intCast(plan.margin());
    const side: usize = @intCast(2 * margin + 1);
    const cells = try allocator.alloc(bool, side * side);
    errdefer allocator.free(cells);
    @memset(cells, false);
    cells[@as(usize, @intCast(margin)) * side + @as(usize, @intCast(margin))] = true;
    const next = try allocator.alloc(bool, side * side);
    defer allocator.free(next);
    for (plan.items()) |*pass| {
        @memset(next, false);
        for (0..side) |row| {
            for (0..side) |column| {
                if (!cells[row * side + column]) continue;
                for (pass.items()) |offset| {
                    const x = @as(i32, @intCast(column)) + offset.x;
                    const y = @as(i32, @intCast(row)) + offset.y;
                    // A copy past the grid would mean `margin` is too small.
                    try std.testing.expect(x >= 0 and y >= 0 and x < side and y < side);
                    next[@as(usize, @intCast(y)) * side + @as(usize, @intCast(x))] = true;
                }
            }
        }
        @memcpy(cells, next);
    }
    return .{ .cells = cells, .side = side, .centre = margin };
}

/// Every radius a HUD line can ask for on frames up to 4K and a little past
/// (16 at 1080p is 32 at 2160p), and a spread of the thicker ones.
const radii = blk: {
    var list: [40 + 6]u32 = undefined;
    for (0..40) |index| list[index] = @intCast(index + 1);
    for ([_]u32{ 48, 56, 64, 80, 100, text_outline.max_radius }, 40..) |radius, index| list[index] = radius;
    break :blk list;
};

test "an outline grown from one pixel is the disc of its radius, with no hole in it and nothing past it" {
    for (radii) |radius| {
        const plan = text_outline.plan(radius);
        const grown = try grownDot(&plan);
        defer allocator.free(grown.cells);
        const wanted: f32 = @floatFromInt(radius);
        var holes: usize = 0;
        var past: usize = 0;
        for (0..grown.side) |row| {
            for (0..grown.side) |column| {
                const dx: f32 = @floatFromInt(@as(i32, @intCast(column)) - grown.centre);
                const dy: f32 = @floatFromInt(@as(i32, @intCast(row)) - grown.centre);
                const distance = @sqrt(dx * dx + dy * dy);
                const set = grown.cells[row * grown.side + column];
                if (distance <= wanted - 1 and !set) holes += 1;
                if (distance > wanted + 1 and set) past += 1;
            }
        }
        if (holes != 0 or past != 0) std.debug.print("radius {d}: {d} holes, {d} pixels past the disc\n", .{ radius, holes, past });
        try std.testing.expectEqual(@as(usize, 0), holes);
        try std.testing.expectEqual(@as(usize, 0), past);
    }
}

test "an outline reaches its radius in every direction to within a pixel, and its margin holds it" {
    for (radii) |radius| {
        const plan = text_outline.plan(radius);
        const wanted: f64 = @floatFromInt(radius);
        var nearest: f64 = std.math.inf(f64);
        var farthest: f64 = 0;
        for (0..720) |step| {
            const reach = plan.reach(2 * std.math.pi * @as(f64, @floatFromInt(step)) / 720);
            nearest = @min(nearest, reach);
            farthest = @max(farthest, reach);
        }
        if (nearest < wanted - 0.85 or farthest > wanted + 0.85) std.debug.print("radius {d}: reaches {d:.2}…{d:.2}\n", .{ radius, nearest, farthest });
        try std.testing.expect(nearest >= wanted - 0.85 and farthest <= wanted + 0.85);
        try std.testing.expect(plan.margin() >= radius and plan.margin() <= radius + 1);
        try std.testing.expect(plan.len <= text_outline.max_passes);
    }
}

test "a thick outline takes a few passes of a few dozen copies, never a copy per pixel" {
    // 16 at 1080p on a 175 % display is 28 px: five passes, under a hundred
    // copies of the picture in all (the disc has 2,463 pixels).
    const plan = text_outline.plan(28);
    var copies: usize = 0;
    for (plan.items()) |*pass| copies += pass.len;
    try std.testing.expectEqual(@as(usize, 5), plan.len);
    try std.testing.expect(copies < 100);
}

test "no outline is no pass, one pixel is the four neighbours, and past the thickest is the thickest" {
    try std.testing.expectEqual(@as(usize, 0), text_outline.plan(0).len);
    const thin = text_outline.plan(1);
    try std.testing.expectEqual(@as(usize, 1), thin.len);
    try std.testing.expectEqual(@as(usize, 5), thin.passes[0].len);
    try std.testing.expectEqual(text_outline.plan(text_outline.max_radius).margin(), text_outline.plan(100_000).margin());
}
