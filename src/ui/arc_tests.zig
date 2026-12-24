//! Rings, pies and shades as triangles: `arc.zig`.
const std = @import("std");
const arc_mod = @import("arc.zig");

const Arc = arc_mod.Arc;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// How many pixels of colour the triangles of `arc` are, and where their middle is.
const Drawn = struct { area: f64, x: f64, y: f64 };

fn draw(arc: Arc) !Drawn {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const made = try arc_mod.mesh(arena.allocator(), arc);
    try expectEqual(@as(usize, 0), made.indices.len % 3);
    var out = Drawn{ .area = 0, .x = 0, .y = 0 };
    var index: usize = 0;
    while (index < made.indices.len) : (index += 3) {
        const one = made.points[made.indices[index]];
        const two = made.points[made.indices[index + 1]];
        const three = made.points[made.indices[index + 2]];
        const turn = (@as(f64, two.x) - one.x) * (@as(f64, three.y) - one.y) - (@as(f64, two.y) - one.y) * (@as(f64, three.x) - one.x);
        // A painter that leaves out what is seen from behind leaves out none of them.
        try expect(turn <= 1e-3);
        const covered = -turn / 2 * (one.cover + two.cover + three.cover) / 3;
        out.area += covered;
        out.x += covered * (one.x + two.x + three.x) / 3;
        out.y += covered * (one.y + two.y + three.y) / 3;
    }
    if (out.area > 0) {
        out.x /= out.area;
        out.y /= out.area;
    }
    return out;
}

fn expectNear(expected: f64, found: f64, share: f64) !void {
    if (@abs(expected - found) <= @abs(expected) * share) return;
    std.debug.print("expected {d}, found {d}\n", .{ expected, found });
    return error.NotNear;
}

const circle = [4]f32{ 100, 200, 100, 100 };

test "ui.arc: a ring, a pie and a shade are as big as they should be, however far round they are" {
    for ([_]f32{ 0.1, 0.25, 0.5, 0.9, 1 }) |share| {
        const ring = try draw(.{ .box = circle, .radius = 50, .thickness = 10, .from = 0, .to = share });
        try expectNear(std.math.pi * (50.0 * 50 - 40 * 40) * share, ring.area, 0.02 + 0.004 / @as(f64, share));
        const pie = try draw(.{ .box = circle, .radius = 50, .from = 0, .to = share });
        try expectNear(std.math.pi * 50.0 * 50 * share, pie.area, 0.02 + 0.01 / @as(f64, share));
        // A box is as much of itself, corner or side.
        const shade = try draw(.{ .box = .{ 0, 0, 80, 80 }, .radius = 0, .from = 0, .to = share });
        try expectNear(80.0 * 80 * (if (share == 0.1) @tan(0.1 * std.math.tau) / 8.0 else share), shade.area, 0.03 + 0.005 / @as(f64, share));
    }
}

test "ui.arc: it begins at the top and goes the way a clock does" {
    const right = try draw(.{ .box = circle, .radius = 50, .thickness = 10, .from = 0, .to = 0.5 });
    try expect(right.x > 170 and @abs(right.y - 250) < 0.5);
    const top = try draw(.{ .box = circle, .radius = 50, .from = -0.25, .to = 0.25 });
    try expect(top.y < 235 and @abs(top.x - 150) < 0.5);
    // The last quarter of a shade is over the upper left.
    const left = try draw(.{ .box = circle, .radius = 8, .from = 0.75, .to = 1 });
    try expect(left.x < 130 and left.y < 230);
}

test "ui.arc: a box's corners are its own, round or not" {
    const square = try draw(.{ .box = .{ 0, 0, 100, 60 }, .radius = 0, .from = 0.13, .to = 1.13 });
    try expectNear(6000, square.area, 0.001);
    const rounded = try draw(.{ .box = .{ 0, 0, 100, 60 }, .radius = 20, .from = 0, .to = 1 });
    try expectNear(6000.0 - (4.0 - std.math.pi) * 400.0, rounded.area, 0.005);
}

test "ui.arc: a ring's round ends are half a disc more on each side" {
    const cut = try draw(.{ .box = circle, .radius = 50, .thickness = 20, .from = 0, .to = 0.5 });
    const round = try draw(.{ .box = circle, .radius = 50, .thickness = 20, .from = 0, .to = 0.5, .rounded = true });
    try expectNear(std.math.pi * 100.0, round.area - cut.area, 0.15);
    // One that goes all the way round has no ends.
    const whole = try draw(.{ .box = circle, .radius = 50, .thickness = 20, .from = 0, .to = 1, .rounded = true });
    try expectNear(std.math.pi * (2500.0 - 900), whole.area, 0.02);
}

test "ui.arc: what has no size, no length or no number draws nothing" {
    const nan = std.math.nan(f32);
    for ([_]Arc{
        .{ .box = .{ 0, 0, 0, 50 }, .radius = 9, .from = 0, .to = 1 },
        .{ .box = .{ 0, 0, 50, -1 }, .radius = 9, .from = 0, .to = 1 },
        .{ .box = .{ 0, 0, nan, 50 }, .radius = 9, .from = 0, .to = 1 },
        .{ .box = circle, .radius = 9, .from = 0.5, .to = 0.5 },
        .{ .box = circle, .radius = 9, .from = 0, .to = nan },
    }) |arc| try expectEqual(@as(f64, 0), (try draw(arc)).area);
    // A ring of a hair and one wider than its half are still rings.
    try expect((try draw(.{ .box = circle, .radius = 50, .thickness = 0.2, .from = 0, .to = 1 })).area > 0);
    try expect((try draw(.{ .box = .{ 0, 0, 4, 4 }, .radius = 2, .thickness = 30, .from = 0, .to = 0.4, .rounded = true })).area > 0);
}
