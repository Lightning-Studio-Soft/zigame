//! Close and far, drawn (docs/RENDERING.md → "Close and far"): a detail map up
//! close, maps laid larger and in patches so that no tile shows, and a layout
//! in metres where a mesh has none.
//!
//! These need a GPU; without an adapter they skip.
const std = @import("std");
const world_renderer = @import("world_renderer.zig");
const surface_render = @import("surface_render_tests.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const expect = std.testing.expect;
const EntityCamera = world_renderer.EntityCamera;
const Material = components.MaterialComponent;
const Shot = surface_render.Shot;
const Slab = surface_render.Slab;
const Texel = surface_render.Texel;
const size = surface_render.size;
const metres = surface_render.metres;

/// From far over the floor, `span` metres of it from edge to edge: every point
/// of it is seen from the same side.
fn above(span: f32) EntityCamera {
    return .{ .pos = .{ 0, 400, 0, 0 }, .forward = .{ 0, -1, 0, 0 }, .up = .{ 0, 0, -1, 0 }, .fov_y = 0.55, .near = 100, .far = 500, .mode = .orthographic, .ortho_size = span / 2 };
}

fn lookingAt(eye: [3]f32, target: [3]f32) EntityCamera {
    const way = math.normalize3(math.vec3(target[0] - eye[0], target[1] - eye[1], target[2] - eye[2]));
    return .{ .pos = .{ eye[0], eye[1], eye[2], 0 }, .forward = way, .up = .{ 0, 1, 0, 0 }, .fov_y = 0.55, .near = 0.05, .far = 100 };
}

/// Whether a point of the picture has pixels all round it.
fn inside(point: [2]f32) bool {
    return @min(point[0], point[1]) > 4 and @max(point[0], point[1]) < size - 4;
}

fn unlit(texture: []const u8, base: Material) Material {
    var out = base;
    out.unlit = true;
    out.setBaseColorTexture(texture);
    return out;
}

/// The mean and the spread (standard deviation) of a picture.
fn mean(shot: Shot) [2]f32 {
    var total: f64 = 0;
    var squares: f64 = 0;
    for (0..size) |y| for (0..size) |x| {
        const value: f64 = shot.luma(x, y);
        total += value;
        squares += value * value;
    };
    const middle = total / (size * size);
    return .{ @floatCast(middle), @floatCast(@sqrt(@max(squares / (size * size) - middle * middle, 0))) };
}

/// The light in a picture on average, before it was made into colours: those
/// of a lit surface are tone-mapped too (`tonemap.wgsl`, ACES).
pub fn meanLight(shot: Shot, lit: bool) f32 {
    var total: f64 = 0;
    for (0..size) |y| for (0..size) |x| {
        const shown = std.math.pow(f64, shot.luma(x, y) / 255, 2.2);
        if (lit) {
            // Solved for x: (2.51 x^2 + 0.03 x) / (2.43 x^2 + 0.59 x + 0.14).
            const two = 2.51 - shown * 2.43;
            const one = 0.03 - shown * 0.59;
            total += (-one + @sqrt(one * one + 4 * two * shown * 0.14)) / (2 * two);
        } else total += shown;
    };
    return @floatCast(total / (size * size));
}

/// How far a pixel is on average from the one `shift` to its right.
fn awayFromShifted(shot: Shot, shift: usize) f32 {
    var total: f64 = 0;
    for (0..size) |y| for (0..size - shift) |x| {
        total += @abs(shot.luma(x, y) - shot.luma(x + shift, y));
    };
    return @floatCast(total / @as(f64, @floatFromInt(size * (size - shift))));
}

/// Soft blobs that repeat with the picture, no two of them alike.
fn blobs(u: f32, v: f32) Texel {
    const waves = [_][3]f32{ .{ 3, 2, 1 }, .{ 4, -3, 2.3 }, .{ -2, 5, 4.1 }, .{ 6, 1, 0.4 }, .{ 1, 7, 5.2 } };
    var total: f32 = 0;
    for (waves) |wave| total += @cos((wave[0] * u + wave[1] * v) * std.math.tau + wave[2]);
    return @splat(0.5 + 0.16 * total);
}

/// Waves both ways, 16 to a picture, that lean by 0.4 at the most.
fn ripples(u: f32, v: f32) Texel {
    const lean = [2]f32{ 0.4 * @cos(u * 16 * std.math.tau), 0.4 * @cos(v * 16 * std.math.tau) };
    const long = @sqrt(lean[0] * lean[0] + lean[1] * lean[1] + 1);
    return .{ (lean[0] / long + 1) / 2, (lean[1] / long + 1) / 2, (1 / long + 1) / 2 };
}

/// A round bump in the middle of the picture, as a normal map: green is up the
/// picture, against v.
fn bump(u: f32, v: f32) Texel {
    const across = (u - 0.5) * 2;
    const down = (v - 0.5) * 2;
    const raised = across * across + down * down < 0.8;
    const lean = [2]f32{ if (raised) across else 0, if (raised) -down else 0 };
    const long = @sqrt(lean[0] * lean[0] + lean[1] * lean[1] + 1);
    return .{ (lean[0] / long + 1) / 2, (lean[1] / long + 1) / 2, (1 / long + 1) / 2 };
}

/// A gray for each quarter of the picture.
fn quarters(u: f32, v: f32) Texel {
    const at = @as(f32, if (@mod(u, 1) < 0.5) 0 else 1) + @as(f32, if (@mod(v, 1) < 0.5) 0 else 2);
    return @splat(0.95 - at * 0.25);
}

test "close and far: what grit does to the light is the same from afar as what it adds up to near" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.paint("grit", ripples);
    // A smooth black floor. It would have to lean by 15 degrees to mirror the
    // sun into a camera right over it, and its grit does.
    try slab.sunAt(60);
    var look = Material{ .base_color = .{ 0, 0, 0, 1 }, .roughness = 0.2, .detail_scale = 32 };
    const smooth = try slab.shoot(look, above(metres));
    defer smooth.deinit();
    look.setDetailNormalTexture("assets/grit.png");
    // Two waves of 4 mm, and 512 of them at a pixel each.
    const near = try slab.shoot(look, above(metres / 256.0));
    defer near.deinit();
    const far = try slab.shoot(look, above(metres));
    defer far.deinit();
    const light = [3]f32{ meanLight(near, true), meanLight(far, true), meanLight(smooth, true) };
    std.debug.print("close and far: grit mirrors {d:.4} of light near, {d:.4} far, a smooth floor {d:.4}; spread {d:.1} near, {d:.1} far\n", .{ light[0], light[1], light[2], mean(near)[1], mean(far)[1] });
    // Near it is glints, far it is even.
    try expect(mean(near)[1] > 15 and mean(far)[1] < 3);
    try expect(light[0] > 4 * light[2]);
    try expect(@abs(light[1] - light[0]) < 0.35 * light[0]);
}

