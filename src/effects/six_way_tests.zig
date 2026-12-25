//! A cloud as two flat pictures: lit from one side it is brighter there, and
//! lit from everywhere it is as white as it should be.
const std = @import("std");
const six_way = @import("six_way.zig");
const look_at = @import("look_at.zig");

const testing = std.testing;
const cells = 24;
const side = 64;

const Ball = struct {
    density: [cells * cells * cells]f32,
    heat: [cells * cells * cells]f32,

    fn make() Ball {
        var out: Ball = undefined;
        for (0..cells) |deep| for (0..cells) |high| for (0..cells) |wide| {
            const x = (@as(f32, @floatFromInt(wide)) + 0.5) / cells * 2 - 1;
            const y = (@as(f32, @floatFromInt(high)) + 0.5) / cells * 2 - 1;
            const z = (@as(f32, @floatFromInt(deep)) + 0.5) / cells * 2 - 1;
            const cell = (deep * cells + high) * cells + wide;
            const reach = @sqrt(x * x + y * y + z * z);
            out.density[cell] = std.math.clamp((0.8 - reach) * 6, 0, 1);
            out.heat[cell] = if (y < -0.2 and reach < 0.6) 1 else 0;
        };
        return out;
    }
};

const Shades = struct { right: f32, left: f32, above: f32, below: f32, front: f32, back: f32, solid: f32, heat: f32 };

fn shadesAt(first: []const u8, second: []const u8, x: usize, y: usize) Shades {
    const one = first[(y * side + x) * 4 ..][0..4];
    const two = second[(y * side + x) * 4 ..][0..4];
    const share = struct {
        fn of(byte: u8) f32 {
            return @as(f32, @floatFromInt(byte)) / 255;
        }
    };
    return .{ .right = share.of(one[0]), .above = share.of(one[1]), .back = share.of(one[2]), .solid = share.of(one[3]), .left = share.of(two[0]), .below = share.of(two[1]), .front = share.of(two[2]), .heat = share.of(two[3]) };
}

test "effects: a ball of smoke is bright where the light is, dark behind, and white when lit all round" {
    var ball = Ball.make();
    var first: [side * side * 4]u8 = @splat(0);
    var second: [side * side * 4]u8 = @splat(0);
    try six_way.draw(testing.allocator, &.{ .width = cells, .height = cells, .depth = cells, .density = &ball.density, .heat = &ball.heat }, &.{}, &first, &second, null, side, .{ .left = 0, .top = 0, .across = side });
    const middle = shadesAt(&first, &second, side / 2, side / 2);
    const right = shadesAt(&first, &second, side * 3 / 4, side / 2);
    const left = shadesAt(&first, &second, side / 4, side / 2);
    const top = shadesAt(&first, &second, side / 2, side / 4);
    const bottom = shadesAt(&first, &second, side / 2, side * 3 / 4);
    errdefer std.debug.print("middle {any}\nright {any}\nleft {any}\ntop {any}\nbottom {any}\n", .{ middle, right, left, top, bottom });
    try testing.expect(middle.solid > 0.97);
    try testing.expect(shadesAt(&first, &second, 1, 1).solid == 0);
    try testing.expect(right.right > 2 * right.left);
    try testing.expect(left.left > 2 * left.right);
    try testing.expect(top.above > 2 * top.below);
    try testing.expect(bottom.below > 2 * bottom.above);
    try testing.expect(middle.front > 3 * middle.back);
    // Its fire is low down, and shows through what smoke is before it.
    try testing.expect(bottom.heat > 0.15 and top.heat < 0.05);
    // Lit evenly, of which `effects_light.wgsl` counts two thirds: about as
    // bright as a white wall.
    for ([_]Shades{ middle, right, left, top, bottom }) |one| {
        const sum = one.right + one.left + one.above + one.below + one.front + one.back;
        try testing.expect(sum * 2 / 3 > 0.75 and sum * 2 / 3 < 1.34);
    }
    look_at.save(testing.allocator, "ball-first", &first, side, side);
    look_at.save(testing.allocator, "ball-second", &second, side, side);
}
