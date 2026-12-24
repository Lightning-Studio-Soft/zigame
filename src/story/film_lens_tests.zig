//! Tests for how much of a shot a window shows (`film_lens.zig`).
const std = @import("std");
const testing = std.testing;
const film_lens = @import("film_lens.zig");
const World = @import("../ecs/world.zig").World;
const Lens = film_lens.Lens;

/// Half the width a camera sees one metre away.
fn halfWidth(lens: Lens, angle: f32, aspect: f32) f32 {
    return @tan(lens.angleIn(angle, aspect) * 0.5) * aspect;
}

test "a shot keeps its width in a tall window and its height in a wide one" {
    const angle: f32 = std.math.degreesToRadians(40);
    const shot: Lens = .{ .film = 1 };
    // Exactly what it says from the shape it is made for on.
    for ([_]f32{ film_lens.least_shape, 16.0 / 9.0, 3.5 }) |aspect| {
        try testing.expectEqual(angle, shot.angleIn(angle, aspect));
        try testing.expectEqual(@as(f32, 1), shot.taller(aspect));
    }
    const whole = halfWidth(shot, angle, film_lens.least_shape);
    for ([_]f32{ 1, 9.0 / 16.0, 0.3 }) |aspect| {
        try testing.expectApproxEqAbs(whole, halfWidth(shot, angle, aspect), 1e-5);
        try testing.expect(shot.angleIn(angle, aspect) > angle);
    }
    // Bars make the picture as wide as they say: it is whole between them.
    const barred: Lens = .{ .film = 1, .shape = 2.39 };
    try testing.expectApproxEqAbs(@tan(angle * 0.5) * 2.39, halfWidth(barred, angle, 16.0 / 9.0), 1e-5);
}

test "the player's own camera is never touched, and a glide from it does not jump" {
    const angle: f32 = 1;
    const own: Lens = .{};
    try testing.expectEqual(angle, own.angleIn(angle, 0.4));
    var before = own.angleIn(angle, 0.5);
    for (1..61) |step| {
        const lens: Lens = .{ .film = @as(f32, @floatFromInt(step)) / 60, .shape = 2.39 };
        const now = lens.angleIn(angle, 0.5);
        try testing.expect(now > before and now - before < 0.1);
        before = now;
    }
    // A window nobody can see through is no reason for a number that is none.
    for ([_]f32{ 0, -1, std.math.nan(f32) }) |aspect| try testing.expectEqual(angle, (Lens{ .film = 1 }).angleIn(angle, aspect));
}

test "a world counts the cuts of all its films" {
    var world = World.init(testing.allocator);
    defer world.deinit();
    try testing.expectEqual(@as(u32, 0), film_lens.cutsIn(&world));
    for ([_]u32{ 2, 5 }) |cuts| try world.setComponent(try world.createEntity(), Lens, .{ .cuts = cuts });
    try testing.expectEqual(@as(u32, 7), film_lens.cutsIn(&world));
}
