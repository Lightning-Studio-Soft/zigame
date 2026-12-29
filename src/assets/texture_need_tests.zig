//! `assets/texture_need.zig` against what a graphics card does: rays through
//! neighbouring pixels, how far apart they land on a picture, and the level a
//! sampler takes from that. The answer is never coarser, and where a wall faces
//! the camera it is the same.
const std = @import("std");
const math = @import("../math/vec.zig");
const tilemap_chunks = @import("tilemap_chunks.zig");
const texture_need = @import("texture_need.zig");

const Box = tilemap_chunks.Box;
const View = texture_need.View;

const Shot = struct {
    eye: [3]f32,
    forward: [3]f32,
    fov_y: f32 = 1,
    width: u32 = 1280,
    height: u32 = 720,

    fn viewProj(self: *const Shot) math.Mat {
        const up: [3]f32 = if (@abs(self.forward[1]) > 0.9) .{ 1, 0, 0 } else .{ 0, 1, 0 };
        const view = math.lookToRh(math.vec3(self.eye[0], self.eye[1], self.eye[2]), math.vec3(self.forward[0], self.forward[1], self.forward[2]), math.vec3(up[0], up[1], up[2]));
        const aspect = @as(f32, @floatFromInt(self.width)) / @as(f32, @floatFromInt(self.height));
        return math.mul(view, math.perspectiveFovRh(self.fov_y, aspect, 0.05, 1000));
    }

    fn seen(self: *const Shot) View {
        return .of(self.viewProj(), self.eye, self.width, self.height, 0);
    }

    /// The direction through a pixel.
    fn ray(self: *const Shot, x: f32, y: f32) [3]f64 {
        const matrix = self.viewProj();
        const wide: f64 = @floatFromInt(self.width);
        const high: f64 = @floatFromInt(self.height);
        const clip = [2]f64{ x / wide * 2 - 1, 1 - y / high * 2 };
        // The camera's own axes, out of the matrix that uses them.
        const across = column(matrix, 0);
        const up = column(matrix, 1);
        const ahead = column(matrix, 3);
        const across_length = dot(across, across);
        const up_length = dot(up, up);
        var out: [3]f64 = undefined;
        for (&out, across, up, ahead) |*slot, a, u, f| slot.* = f + a / across_length * clip[0] + u / up_length * clip[1];
        return out;
    }
};

fn column(matrix: math.Mat, index: usize) [3]f64 {
    const rows = [3][4]f32{ matrix[0], matrix[1], matrix[2] };
    return .{ rows[0][index], rows[1][index], rows[2][index] };
}

fn dot(one: [3]f64, two: [3]f64) f64 {
    return one[0] * two[0] + one[1] * two[1] + one[2] * two[2];
}

/// Where a ray meets the side of `box` it comes to first, in the box's own
/// units; `side` holds the pixel beside it to the same side.
fn meet(box: Box, model: math.Mat, eye: [3]f32, ray: [3]f64, side: *?usize) ?[3]f64 {
    // The box's own frame: the model's axes are square to each other here.
    var from: [3]f64 = undefined;
    var along: [3]f64 = undefined;
    for (0..3) |axis| {
        const row = [3]f64{ model[axis][0], model[axis][1], model[axis][2] };
        const to_eye = [3]f64{ @as(f64, eye[0]) - model[3][0], @as(f64, eye[1]) - model[3][1], @as(f64, eye[2]) - model[3][2] };
        from[axis] = dot(to_eye, row) / dot(row, row);
        along[axis] = dot(ray, row) / dot(row, row);
    }
    var best: f64 = std.math.inf(f64);
    var found: ?usize = null;
    for (0..6) |face| {
        if (side.*) |wanted| if (wanted != face) continue;
        const axis = face / 2;
        const at: f64 = if (face % 2 == 0) box.min[axis] else box.max[axis];
        const time = (at - from[axis]) / along[axis];
        if (!(time > 0) or time >= best) continue;
        // A pixel beside the one that is asked about lands on the same plane.
        const inside = side.* != null or for (0..3) |other| {
            const value = from[other] + along[other] * time;
            if (other != axis and (value < box.min[other] or value > box.max[other])) break false;
        } else true;
        if (!inside) continue;
        best = time;
        found = face;
    }
    side.* = found orelse return null;
    var out: [3]f64 = undefined;
    for (&out, from, along) |*slot, start, step| slot.* = start + step * best;
    return out;
}

