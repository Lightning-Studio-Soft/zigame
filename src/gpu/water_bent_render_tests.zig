//! **What stands in water one sees into is where the bent light shows it**
//! (docs/RENDERING.md → "Water one sees into"). Round rocks stand half out of still
//! water, just out of it, just under it and deep in it. What every pixel must show is
//! worked out here without a picture: the look goes in a straight line to the surface,
//! is bent there, and ends on a rock or on the floor.
const std = @import("std");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const fixture = @import("water_look_fixture.zig");
const headless = @import("headless.zig");
const support = @import("render_test_support.zig");

const allocator = std.testing.allocator;
const wide = 480;
const tall = 270;

/// Each one's middle, and how thick it is.
const rocks = [_][4]f32{ .{ -1.6, -0.35, -2, 2 }, .{ 1, -0.75, -2.2, 1.7 }, .{ 3.2, -1, -2, 1.7 }, .{ 0, -1.3, 0.6, 1 } };

/// How far `from` is from the first rock along `way`, or null when it meets none.
fn toRock(from: math.Vec, way: math.Vec) ?f32 {
    var nearest: ?f32 = null;
    for (rocks) |rock| {
        const off = from - math.vec3(rock[0], rock[1], rock[2]);
        const along = math.dot3(off, way)[0];
        const inside = along * along - math.dot3(off, off)[0] + rock[3] * rock[3] / 4;
        if (inside <= 0) continue;
        const far = -along - @sqrt(inside);
        if (far > 0 and (nearest == null or far < nearest.?)) nearest = far;
    }
    return nearest;
}

/// Whether a look along `way` from `eye` ends on a rock, with still water at y = 0 and
/// the floor `deep` under it. Null where that is not told here: over the water, and too
/// far off.
fn endsOnRock(eye: math.Vec, way: math.Vec, deep: f32) ?bool {
    if (way[1] > -0.05) return null;
    const surface = -eye[1] / way[1];
    if (surface > 20) return null;
    if (toRock(eye, way)) |rock| if (rock < surface) return true;
    // The law of Snell for a flat surface.
    const across = @sqrt(1 - way[1] * way[1]) / 1.33;
    const level = math.normalize3(math.vec3(way[0], 0, way[2]));
    const bent = level * math.splat3(across) + math.vec3(0, -@sqrt(1 - across * across), 0);
    const rock = toRock(eye + way * math.splat3(surface), bent) orelse return false;
    return rock < -deep / bent[1];
}

/// How many pixels show a rock where the floor should be, or the floor where a rock
/// should be, and how many show a rock as they should. The two next to an outline
/// are left out.
fn compare(pixels: []const u8, camera: anytype, deep: f32) [2]u32 {
    const side = math.normalize3(math.cross3(camera.forward, math.vec3_up));
    const up = math.cross3(side, camera.forward);
    const lens = @tan(camera.fov_y / 2);
    const told = struct {
        var rock: [wide * tall]?bool = undefined;
    };
    for (0..tall) |row| for (0..wide) |column| {
        const right = (@as(f32, @floatFromInt(column)) + 0.5) / wide * 2 - 1;
        const over = 1 - (@as(f32, @floatFromInt(row)) + 0.5) / tall * 2;
        told.rock[row * wide + column] = endsOnRock(camera.pos, math.normalize3(camera.forward + side * math.splat3(right * lens * wide / tall) + up * math.splat3(over * lens)), deep);
    };
    var wrong: u32 = 0;
    var right: u32 = 0;
    for (2..tall - 2) |row| for (2..wide - 2) |column| {
        const rock = told.rock[row * wide + column] orelse continue;
        const alone = for (0..25) |index| {
            if (told.rock[(row + index / 5 - 2) * wide + column + index % 5 - 2] != rock) break false;
        } else true;
        if (!alone) continue;
        const pixel = pixels[(row * wide + column) * 4 ..][0..3];
        // Rocks shine red here and the floor green.
        if ((pixel[0] > pixel[1]) != rock) wrong += 1 else right += @intFromBool(rock);
    };
    return .{ wrong, right };
}

test "water bent: every rock is seen once, where the bent light shows it" {
    var stage = try fixture.day();
    defer stage.deinit();
    try fixture.needsAll(&stage.renderer.pipeline);
    for (rocks) |rock| try stage.thing("sphere", rock[0..3].*, @splat(rock[3]), .{ .base_color = .{ 0, 0, 0, 1 }, .roughness = 1, .emissive = .{ 0.8, 0, 0, 1 } });
    const floor = components.MaterialComponent{ .base_color = .{ 0, 0, 0, 1 }, .roughness = 1, .emissive = .{ 0, 0.8, 0, 1 } };
    // A deeper floor first, and then one over it.
    try stage.thing("cube", .{ 0, -4, 0 }, .{ 90, 1, 90 }, floor);
    _ = try fixture.water(&stage, 0, .{ .size = .{ 80, 80, 0, 0 }, .resolution = 8, .wave_height = 0, .clarity = 60, .foam = 0, .chop = 0, .caustics = 0, .wetness = 0 });
    var all = true;
    for ([_]f32{ 3.5, 1.6, 0.7 }) |deep| {
        if (deep < 3) try stage.thing("cube", .{ 0, -deep - 0.5, 0 }, .{ 90, 1, 90 }, floor);
        for ([_][2][3]f32{
            .{ .{ 0, 1.7, 4.2 }, .{ 0, -0.5, -2 } },
            .{ .{ 0, 3.6, 2.4 }, .{ 0, -0.6, -2 } },
            .{ .{ 2.6, 0.8, 3.2 }, .{ -0.6, -0.3, -2 } },
        }, 0..) |look, index| {
            const camera = fixture.lookingFrom(look[0], look[1]);
            const pixels = try headless.renderToPixelsWithSettings(allocator, &stage.renderer, stage.device.instance, &stage.world, camera.camera(), wide, tall, stage.time, null, stage.settings);
            defer allocator.free(pixels);
            const wrong, const right = compare(pixels, camera, deep);
            // From low over the water the light of some pixels ends below the picture's edge.
            const least: u32 = if (index == 2) 8 else 50;
            const good = right > 1000 and wrong * least < right;
            all = all and good;
            if (!good or support.printMode()) std.debug.print("\n[water bent] floor at {d} m, look {d}: {d} pixels are wrong, {d} show a rock where one is\n", .{ deep, index, wrong, right });
        }
    }
    try std.testing.expect(all);
}
