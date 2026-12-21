//! Where a terrain's materials lie (`ground_rules.zig`): a range with soft
//! ends, rows covering the rows before them, a mask read as a sampler reads it.
const std = @import("std");
const ground_rules = @import("ground_rules.zig");
const terrain_materials = @import("../components/terrain_materials.zig");

const expect = std.testing.expect;
const expectApprox = std.testing.expectApproxEqAbs;
const GroundMaterial = terrain_materials.GroundMaterial;

fn flatAt(height: f32) ground_rules.Point {
    return .{ .slope = 0, .height = height, .x = 0, .z = 0, .u = 0.5, .v = 0.5 };
}

test "ground_rules: a range is whole inside, nothing outside, half at each end, and an open end does not fade" {
    try expectApprox(@as(f32, 1), ground_rules.within(40, 30, 60, 10, false, false), 1e-6);
    try expectApprox(@as(f32, 0), ground_rules.within(20, 30, 60, 10, false, false), 1e-6);
    try expectApprox(@as(f32, 0.5), ground_rules.within(30, 30, 60, 10, false, false), 1e-6);
    try expectApprox(@as(f32, 0.5), ground_rules.within(60, 30, 60, 10, false, false), 1e-6);
    try expectApprox(@as(f32, 0), ground_rules.within(70, 30, 60, 10, false, false), 1e-6);
    // No blend is a step.
    try expectApprox(@as(f32, 1), ground_rules.within(30, 30, 60, 0, false, false), 1e-6);
    try expectApprox(@as(f32, 0), ground_rules.within(29.9, 30, 60, 0, false, false), 1e-6);
    // From flat: flat ground is wholly in, not half.
    try expectApprox(@as(f32, 1), ground_rules.within(0, 0, 30, 10, true, false), 1e-6);
    try expectApprox(@as(f32, 1), ground_rules.within(90, 30, 90, 10, false, true), 1e-6);
}

test "ground_rules: the shares add up to one, and a later row covers the ones before it" {
    var rows: [3]GroundMaterial = .{ .{}, .{}, .{} };
    rows[0].height_max = 100; // low ground
    rows[1].slope_min = 30; // rock
    rows[2].height_min = 500; // snow
    rows[2].slope_max = 50;
    const masks = [_]?*const ground_rules.Mask{ null, null, null };
    for ([_]f32{ 0, 50, 99, 300, 700 }) |height| for ([_]f32{ 0, 20, 45, 80 }) |slope| {
        var point = flatAt(height);
        point.slope = slope;
        const shares = ground_rules.shares(&rows, &masks, point);
        var sum: f32 = 0;
        for (shares) |share| sum += share;
        try expectApprox(@as(f32, 1), sum, 1e-5);
    };
    // High and gentle: snow alone, whatever lies under it.
    var snow = flatAt(800);
    snow.slope = 10;
    try expectApprox(@as(f32, 1), ground_rules.shares(&rows, &masks, snow)[3], 1e-5);
    // Mid height, steep: rock.
    var rock = flatAt(300);
    rock.slope = 60;
    try expectApprox(@as(f32, 1), ground_rules.shares(&rows, &masks, rock)[2], 1e-5);
    // Mid height, gentle: the terrain's own.
    try expectApprox(@as(f32, 1), ground_rules.shares(&rows, &masks, flatAt(300))[0], 1e-5);
}

test "ground_rules: a mask is read between its pixels and held at its edges, and a row whose mask is missing lies nowhere" {
    // Two pixels: black on the left, white on the right, in the green channel.
    const pixels = [_]u8{ 0, 0, 0, 255, 0, 255, 0, 255 };
    const mask = ground_rules.Mask{ .width = 2, .height = 1, .rgba = &pixels };
    try expectApprox(@as(f32, 0.5), mask.value(0.5, 0.5, .green), 1e-5);
    try expectApprox(@as(f32, 0), mask.value(0, 0.5, .green), 1e-5);
    try expectApprox(@as(f32, 1), mask.value(1, 0, .green), 1e-5);
    try expectApprox(@as(f32, 0), mask.value(1, 0, .red), 1e-5);
    var row = GroundMaterial{};
    row.setMask("path.png");
    row.mask_channel = .green;
    var right = flatAt(0);
    right.u = 1;
    try expectApprox(@as(f32, 1), ground_rules.rowWeight(&row, &mask, right), 1e-5);
    try expectApprox(@as(f32, 0), ground_rules.rowWeight(&row, null, right), 1e-5);
}

test "ground_rules: a height edge wavers smoothly, so a snow line is not a contour" {
    var lowest: f32 = 1;
    var highest: f32 = 0;
    var steepest: f32 = 0;
    var before = ground_rules.waver(-100, 7);
    var x: f32 = -100;
    while (x < 100) : (x += 0.25) {
        const here = ground_rules.waver(x, 7);
        lowest = @min(lowest, here);
        highest = @max(highest, here);
        steepest = @max(steepest, @abs(here - before));
        before = here;
    }
    try expect(lowest >= 0 and highest <= 1);
    try expect(highest - lowest > 0.3);
    try expect(steepest < 0.05);
}