/// The level a sampler reads at a pixel, of a picture `side` pixels wide with
/// `density` pictures a unit, or null where the pixel shows none of the box.
/// The picture is laid out square: a mesh is made that way and scaled after.
fn sampled(shot: *const Shot, box: Box, model: math.Mat, density: f64, side: f64, x: f32, y: f32) ?f64 {
    var face: ?usize = null;
    const here = meet(box, model, shot.eye, shot.ray(x, y), &face) orelse return null;
    var longest: f64 = 0;
    for ([2][2]f32{ .{ 1, 0 }, .{ 0, 1 } }) |step| {
        // A hundredth of a pixel: the slope there, not across it.
        const there = meet(box, model, shot.eye, shot.ray(x + step[0] * 0.01, y + step[1] * 0.01), &face) orelse return null;
        const moved = [3]f64{ there[0] - here[0], there[1] - here[1], there[2] - here[2] };
        longest = @max(longest, @sqrt(dot(moved, moved)) * 100);
    }
    return @log2(longest * density * side);
}

test "texture_need: no pixel of any box from anywhere reads a finer level than the answer" {
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    var boxes: f64 = 0;
    var apart: f64 = 0;
    var closest: f64 = std.math.inf(f64);
    for (0..400) |_| {
        const half = [3]f32{ std.math.pow(f32, 10, random.float(f32) * 2 - 1), std.math.pow(f32, 10, random.float(f32) * 2 - 1), std.math.pow(f32, 10, random.float(f32) * 2 - 1) };
        const box = Box{ .min = .{ -half[0], -half[1], -half[2] }, .max = half };
        const scale = math.scaling(0.3 + random.float(f32) * 3, 0.3 + random.float(f32) * 3, 0.3 + random.float(f32) * 3);
        const turned = math.mul(math.mul(math.rotationX(random.float(f32) * 6), math.rotationY(random.float(f32) * 6)), math.rotationZ(random.float(f32) * 6));
        const model = math.mul(math.mul(scale, turned), math.translation(random.float(f32) * 8 - 4, random.float(f32) * 8 - 4, random.float(f32) * 8 - 4));
        var forward = [3]f32{ random.float(f32) * 2 - 1, random.float(f32) * 2 - 1, random.float(f32) * 2 - 1 };
        const length = @sqrt(forward[0] * forward[0] + forward[1] * forward[1] + forward[2] * forward[2]);
        for (&forward) |*value| value.* /= length;
        const back = random.float(f32) * 40;
        const shot = Shot{
            .eye = .{ -forward[0] * back, -forward[1] * back, -forward[2] * back },
            .forward = forward,
            .fov_y = 0.5 + random.float(f32) * 1.2,
        };
        const density: f32 = std.math.pow(f32, 10, random.float(f32) * 2 - 1.5);
        const view = shot.seen();
        const answer = texture_need.sightOf(&view, box, model, true).levelOf(density, 11, 0);
        var finest: f64 = std.math.inf(f64);
        for (0..200) |_| {
            const x = random.float(f32) * 1280;
            const y = random.float(f32) * 720;
            finest = @min(finest, sampled(&shot, box, model, density, 2048, x, y) orelse continue);
        }
        if (!std.math.isFinite(finest)) continue;
        if (finest < answer - 0.02) {
            std.debug.print("a pixel reads level {d}, the answer is {d}\n", .{ finest, answer });
            return error.TooCoarse;
        }
        boxes += 1;
        apart += finest - answer;
        closest = @min(closest, finest - answer);
    }
    // Enough of them were looked at, and it is about the least there is, not
    // just less: a level too many is four times the memory. What is left is
    // these boxes: they show a corner, and are stretched more one way.
    if (boxes < 200 or closest >= 0.2 or apart / boxes >= 1.5) {
        std.debug.print("{d} boxes, the closest {d} of a level above the answer, {d} on average\n", .{ boxes, closest, apart / boxes });
        return error.NothingClose;
    }
}