test "close and far: far off the maps are laid larger, and near they are as they were" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.paint("blobs", blobs);
    // 256 times over the floor: two pixels each.
    var look = unlit("assets/blobs.png", .{ .uv_scale = .{ 256, 256, 0, 0 } });
    const gray = try slab.shoot(look, above(metres));
    defer gray.deinit();
    look.far_scale = 4;
    const larger = try slab.shoot(look, above(metres));
    defer larger.deinit();
    std.debug.print("close and far: two pixels a repeat spread {d:.1}, laid larger {d:.1}\n", .{ mean(gray)[1], mean(larger)[1] });
    try expect(mean(gray)[1] < 4 and mean(larger)[1] > 20);
    try expect(@abs(meanLight(gray, false) - meanLight(larger, false)) < 0.03);
    // A repeat over the whole picture, and half of one more.
    look.uv_scale = .{ 1, 1, 0, 0 };
    const near = try slab.shoot(look, above(metres * 0.75));
    defer near.deinit();
    look.far_scale = 0;
    const plain = try slab.shoot(look, above(metres * 0.75));
    defer plain.deinit();
    try expect(near.furthest(plain) <= 1);
}

test "close and far: the maps grow with how far they are, not as the eye turns" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.paint("blobs", blobs);
    // Half way from maps laid four times larger to sixteen times, through a
    // lens so wide that a point at its side is much farther than it is deep.
    const look = unlit("assets/blobs.png", .{ .uv_scale = .{ 16, 16, 0, 0 }, .far_scale = 4 });
    const eye = [3]f32{ 0, 0.9, 1.3 };
    var ahead = lookingAt(eye, .{ 0, 0, 0 });
    var aside = lookingAt(eye, .{ 1.3, 0, 0 });
    ahead.fov_y = 2;
    aside.fov_y = 2;
    const one = try slab.shoot(look, ahead);
    defer one.deinit();
    const other = try slab.shoot(look, aside);
    defer other.deinit();
    var seen: usize = 0;
    var total: f32 = 0;
    for (0..60) |row| for (0..34) |column| {
        const point = [3]f32{ (@as(f32, @floatFromInt(column)) - 29.5) / 60 * metres, 0, (@as(f32, @floatFromInt(row)) - 29.5) / 60 * metres };
        const here = surface_render.pixelOf(&ahead, point);
        const there = surface_render.pixelOf(&aside, point);
        if (!inside(here) or !inside(there)) continue;
        seen += 1;
        total += @abs(one.between(here) - other.between(there));
    };
    const off = total / @as(f32, @floatFromInt(seen));
    std.debug.print("close and far: {d} points of a floor are {d:.2} levels from what they were before the eye turned\n", .{ seen, off });
    try expect(seen > 200 and off < 4);
}

