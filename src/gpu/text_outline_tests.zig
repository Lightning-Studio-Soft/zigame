//! The plan of a round outline (`text_outline.zig`), checked without a GPU by
//! doing what the GPU does with it: a single pixel copied at every offset of
//! every pass, which is the hardest shape to grow (a dot has no thickness to
//! hide a gap between two copies).
const std = @import("std");
const text_outline = @import("text_outline.zig");

const allocator = std.testing.allocator;

/// One pixel grown by `plan`'s passes on a square grid wide enough for it: a
/// pixel is set when any copy covers it. With `stamped`, the first passes are
/// the plan's stamps instead, as the painter draws them. Caller frees.
fn grownDot(plan: *const text_outline.Plan, stamped: bool) !struct { cells: []bool, side: usize, centre: i32 } {
    const margin: i32 = @intCast(plan.margin());
    const side: usize = @intCast(2 * margin + 1);
    const cells = try allocator.alloc(bool, side * side);
    errdefer allocator.free(cells);
    @memset(cells, false);
    cells[@as(usize, @intCast(margin)) * side + @as(usize, @intCast(margin))] = true;
    const next = try allocator.alloc(bool, side * side);
    defer allocator.free(next);
    const stamps = plan.stamped();
    var steps: [text_outline.max_passes + 1][]const text_outline.Offset = undefined;
    var step_count: usize = 0;
    var first_pass: usize = 0;
    if (stamped) {
        steps[0] = stamps.items();
        step_count = 1;
        first_pass = stamps.passes_done;
    }
    for (plan.items()[first_pass..]) |*pass| {
        steps[step_count] = pass.items();
        step_count += 1;
    }
    for (steps[0..step_count]) |offsets| {
        @memset(next, false);
        for (0..side) |row| {
            for (0..side) |column| {
                if (!cells[row * side + column]) continue;
                for (offsets) |offset| {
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
        const grown = try grownDot(&plan, false);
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

/// How much of the pixel `(x, y)` from it a round outline `radius` pixels thick
/// around one square pixel covers, 0 to 1.
fn covered(x: i32, y: i32, radius: f32) f32 {
    const fine = 16;
    var inside: usize = 0;
    for (0..fine) |row| {
        for (0..fine) |column| {
            const right = @as(f32, @floatFromInt(x)) - 0.5 + (@as(f32, @floatFromInt(column)) + 0.5) / fine;
            const down = @as(f32, @floatFromInt(y)) - 0.5 + (@as(f32, @floatFromInt(row)) + 0.5) / fine;
            const dx = @max(0, @abs(right) - 0.5);
            const dy = @max(0, @abs(down) - 0.5);
            if (dx * dx + dy * dy <= radius * radius) inside += 1;
        }
    }
    return @as(f32, @floatFromInt(inside)) / (fine * fine);
}

test "a thin outline leaves out no pixel that a round one covers three quarters of" {
    // Small letters, or any in a small window: the outline is one to four
    // pixels, and each pixel it lacks is one the ground shows through.
    for ([_]u32{ 1, 2, 3, 4 }) |radius| {
        const plan = text_outline.plan(radius);
        const grown = try grownDot(&plan, true);
        defer allocator.free(grown.cells);
        for (0..grown.side) |row| {
            for (0..grown.side) |column| {
                if (grown.cells[row * grown.side + column]) continue;
                const x = @as(i32, @intCast(column)) - grown.centre;
                const y = @as(i32, @intCast(row)) - grown.centre;
                const share = covered(x, y, @floatFromInt(radius));
                if (share >= 0.75) std.debug.print("radius {d}: nothing at {d},{d}, which a round outline covers {d:.0}% of\n", .{ radius, x, y, share * 100 });
                try std.testing.expect(share < 0.75);
            }
        }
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

test "no outline is no pass, one pixel is all eight neighbours, and past the thickest is the thickest" {
    try std.testing.expectEqual(@as(usize, 0), text_outline.plan(0).len);
    const thin = text_outline.plan(1);
    try std.testing.expectEqual(@as(usize, 1), thin.len);
    try std.testing.expectEqual(@as(usize, 9), thin.passes[0].len);
    try std.testing.expectEqual(@as(u32, 1), thin.margin());
    try std.testing.expectEqual(text_outline.plan(text_outline.max_radius).margin(), text_outline.plan(100_000).margin());
}

test "the stamps make the same pixels as the passes they stand for, at every radius" {
    for (radii) |radius| {
        const plan = text_outline.plan(radius);
        const by_passes = try grownDot(&plan, false);
        defer allocator.free(by_passes.cells);
        const by_stamps = try grownDot(&plan, true);
        defer allocator.free(by_stamps.cells);
        try std.testing.expectEqualSlices(bool, by_passes.cells, by_stamps.cells);
        const stamps = plan.stamped();
        try std.testing.expect(stamps.len <= text_outline.max_stamps);
        try std.testing.expect(stamps.passes_done >= 1);
    }
}

test "an outline 3 px thick and under is all stamps, and a thick one leaves at most three passes" {
    for ([_]u32{ 1, 2, 3 }) |radius| {
        const plan = text_outline.plan(radius);
        try std.testing.expectEqual(plan.len, plan.stamped().passes_done);
    }
    // 16 at 1080p on a 175 % display.
    const thick = text_outline.plan(28);
    try std.testing.expect(thick.len - thick.stamped().passes_done <= 3);
}