test "texture_need: many copies together need what the finest of them does, though most are not looked at" {
    var prng = std.Random.DefaultPrng.init(11);
    const random = prng.random();
    const box = Box{ .min = .{ -0.5, -0.2, -1 }, .max = .{ 0.5, 0.2, 1 } };
    for (0..60) |round| {
        const angle = random.float(f32) * 6;
        const shot = Shot{
            .eye = .{ random.float(f32) * 40 - 20, random.float(f32) * 4, random.float(f32) * 40 - 20 },
            .forward = .{ @cos(angle), 0, @sin(angle) },
            .fov_y = 0.4 + random.float(f32) * 1.4,
        };
        var view = shot.seen();
        if (round % 5 == 0) view.flat = true;
        var together = texture_need.Copies{};
        try std.testing.expectEqual(null, together.sight());
        var finest: f32 = std.math.inf(f32);
        var widest: f32 = std.math.inf(f32);
        for (0..200) |_| {
            const scale = [3]f32{ 0.3 + random.float(f32) * 3, 0.3 + random.float(f32) * 3, 0.3 + random.float(f32) * 3 };
            const at = [3]f32{ random.float(f32) * 80 - 40, random.float(f32) * 3, random.float(f32) * 80 - 40 };
            const model = math.mul(math.mul(math.scaling(scale[0], scale[1], scale[2]), math.rotationY(random.float(f32) * 6)), math.translation(at[0], at[1], at[2]));
            const half = [3]f32{ 0.5 * scale[0], 0.2 * scale[1], 1 * scale[2] };
            const radius = @sqrt(half[0] * half[0] + half[1] * half[1] + half[2] * half[2]);
            const to = [3]f32{ at[0] - shot.eye[0], at[1] - shot.eye[1], at[2] - shot.eye[2] };
            const away = @max(@sqrt(to[0] * to[0] + to[1] * to[1] + to[2] * to[2]) - radius, 0);
            // One that is right behind the eye is in no picture.
            const ahead = to[0] * shot.forward[0] + to[2] * shot.forward[2];
            const in_view = ahead > radius;
            const seen = texture_need.sightOf(&view, box, model, in_view);
            finest = @min(finest, seen.pixel);
            widest = @min(widest, seen.pixel * seen.wider);
            together.add(&view, box, model, away, @max(scale[0], scale[1], scale[2]), in_view);
        }
        const answer = together.sight().?;
        try std.testing.expectEqual(finest, answer.pixel);
        try std.testing.expectApproxEqRel(widest, answer.pixel * answer.wider, 1e-5);
    }
}

test "texture_need: a wall in front of the camera has the level the sampler takes in its middle, also up close" {
    for ([_]f32{ 0.5, 2, 9, 80 }) |away| {
        const shot = Shot{ .eye = .{ 0, 0, away }, .forward = .{ 0, 0, -1 } };
        const half = away * 0.02;
        const box = Box{ .min = .{ -half, -half, 0 }, .max = .{ half, half, 0 } };
        const view = shot.seen();
        const answer = texture_need.sightOf(&view, box, math.identity(), true).levelOf(1, 12, 0);
        const level = sampled(&shot, box, math.identity(), 1, 4096, 640, 360).?;
        try std.testing.expectApproxEqAbs(level, answer, 0.1);
    }
}

test "texture_need: standing on a floor the size of a town needs what is under the feet, not all of it" {
    const shot = Shot{ .eye = .{ 3, 1.7, -8 }, .forward = .{ 0, -0.3, 1 } };
    const box = Box{ .min = .{ -500, -0.1, -500 }, .max = .{ 500, 0, 500 } };
    const view = shot.seen();
    const sight = texture_need.sightOf(&view, box, math.identity(), true);
    // A picture every 2 m, 4096 pixels wide. The nearest it shows is the middle of its lowest row.
    const level = sight.levelOf(0.5, 12, 0);
    const lowest = sampled(&shot, box, math.identity(), 0.5, 4096, 640, 719).?;
    try std.testing.expect(level <= lowest and level > lowest - 1);
    try std.testing.expectEqual(@as(f32, 1), sight.cover);
}

test "texture_need: a wall that was a cube is measured by its own two ways, not by its longest" {
    const shot = Shot{ .eye = .{ 0, 1.5, 4 }, .forward = .{ 0, 0, -1 } };
    const box = Box{ .min = .{ -0.5, -0.5, -0.5 }, .max = .{ 0.5, 0.5, 0.5 } };
    const view = shot.seen();
    // 12 m long, 3 m high: the picture is packed closest up the wall.
    const wall = math.mul(math.scaling(12, 3, 0.2), math.translation(0, 1.5, 0));
    const answer = texture_need.sightOf(&view, box, wall, true).levelOf(1, 11, 0);
    const level = sampled(&shot, box, wall, 1, 2048, 640, 360).?;
    try std.testing.expect(answer <= level and answer > level - 1.4);
    // On its side it is as large.
    const turned = math.mul(math.scaling(0.2, 12, 3), math.mul(math.rotationY(0.5 * std.math.pi), math.translation(0, 1.5, 0)));
    try std.testing.expectApproxEqAbs(answer, texture_need.sightOf(&view, box, turned, true).levelOf(1, 11, 0), 0.3);
}