test "close and far: in patches no repeat shows, and the picture is as sharp" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.paint("blobs", blobs);
    // 64 pixels a repeat.
    var look = unlit("assets/blobs.png", .{ .uv_scale = .{ 8, 8, 0, 0 } });
    const tiled = try slab.shoot(look, above(metres));
    defer tiled.deinit();
    look.tiling = .scattered;
    const scattered = try slab.shoot(look, above(metres));
    defer scattered.deinit();
    const one = awayFromShifted(tiled, size / 8);
    const other = awayFromShifted(scattered, size / 8);
    std.debug.print("close and far: a repeat is {d:.2} from the next one, in patches {d:.2}; mean {d:.1} and {d:.1}, spread {d:.1} and {d:.1}\n", .{ one, other, mean(tiled)[0], mean(scattered)[0], mean(tiled)[1], mean(scattered)[1] });
    try expect(one < 1 and other > 15);
    try expect(@abs(meanLight(tiled, false) - meanLight(scattered, false)) < 0.04);
    try expect(mean(scattered)[1] > mean(tiled)[1] * 0.8);
}

/// One side of a box: where it faces, and the ways to the right and down for
/// someone before it.
const Side = struct { out: [3]f32, right: [3]f32, down: [3]f32 };
const sides = [_]Side{
    .{ .out = .{ 0, 0, 1 }, .right = .{ 1, 0, 0 }, .down = .{ 0, -1, 0 } },
    .{ .out = .{ 0, 0, -1 }, .right = .{ -1, 0, 0 }, .down = .{ 0, -1, 0 } },
    .{ .out = .{ 1, 0, 0 }, .right = .{ 0, 0, -1 }, .down = .{ 0, -1, 0 } },
    .{ .out = .{ -1, 0, 0 }, .right = .{ 0, 0, 1 }, .down = .{ 0, -1, 0 } },
    .{ .out = .{ 0, 1, 0 }, .right = .{ 1, 0, 0 }, .down = .{ 0, 0, 1 } },
};

fn plus(point: [3]f32, way: [3]f32, far: f32) [3]f32 {
    return .{ point[0] + way[0] * far, point[1] + way[1] * far, point[2] + way[2] * far };
}

fn dot(one: [3]f32, other: [3]f32) f32 {
    return one[0] * other[0] + one[1] * other[1] + one[2] * other[2];
}

/// `point` of a thing where `transform` puts it, its scale left out.
fn placed(transform: Transform, point: [3]f32) [3]f32 {
    const matrix = transform.withScale(1).toMat4();
    var out: [3]f32 = .{ matrix[3][0], matrix[3][1], matrix[3][2] };
    inline for (0..3) |axis| out = plus(out, .{ matrix[axis][0], matrix[axis][1], matrix[axis][2] }, point[axis]);
    return out;
}

