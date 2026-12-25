//! Effects drawn the simple way, as a browser and a small graphics card draw
//! them: every one is there, and none asks for what such a card cannot give.
const std = @import("std");
const Studio = @import("effects_studio.zig").Studio;
const support = @import("render_test_support.zig");
const reference_picture = @import("reference_picture.zig");
const budget = @import("../effects/budget.zig");
const ready = @import("../effects/ready.zig");
const pipeline_share = @import("pipeline_share.zig");

const testing = std.testing;
const allocator = testing.allocator;

/// A fire in a box, with a green dot to be seen where the box is not.
const fire =
    \\{"length": 2, "loop": true,
    \\ "emitters": [{"name": "green", "burst": 1, "life": 2, "size": 1.2, "shape": {"kind": "point"}, "speed": 0,
    \\   "offset": [0, 0.8, 0], "color": "#00ff20", "lit": 0, "sprite": "soft"}],
    \\ "fluids": [{"name": "flames", "size": [1.6, 2.4, 1.6], "cells": 48, "instead": "green",
    \\   "pours": [{"radius": 0.3, "fuel": 14}], "lift": 14, "cooling": 5}]}
;

/// Nothing but what bends.
const wave =
    \\{"length": 2, "emitters": [{"name": "front", "burst": 1, "life": 2, "offset": [0, 1.2, 0], "sprite": "wave", "size": 3, "distort": 1.6}],
    \\ "ribbons": [{"name": "heat", "from": [0, 0, 0], "to": [0, 1, 0], "distort": 1}]}
;

fn greens(pixels: []const u8) usize {
    var count: usize = 0;
    for (0..pixels.len / 4) |at| {
        const pixel = pixels[at * 4 ..][0..4];
        if (@as(u32, pixel[1]) > @as(u32, pixel[0]) + 60 and @as(u32, pixel[1]) > @as(u32, pixel[2]) + 60) count += 1;
    }
    return count;
}

test "effects: drawn the simple way a live fire is what stands in for it, and nothing bends the picture" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    const own = &studio.renderer.effect_draw;
    const still = try studio.picture(320, 200);
    defer allocator.free(still);
    studio.system.simple = true;
    try studio.put("wave", wave);
    const bending = try studio.play(&.{ .name = "wave" });
    studio.run(10);
    const calm = try studio.picture(320, 200);
    defer allocator.free(calm);
    errdefer std.debug.print("{d} bytes of the picture changed\n", .{support.differingBytes(still, calm)});
    try reference_picture.expectSame(still, calm);
    try testing.expect(!own.needsCopy());
    _ = studio.system.stop(bending, .now);

    try studio.put("burn", fire);
    _ = try studio.play(&.{ .name = "burn", .seed = 3 });
    studio.run(60);
    const burning = try studio.picture(320, 200);
    defer allocator.free(burning);
    errdefer std.debug.print("{d} green, {d} live\n", .{ greens(burning), own.airs.wanted_count });
    try testing.expectEqual(@as(usize, 0), own.airs.wanted_count);
    try testing.expect(greens(burning) > 300);
    // Turned off again, all of it is there.
    studio.system.simple = false;
    const whole = try studio.picture(320, 200);
    defer allocator.free(whole);
    try testing.expectEqual(@as(usize, 1), own.airs.wanted_count);
    try testing.expect(greens(whole) < 30);
}

test "effects: drawn the simple way they make no program for what they do not draw" {
    var counts: [2]usize = undefined;
    for ([_]bool{ false, true }, &counts) |simple, *count| {
        var studio = try Studio.init(.day);
        defer studio.deinit();
        try studio.frame(320, 180);
        const before = pipeline_share.counts(studio.device.device);
        studio.system.simple = simple;
        studio.system.library.expect("fuel_blast");
        try studio.frame(320, 180);
        const after = pipeline_share.counts(studio.device.device);
        count.* = after.asked.get(.compute_pipeline) - before.asked.get(.compute_pipeline);
    }
    errdefer std.debug.print("{d} compute programs, and {d} the simple way\n", .{ counts[0], counts[1] });
    try testing.expect(counts[1] > 0 and counts[1] + 10 < counts[0]);
}

test "effects: drawn the simple way sixteen of their lights light a picture, the strongest of them" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    try studio.put("lamp",
        \\{"length": 1, "loop": true, "lights": [{"name": "lamp", "color": "#ffffff", "strength": 3, "range": 4}]}
    );
    for (0..40) |number| _ = try studio.play(&.{ .name = "lamp", .size = if (number < 24) 0.2 else 1, .place = .{ .position = .{ @as(f32, @floatFromInt(number % 8)) - 4, 1, -@as(f32, @floatFromInt(number / 8)) * 0.5 } } });
    studio.run(5);
    var lit: [2]u32 = undefined;
    for ([_]bool{ false, true }, &lit) |simple, *count| {
        studio.system.simple = simple;
        try studio.frame(320, 180);
        count.* = @intCast(studio.renderer.effect_draw.lights);
    }
    try testing.expectEqual([2]u32{ 40, 16 }, lit);
}

test "effects: where no pass can be timed, the graphics card is taken for a small one" {
    var studio = try Studio.init(.day);
    defer studio.deinit();
    try studio.put("cloud",
        \\{"length": 2, "loop": true, "warm": 2,
        \\ "emitters": [{"name": "puffs", "rate": 60, "life": 2, "size": 2, "shape": {"kind": "box", "size": [3, 2, 1]}, "speed": 0,
        \\   "offset": [0, 1.2, 0], "color": "#80808040", "lit": 0, "sprite": "soft"}]}
    );
    _ = try studio.play(&.{ .name = "cloud" });
    studio.run(4);
    const own = &studio.renderer.effect_draw;
    own.halving = .never;
    own.meter.clock.cannot = true;
    try studio.frame(320, 200);
    const small = studio.system.costs.ms;
    own.meter.rates = .{};
    own.meter.clock.cannot = false;
    try studio.frame(320, 200);
    errdefer std.debug.print("{d} ms on a small card, {d} on one that will be timed\n", .{ small, studio.system.costs.ms });
    try testing.expectApproxEqRel(budget.small_card / budget.unknown_card * studio.system.costs.ms, small, 0.05);
}

test "effects: every ready effect shows the simple way too" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    studio.system.simple = true;
    studio.eye = .lookingAt(@Vector(4, f32){ 0, 1.6, 6, 1 }, @Vector(4, f32){ 0, 1, 0, 1 });
    const still = try studio.picture(320, 200);
    defer allocator.free(still);
    var unseen: usize = 0;
    for (&ready.all) |*one| {
        const handle = try studio.play(&.{ .name = one.name, .seed = 7, .target = .{ .place = .{ 1.5, 1.4, -1 } } });
        var most: usize = 0;
        for ([_]usize{ 3, 15, 42 }, 0..) |ticks, turn| {
            // (Carried along: a blade that rests leaves no trail.)
            for (0..ticks) |tick| {
                _ = studio.system.move(handle, .{ .position = .{ @as(f32, @floatFromInt(tick)) / 15 - @as(f32, @floatFromInt(turn)), 0.6, 0 } });
                studio.run(1);
            }
            const pixels = try studio.picture(320, 200);
            defer allocator.free(pixels);
            most = @max(most, support.differingBytes(still, pixels));
        }
        _ = studio.system.stop(handle, .now);
        // (What only throws light or leaves a mark changes the floor.)
        if (most < 400) {
            std.debug.print("{s}: {d} bytes changed at most\n", .{ one.name, most });
            unseen += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), unseen);
}
