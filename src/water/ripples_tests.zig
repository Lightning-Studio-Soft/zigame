//! Tests for `ripples.zig`: rings that spread round, die out, leave at the edge and
//! stay where they are when the square moves.
const std = @import("std");
const ripples = @import("ripples.zig");

const Field = ripples.Field;
const side = ripples.side;
const expect = std.testing.expect;

fn made() !*Field {
    const field = try std.testing.allocator.create(Field);
    field.init();
    return field;
}

/// A hump of water at `(x, z)`, a few cells wide.
fn drop(field: *Field, x: f32, z: f32, high: f32) void {
    const middle = field.cellAt(x, z).?;
    const column = middle % side;
    const row = middle / side;
    for (row - 5..row + 6) |other_row| for (column - 5..column + 6) |other_column| {
        const off = [2]f32{ @as(f32, @floatFromInt(other_column)) - @as(f32, @floatFromInt(column)), @as(f32, @floatFromInt(other_row)) - @as(f32, @floatFromInt(row)) };
        field.height[other_row * side + other_column] += high * @exp(-(off[0] * off[0] + off[1] * off[1]) / 5);
    };
    field.wake();
}

/// How far out the highest of the ring is along `(way_x, way_z)`, cells.
fn crest(field: *const Field, way_x: f32, way_z: f32) f32 {
    var best: f32 = 0;
    var most: f32 = 0;
    for (4..100) |far| {
        const out: f32 = @floatFromInt(far);
        const column: usize = @intFromFloat(@round(128 + way_x * out));
        const row: usize = @intFromFloat(@round(128 + way_z * out));
        const height = field.height[row * side + column];
        if (height <= most) continue;
        most = height;
        best = out;
    }
    return best;
}

fn total(field: *const Field) f32 {
    var sum: f32 = 0;
    for (field.height, field.speed) |height, speed| sum += height * height * 400 + speed * speed;
    return sum;
}

test "ripples: a ring spreads as a circle, as fast as shallow water carries it" {
    const field = try made();
    defer std.testing.allocator.destroy(field);
    drop(field, 0.01, 0.01, 0.1);
    for (0..90) |_| field.step(1.0 / 60.0);
    // A second and a half: 2.1 m, 33.6 cells.
    const along = crest(field, 1, 0);
    const across = crest(field, @sqrt(0.5), @sqrt(0.5));
    errdefer std.debug.print("\n[ripples] crest {d} along, {d} across\n", .{ along, across });
    try expect(@abs(along - 33.6) < 4);
    try expect(@abs(along - across) <= 2);
}

test "ripples: every ring dies, whatever a frame's length, and then nothing is stepped" {
    const field = try made();
    defer std.testing.allocator.destroy(field);
    for ([_]f32{ 1.0 / 240.0, 1.0 / 60.0, 1.0 / 20.0, 0.25 }) |dt| {
        drop(field, 1, -2, 0.4);
        field.foam[side * 128 + 128] = 1;
        var highest: f32 = 0;
        var passed: f32 = 0;
        while (!field.still and passed < 40) : (passed += dt) {
            field.step(dt);
            for (field.height) |height| highest = @max(highest, @abs(height));
        }
        errdefer std.debug.print("\n[ripples] at {d} s a frame: {d} s, {d} m\n", .{ dt, passed, highest });
        try expect(field.still);
        try expect(highest < 0.41);
        for (field.height, field.foam) |height, foam| try expect(height == 0 and foam == 0);
    }
    const version = field.version;
    field.step(1.0 / 60.0);
    try std.testing.expectEqual(version, field.version);
}

test "ripples: a ring that reaches the end of the square does not come back" {
    const field = try made();
    defer std.testing.allocator.destroy(field);
    drop(field, 0, 0, 0.1);
    const began = total(field);
    // To the edge it is 8 m: six seconds. Ten, and it would be on its way back.
    for (0..600) |_| field.step(1.0 / 60.0);
    const left = total(field);
    errdefer std.debug.print("\n[ripples] {d} of {d} is left\n", .{ left, began });
    try expect(left < began * 0.0005);
}

test "ripples: the square follows the camera and what is on the water stays where it is" {
    const field = try made();
    defer std.testing.allocator.destroy(field);
    drop(field, 1.03, -2.03, 0.1);
    field.foam[field.cellAt(1.03, -2.03).?] = 0.7;
    // Within the slack it does not move at all.
    field.follow(0.5, 0.5, 16);
    try std.testing.expectEqual([2]i32{ -128, -128 }, field.corner);
    for ([_][2]f32{ .{ 4, 3 }, .{ -3.3, 2.2 }, .{ 1, -6 } }) |to| {
        field.follow(to[0], to[1], 4);
        const at = field.cellAt(1.03, -2.03).?;
        try std.testing.expectEqual(@as(f32, 0.7), field.foam[at]);
        try std.testing.expectApproxEqAbs(@as(f32, 0.1), field.height[at], 1e-6);
        const middle = field.middleOf(at % side, at / side);
        try expect(@abs(middle[0] - 1.03) <= field.cell and @abs(middle[1] + 2.03) <= field.cell);
    }
    // Out of it altogether, and back: gone.
    field.follow(100, 0, 4);
    field.follow(0, 0, 4);
    for (field.height) |height| try expect(height == 0);
    // Nowhere is not a place.
    field.follow(std.math.nan(f32), std.math.inf(f32), 4);
}

test "ripples: the card gets the slopes and the foam as half floats" {
    const field = try made();
    defer std.testing.allocator.destroy(field);
    const texels = try std.testing.allocator.create([ripples.count]ripples.Texel);
    defer std.testing.allocator.destroy(texels);
    // A slope of a quarter along X, falling, and of an eighth along Z; numbers of
    // every size, less than nothing too.
    for (0..side) |row| for (0..side) |column| {
        const at = row * side + column;
        field.height[at] = (@as(f32, @floatFromInt(row)) * 0.125 - @as(f32, @floatFromInt(column)) * 0.25) * field.cell;
        field.foam[at] = @as(f32, @floatFromInt(column)) * 0.00137;
    };
    field.wake();
    field.write(texels);
    for (8..side - 8) |place| {
        const at = place * side + place;
        const texel = &texels[at];
        try std.testing.expectApproxEqAbs(@as(f32, -0.25), @as(f32, texel.slope_x), 2e-3);
        try std.testing.expectApproxEqAbs(@as(f32, 0.125), @as(f32, texel.slope_z), 2e-3);
        try std.testing.expectEqual(@as(f16, @floatCast(field.foam[at])), texel.foam);
        try std.testing.expectApproxEqAbs(field.height[at], @as(f32, texel.height), @abs(field.height[at]) * 0.0006 + 1e-6);
    }
}