test "texture_need: a level is one step for twice the distance, twice the tiles or half the picture, and a bias adds to it" {
    const box = Box{ .min = .{ -0.01, -0.01, 0 }, .max = .{ 0.01, 0.01, 0 } };
    const near = (Shot{ .eye = .{ 0, 0, 4 }, .forward = .{ 0, 0, -1 } }).seen();
    const far = (Shot{ .eye = .{ 0, 0, 8 }, .forward = .{ 0, 0, -1 } }).seen();
    const one = texture_need.sightOf(&near, box, math.identity(), true);
    const two = texture_need.sightOf(&far, box, math.identity(), true);
    try std.testing.expectApproxEqAbs(one.levelOf(1, 11, 0) + 1, two.levelOf(1, 11, 0), 0.02);
    try std.testing.expectApproxEqAbs(one.levelOf(1, 11, 0) + 1, one.levelOf(2, 11, 0), 0.001);
    try std.testing.expectApproxEqAbs(one.levelOf(1, 11, 0) - 1, one.levelOf(1, 10, 0), 0.001);
    try std.testing.expectApproxEqAbs(one.levelOf(1, 11, 0) - 0.5, one.levelOf(1, 11, -0.5), 0.001);
    // Four times as much of the picture from half as far.
    try std.testing.expectApproxEqAbs(two.cover * 4, one.cover, two.cover * 0.01);
    // Twice the size, the picture stretched with it.
    const larger = texture_need.sightOf(&far, box, math.scaling(2, 2, 2), true);
    try std.testing.expectApproxEqAbs(one.levelOf(1, 11, 0), larger.levelOf(1, 11, 0), 0.02);
}

test "texture_need: out of view is taken as it would come in, and covers nothing" {
    const view = (Shot{ .eye = .{ 0, 0, 0 }, .forward = .{ 0, 0, -1 } }).seen();
    const box = Box{ .min = .{ -0.5, -0.5, -0.5 }, .max = .{ 0.5, 0.5, 0.5 } };
    const behind = texture_need.sightOf(&view, box, math.translation(0, 0, 10), false);
    const ahead = texture_need.sightOf(&view, box, math.translation(0, 0, -10), true);
    try std.testing.expectEqual(@as(f32, 0), behind.cover);
    try std.testing.expect(ahead.cover > 0);
    try std.testing.expect(behind.pixel < ahead.pixel and behind.pixel > ahead.pixel * 0.3);
}

test "texture_need: a flat camera needs the same from anywhere; what is not known, broken or a point needs everything" {
    const matrix = math.mul(math.lookToRh(math.vec3(0, 50, 0), math.vec3(0, -1, 0), math.vec3(0, 0, 1)), math.orthographicOffCenterRh(-16, 16, 9, -9, 0.1, 100));
    const view = View.of(matrix, .{ 0, 50, 0 }, 1600, 900, 0);
    try std.testing.expect(view.flat);
    const box = Box{ .min = .{ -1, 0, -1 }, .max = .{ 1, 0, 1 } };
    const here = texture_need.sightOf(&view, box, math.identity(), true);
    try std.testing.expectApproxEqAbs(@as(f32, 0.02), here.pixel, 1e-5);
    try std.testing.expectEqual(here.pixel, texture_need.sightOf(&view, box, math.translation(9, -30, 3), true).pixel);

    const missing = -std.math.inf(f32);
    try std.testing.expectEqual(missing, here.levelOf(0, 11, 0));
    try std.testing.expectEqual(missing, here.levelOf(std.math.nan(f32), 11, 0));
    const walk = (Shot{ .eye = .{ 0, 0, 4 }, .forward = .{ 0, 0, -1 } }).seen();
    for ([_]math.Mat{ math.scaling(0, 0, 0), math.scaling(std.math.nan(f32), 1, 1), math.translation(std.math.inf(f32), 0, 0) }) |broken| {
        try std.testing.expectEqual(missing, texture_need.sightOf(&walk, box, broken, true).levelOf(1, 11, 0));
    }
    // A box pulled out of square is measured by the ball around it: nearer, never farther.
    var pulled = math.translation(0, 0, -20);
    pulled[1][0] = 0.8;
    const square = texture_need.sightOf(&walk, box, math.translation(0, 0, -20), true);
    try std.testing.expect(texture_need.sightOf(&walk, box, pulled, true).pixel <= square.pixel);
}