test "close and far: a layout in metres is square on every side of a box of any shape, and an object's goes with it" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.paint("quarters", quarters);
    try slab.box();
    const shape = [3]f32{ 3, 1, 2 };
    const still = Transform.ident.withScaleVec(math.vec3(shape[0], shape[1], shape[2]));
    const turned = still.translate(math.vec3(1.3, 0.2, -0.7)).withRotation(math.normalize3(math.vec3(0.2, 0.9, 0.1)), 0.6);
    var look = unlit("assets/quarters.png", .{ .uv_scale = .{ 1.25, 1.25, 0, 0 } });
    var worst: f32 = 0;
    for ([_]Transform{ still, turned }, [_]components.MaterialMapping{ .world, .object }) |transform, mapping| {
        try slab.world.setComponent(slab.floor, Transform, transform);
        look.mapping = mapping;
        try slab.wear(look);
        for (sides) |side| {
            const middle = [3]f32{ side.out[0] * shape[0] / 2, side.out[1] * shape[1] / 2, side.out[2] * shape[2] / 2 };
            const at = placed(transform, middle);
            const from = placed(transform, plus(plus(middle, side.out, 3), side.down, -0.4));
            var camera = EntityCamera.lookingAt(math.vec3(from[0], from[1], from[2]), math.vec3(at[0], at[1], at[2]));
            if (side.out[1] != 0) {
                const up = placed(transform, .{ 0, 0, -1 });
                const root = placed(transform, .{ 0, 0, 0 });
                camera.up = math.vec3(up[0] - root[0], up[1] - root[1], up[2] - root[2]);
            }
            const shot = try slab.draw(camera);
            defer shot.deinit();
            for ([_]f32{ -0.3, -0.12, 0.11, 0.32 }) |right| for ([_]f32{ -0.3, -0.1, 0.12, 0.3 }) |down| {
                const point = plus(plus(middle, side.right, right), side.down, down);
                const seen = shot.at(&camera, placed(transform, point));
                const u = dot(point, side.right) * look.uv_scale[0];
                const v = dot(point, side.down) * look.uv_scale[1];
                const away = @abs(seen - quarters(u, v)[0] * 255);
                worst = @max(worst, away);
                if (away > 10) std.debug.print("close and far: {t} side {any} right {d} down {d}: {d:.0}, not {d:.0}\n", .{ mapping, side.out, right, down, seen, quarters(u, v)[0] * 255 });
            };
        }
    }
    std.debug.print("close and far: 160 points of two boxes are {d:.1} levels off at most\n", .{worst});
    try expect(worst < 10);
}

test "close and far: ground laid out by its own place stays as it is while something else moves" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.paint("quarters", quarters);
    const ground = try slab.world.createNamedEntity("Ground");
    try slab.world.setComponent(ground, Transform, .{});
    try slab.world.setComponent(ground, components.Terrain, .{ .size = metres * 2, .resolution = 4, .height = 0 });
    try slab.world.setComponent(ground, Material, unlit("assets/quarters.png", .{ .mapping = .object }));
    // The only mesh of the scene, out of the picture.
    try slab.world.setComponent(slab.floor, Transform, Transform.ident.translate(math.vec3(90, 0, 0)));
    const one = try slab.draw(above(metres));
    defer one.deinit();
    try slab.world.setComponent(slab.floor, Transform, Transform.ident.translate(math.vec3(90.3, 0, 0.2)));
    const other = try slab.draw(above(metres));
    defer other.deinit();
    try expect(mean(one)[1] > 20);
    try std.testing.expectEqual(@as(u8, 0), one.furthest(other));
}

test "close and far: a bump is a bump on every side, whatever lays it out" {
    var slab: Slab = undefined;
    try slab.init();
    defer slab.deinit();
    try slab.paint("bump", bump);
    try slab.box();
    try slab.world.setComponent(slab.floor, Transform, Transform.ident.withScale(2));
    const Way = enum { plain, detail, metres };
    for (std.enums.values(Way)) |way| {
        var look = Material{ .base_color = .{ 0.5, 0.5, 0.5, 1 }, .roughness = 1 };
        // The bump's middle, from the middle of the side, and half its width.
        var middle: f32 = 0;
        var half: f32 = 0.5;
        switch (way) {
            .plain => look.setNormalTexture("assets/bump.png"),
            .detail => {
                look.setDetailNormalTexture("assets/bump.png");
                look.detail_scale = 1;
            },
            .metres => {
                look.setNormalTexture("assets/bump.png");
                look.mapping = .world;
                middle = 0.5;
                half = 0.25;
            },
        }
        try slab.wear(look);
        for (sides) |side| for ([_][3]f32{ side.right, side.down }, 0..) |along, which| {
            // Light from over the side and half from `along`.
            const from = plus(side.out, along, 0.7);
            try slab.sunFrom(from);
            var camera = EntityCamera.lookingAt(math.vec3(side.out[0] * 5, side.out[1] * 5, side.out[2] * 5), math.vec3(0, 0, 0));
            if (side.out[1] != 0) camera.up = math.vec3(0, 0, -1);
            const shot = try slab.draw(camera);
            defer shot.deinit();
            const at = plus(plus(side.out, side.right, middle), side.down, middle);
            const toward = shot.at(&camera, plus(at, along, half));
            const away = shot.at(&camera, plus(at, along, -half));
            if (toward < away + 15) std.debug.print("close and far: {t}, side {any}, light {d}: {d:.0} to it, {d:.0} from it\n", .{ way, side.out, which, toward, away });
            try expect(toward > away + 15);
        };
    }
}
