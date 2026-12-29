//! **Past the surface of water one sees into, on a real device** (docs/RENDERING.md
//! → "Under water"): the ground it wets is darker, and a camera in it sees through
//! water whether the surface is in the picture or not, as far down as it reaches.
//! Two places are kept as pictures where a folder `try-out` is there for them.
const std = @import("std");
const components = @import("../components/mod.zig");
const fixture = @import("water_look_fixture.zig");
const stage_fixture = @import("sky_stage_fixture.zig");
const reference_picture = @import("reference_picture.zig");
const support = @import("render_test_support.zig");

const allocator = std.testing.allocator;
const width = fixture.width;
const height = fixture.height;

const still = components.Water{ .size = .{ 200, 200, 0, 0 }, .resolution = 8, .wave_height = 0, .color = .{ 0.01, 0.14, 0.2, 1 }, .clarity = 5, .foam = 0, .chop = 0, .caustics = 0, .wetness = 0 };

fn bluer(color: [3]f64) f64 {
    return color[2] - color[0];
}

test "water, below: what is far off under water has its colour, and what is near its own" {
    var stage = try fixture.day();
    defer stage.deinit();
    try stage.thing("cube", .{ 0, -8.5, 0 }, .{ 200, 1, 200 }, fixture.rock);
    try stage.thing("cube", .{ -1.4, -2, -3 }, .{ 2, 3, 0.4 }, fixture.chalk);
    try stage.thing("cube", .{ 9, -2, -20 }, .{ 14, 12, 0.4 }, fixture.chalk);
    _ = try fixture.water(&stage, 0, still);
    stage.view = fixture.lookingFrom(.{ 0, -2, 0 }, .{ 0, -2, -3 });
    const pixels = try stage.picture();
    defer allocator.free(pixels);
    const near = stage_fixture.mean(pixels, width, width / 2 - 34, height / 2 - 5, 16, 10);
    const far = stage_fixture.mean(pixels, width, width / 2 + 25, height / 2 - 5, 16, 10);
    errdefer std.debug.print("\n[below] near {any}, far {any}\n", .{ near, far });
    if (support.printMode()) std.debug.print("\n[below] near {any}, far {any}\n", .{ near, far });
    // Both are white in the dry. The far one is darker, and has less red left for its blue.
    try std.testing.expect(near[1] > far[1] + 15);
    try std.testing.expect(near[0] * far[2] > 1.3 * far[0] * near[2]);
    try std.testing.expect(bluer(far) > 30);
}

test "water, below: a camera that looks straight down is under water too, and one under its floor is not" {
    var stage = try fixture.day();
    defer stage.deinit();
    try stage.thing("cube", .{ 0, -6.5, 0 }, .{ 200, 1, 200 }, fixture.chalk);
    const lake = try fixture.water(&stage, 0, still);
    stage.view = fixture.lookingFrom(.{ 0, -1.5, 0 }, .{ 0.01, -6, -0.6 });
    const under = try stage.picture();
    defer allocator.free(under);
    const there = stage.world.getComponentMut(lake, components.Water).?;
    there.depth = 1;
    const dry = try stage.picture();
    defer allocator.free(dry);
    // Flat water is a lid that keeps the sun out, so it is held against no water.
    stage.world.removeComponent(lake, components.Water);
    const flat = try stage.picture();
    defer allocator.free(flat);
    const seen = stage_fixture.mean(under, width, width / 2 - 10, height / 2 - 10, 20, 20);
    const plain = stage_fixture.mean(dry, width, width / 2 - 10, height / 2 - 10, 20, 20);
    errdefer std.debug.print("\n[below] under {any}, dry {any}\n", .{ seen, plain });
    if (support.printMode()) std.debug.print("\n[below] under {any}, dry {any}\n", .{ seen, plain });
    try std.testing.expect(bluer(seen) > bluer(plain) + 40);
    // Not one byte of it is left in the cellar under the lake.
    try reference_picture.expectSame(flat, dry);
}

test "water, below: the ground is wet up to a little over the edge, and no farther" {
    var stage = try fixture.day();
    defer stage.deinit();
    try fixture.slope(&stage, 0.2, fixture.sand);
    var lapping = still;
    lapping.wave_height = 0.1;
    const lake = try fixture.water(&stage, 0, lapping);
    // Straight down on the edge: a metre of the picture is about 13 pixels.
    stage.view = fixture.lookingFrom(.{ 0, 8, 0.01 }, .{ 0, 0, 0 });
    const dry = try stage.picture();
    defer allocator.free(dry);
    stage.world.getComponentMut(lake, components.Water).?.wetness = 1;
    const wet = try stage.picture();
    defer allocator.free(wet);
    // The land rises towards -X: just over the edge, and half a metre over it.
    var darker: [2]f64 = undefined;
    for (&darker, [2]u32{ width / 2 - 3, width / 2 - 45 }) |*less, x| less.* = stage_fixture.brightness(dry, x, height / 2 - 8, 3, 16) - stage_fixture.brightness(wet, x, height / 2 - 8, 3, 16);
    errdefer std.debug.print("\n[below] wet by {any}\n", .{darker});
    if (support.printMode()) std.debug.print("\n[below] wet by {any}\n", .{darker});
    try std.testing.expect(darker[0] > 15);
    try std.testing.expect(@abs(darker[1]) < 0.5);
}

test "water, below: a bay from under water and half out of it, kept to be looked at" {
    var stage = try fixture.day();
    defer stage.deinit();
    try fixture.beach(&stage);
    const bay = components.Water{ .size = .{ 400, 400, 0, 0 }, .resolution = 250, .wave_height = 0.12, .wave_length = 7, .color = .{ 0.01, 0.16, 0.2, 1 }, .clarity = 7, .direction = 170 };
    _ = try fixture.water(&stage, 0, bay);
    stage.time = 6;
    try fixture.photograph(&stage, "water-below.png", .{ 13, -0.9, 1 }, .{ 7, -0.75, -4.5 });
    try fixture.photograph(&stage, "water-below-up.png", .{ 22, -1.9, 1 }, .{ 16, 0.4, 5 });
    // The lens right where the large waves are.
    const level = components.water_mod.surfaceAt(&components.water_mod.waves(&bay), 9, 3, stage.time).height;
    try fixture.photograph(&stage, "water-half.png", .{ 9, level, 3 }, .{ 4, level - 0.1, -4 });
}
