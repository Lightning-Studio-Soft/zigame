//! **Where each pixel of a picture looks from, and which way**, as six numbers a
//! shader puts together (docs/RENDERING.md → "How the surface is found"): all from
//! the eye, and worked out in double precision. A picture's own matrix, taken the
//! other way round on the card, gives places in the world, and a kilometre from the
//! world's middle two pixels beside each other round to the same one: the ripples
//! before a camera there would jump.
const std = @import("std");
const math = @import("../math/vec.zig");
const exact_inverse = @import("../math/exact_inverse.zig");

pub const Rays = struct {
    /// To the upper left corner of the picture's plane before the lens, and from there
    /// all across it and all down it.
    near: [3][4]f32,
    /// The same on a plane far off.
    far: [3][4]f32,
    /// Metres across a pixel a metre off, and across one at any distance.
    pixel: [2]f32,
};

/// Of a camera at `eye` that draws with `view_proj` and looks along `ahead`, `height`
/// pixels high.
pub fn of(view_proj: math.Mat, eye: math.Vec, ahead: math.Vec, height: u32) Rays {
    var matrix = exact_inverse.doubled(view_proj);
    const place: [4]f32 = eye;
    const forward: [4]f32 = ahead;
    // As it is for a camera in the middle of the world.
    for (0..4) |lane| {
        for (0..3) |axis| matrix[3][lane] += @as(f64, place[axis]) * matrix[axis][lane];
    }
    const back = exact_inverse.ofDoubles(matrix) orelse exact_inverse.doubled(math.identity());
    const near = planeOf(&back, 0);
    // Far enough that the matrix's own rounding is nothing of it, and not so far that
    // the depth's is all of it.
    const far = planeOf(&back, 0.999);
    const pixels: f64 = @floatFromInt(@max(height, 1));
    const wide = [2]f64{ length(near[2]) / pixels, length(far[2]) / pixels };
    const deep = [2]f64{ deepOf(&near, &forward), deepOf(&far, &forward) };
    const grows = (wide[1] - wide[0]) / @max(deep[1] - deep[0], 1e-9);
    return .{
        .near = short(near),
        .far = short(far),
        .pixel = .{ @floatCast(@max(grows, 0)), @floatCast(@max(wide[0] - grows * deep[0], 0)) },
    };
}

/// What `lens`, a camera's projection, makes the depth of what lies ahead of it: how much
/// of it there is at the eye and with each metre from there, and the same for what it is
/// divided by.
pub fn depthOf(lens: math.Mat) [4]f32 {
    return .{ lens[3][2], -lens[2][2], lens[3][3], -lens[2][3] };
}

/// How far ahead the middle of a plane is.
fn deepOf(plane: *const [3][3]f64, ahead: *const [4]f32) f64 {
    var sum: f64 = 0;
    for (0..3) |axis| sum += (plane[0][axis] + 0.5 * plane[1][axis] + 0.5 * plane[2][axis]) * ahead[axis];
    return sum;
}

fn planeOf(back: *const [4][4]f64, depth: f64) [3][3]f64 {
    const corner = placeOf(back, -1, 1, depth);
    const right = placeOf(back, 1, 1, depth);
    const under = placeOf(back, -1, -1, depth);
    var out: [3][3]f64 = undefined;
    for (0..3) |axis| {
        out[0][axis] = corner[axis];
        out[1][axis] = right[axis] - corner[axis];
        out[2][axis] = under[axis] - corner[axis];
    }
    return out;
}

fn placeOf(back: *const [4][4]f64, x: f64, y: f64, depth: f64) [3]f64 {
    const clip = [4]f64{ x, y, depth, 1 };
    var out: [4]f64 = @splat(0);
    for (0..4) |lane| for (0..4) |row| {
        out[lane] += clip[row] * back[row][lane];
    };
    return .{ out[0] / out[3], out[1] / out[3], out[2] / out[3] };
}

fn short(plane: [3][3]f64) [3][4]f32 {
    var out: [3][4]f32 = undefined;
    for (&out, plane) |*to, from| to.* = .{ @floatCast(from[0]), @floatCast(from[1]), @floatCast(from[2]), 0 };
    return out;
}

fn length(way: [3]f64) f64 {
    return @sqrt(way[0] * way[0] + way[1] * way[1] + way[2] * way[2]);
}

fn wayAt(rays: *const Rays, u: f64, v: f64) [3]f64 {
    var out: [3]f64 = undefined;
    for (&out, 0..) |*lane, axis| lane.* = (rays.far[0][axis] - rays.near[0][axis]) + u * (rays.far[1][axis] - rays.near[1][axis]) + v * (rays.far[2][axis] - rays.near[2][axis]);
    const long = length(out);
    for (&out) |*lane| lane.* /= long;
    return out;
}

test "water look: a pixel looks the same way a mile from the world's middle, and its neighbour another" {
    const proj = math.perspectiveFovRh(1.0, 16.0 / 9.0, 0.1, 4000);
    var first: Rays = undefined;
    for ([_][3]f32{ .{ 0, 0, 0 }, .{ 4523.25, 180.5, -1507.75 } }, 0..) |place, index| {
        const eye = math.vec3(place[0], place[1], place[2]);
        const ahead = math.normalize3(math.vec3(0.3, -0.2, -1));
        const forward: [4]f32 = ahead;
        const view = math.lookToRh(eye, ahead, math.vec3(0, 1, 0));
        const rays = of(math.mul(view, proj), eye, ahead, 1080);
        // Straight on in the middle of the picture.
        const middle = wayAt(&rays, 0.5, 0.5);
        for (middle, 0..) |lane, axis| try std.testing.expectApproxEqAbs(@as(f64, forward[axis]), lane, 1e-5);
        // A metre off, a pixel is this wide.
        try std.testing.expectApproxEqRel(@as(f32, 2 * @tan(0.5) / 1080.0), rays.pixel[0], 1e-3);
        try std.testing.expect(rays.pixel[1] < 1e-5);
        if (index == 0) {
            first = rays;
            continue;
        }
        // A tenth of a pixel is told from none.
        const pixel = 1.0 / 1920.0;
        for ([_][2]f64{ .{ 0.1, 0.9 }, .{ 0.7, 0.2 } }) |uv| {
            const here = wayAt(&rays, uv[0], uv[1]);
            const there = wayAt(&first, uv[0], uv[1]);
            const beside = wayAt(&rays, uv[0] + pixel, uv[1]);
            var off: f64 = 0;
            var step: f64 = 0;
            for (here, there, beside) |own, other, next| {
                off = @max(off, @abs(own - other));
                step = @max(step, @abs(own - next));
            }
            try std.testing.expect(off < 0.1 * step);
        }
    }
}

test "water look: a camera without perspective looks one way from everywhere, its pixels as wide at any distance" {
    const eye = math.vec3(100, 20, 5);
    const ahead = math.normalize3(math.vec3(0, -1, -1));
    const forward: [4]f32 = ahead;
    const proj = math.orthographicOffCenterRh(-16, 16, 9, -9, 0.1, 500);
    const rays = of(math.mul(math.lookToRh(eye, ahead, math.vec3(0, 1, 0)), proj), eye, ahead, 180);
    for ([_][2]f64{ .{ 0, 0 }, .{ 1, 0.5 } }) |uv| {
        for (wayAt(&rays, uv[0], uv[1]), 0..) |lane, axis| try std.testing.expectApproxEqAbs(@as(f64, forward[axis]), lane, 1e-4);
    }
    try std.testing.expect(rays.pixel[0] < 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), rays.pixel[1], 1e-4);
}

test "water look: the depth of what is so far ahead is what the lens makes of it" {
    const lenses = [_]math.Mat{ math.perspectiveFovRh(1.0, 1.5, 0.1, 100000), math.orthographicOffCenterRh(-16, 16, 9, -9, 0.1, 500) };
    for (lenses) |lens| for ([_]f32{ 0.5, 40, 300 }) |ahead| {
        const deep = depthOf(lens);
        const clip: [4]f32 = math.mul(math.vec4(3, -2, -ahead, 1), lens);
        try std.testing.expectApproxEqAbs(clip[2] / clip[3], (deep[0] + deep[1] * ahead) / (deep[2] + deep[3] * ahead), 1e-6);
    };
}
