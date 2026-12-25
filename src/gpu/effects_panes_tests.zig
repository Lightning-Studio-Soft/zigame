//! Effects among panes of glass and water (docs/EFFECTS.md -> "How it runs"):
//! what stands behind one is seen through it, and what stands before it is
//! not, whichever part of an effect it is.
const std = @import("std");
const Studio = @import("effects_studio.zig").Studio;
const effects_behind = @import("effects_behind.zig");
const support = @import("render_test_support.zig");
const world_camera = @import("world_camera.zig");
const look_at = @import("../effects/look_at.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const zm = @import("zmath");

const testing = std.testing;
const allocator = testing.allocator;

const width = 320;
const height = 240;

/// Nothing but a camera, a metre up and six from the middle, whose picture
/// goes through the post passes or straight to the screen.
fn emptyStudio(post: bool) !Studio {
    var studio = try Studio.init(.none);
    errdefer studio.deinit();
    if (!post) {
        const camera = world_camera.activeCameraEntity(&studio.world).?;
        studio.world.getComponentMut(camera, components.PostProcess).?.* = .{};
    }
    studio.eye = .lookingAt(math.vec3(0, 1, 6), math.vec3(0, 1, 0));
    return studio;
}

/// A red pane that lets half of what is behind it through.
fn addPane(studio: *Studio, place: [3]f32, size: [2]f32) !void {
    const pane = try studio.world.createEntity();
    try studio.world.setComponent(pane, Transform, .{ .position = math.vec3(place[0], place[1], place[2]), .scale = math.vec3(size[0], size[1], 0.05) });
    var mesh: components.MeshRenderer = .{ .cast_shadows = false };
    mesh.setMesh("cube");
    mesh.setMaterial("#ff0000");
    try studio.world.setComponent(pane, components.MeshRenderer, mesh);
    try studio.world.setComponent(pane, components.MaterialComponent, .{ .alpha = 0.5, .unlit = true });
}

/// The colour round `place` in a picture.
fn colorAt(studio: *const Studio, pixels: []const u8, place: [3]f32) [3]f64 {
    const view_proj = zm.mul(studio.eye.viewMatrix(), studio.eye.projectionMatrix(@as(f32, width) / height));
    const clip = zm.mul(math.vec4(place[0], place[1], place[2], 1), view_proj);
    const column: u32 = @intFromFloat((0.5 + 0.5 * clip[0] / clip[3]) * width);
    const row: u32 = @intFromFloat((0.5 - 0.5 * clip[1] / clip[3]) * height);
    return support.meanColor(pixels, width, column - 1, column + 2, row - 1, row + 2);
}

fn middleOf(studio: *Studio) ![3]f64 {
    const pixels = try studio.picture(width, height);
    defer allocator.free(pixels);
    return colorAt(studio, pixels, .{ 0, 1, 0 });
}

/// One part of an effect: white, as solid as it gets, and its middle a metre
/// over where the effect stands.
const Part = struct {
    name: []const u8,
    file: []const u8,
    /// Metres it is swung to the right while it plays.
    swung: f32 = 0,
    halves: bool = false,
    /// The pane is one of the draws that are kept from picture to picture.
    kept: bool = true,
    post: bool = false,
};

const cloud =
    \\{"length": 10, "emitters": [{"name": "puffs", "burst": 30, "life": 10, "offset": [0, 1, 0], "size": 1.5}]}
;

const solid_parts = [_]Part{
    .{ .name = "cloud", .file = cloud },
    .{ .name = "cloud_anew", .file = cloud, .kept = false },
    .{ .name = "cloud_as_light", .file = cloud, .post = true },
    .{ .name = "fog", .halves = true, .file =
    \\{"length": 10, "emitters": [{"name": "puffs", "burst": 30, "life": 10, "offset": [0, 1, 0], "size": 4}]}
    },
    .{ .name = "beam", .file =
    \\{"length": 10, "beams": [{"name": "ray", "toward": "place", "from": [-1.5, 1, 0], "to": [1.5, 1, 0], "width": 1.5, "blend": "alpha", "glow": 1}]}
    },
    .{ .name = "band", .swung = 2.4, .file =
    \\{"length": 10, "ribbons": [{"name": "path", "from": [0, 0.4, 0], "to": [0, 1.6, 0], "seconds": 2, "sprite": "beam", "blend": "alpha", "glow": 1}]}
    },
    .{ .name = "air", .post = true, .file =
    \\{"length": 10, "fluids": [{"name": "smoke", "size": [2, 2, 2], "cells": 24, "color": "#ffffff", "lit": false, "thick": 40, "lift": 0, "sink": 0, "fading": 0,
    \\  "pours": [{"place": [0, 1, 0], "radius": 0.6, "smoke": 60}]}]}
    },
};

/// The middle of the picture with `part` as far behind the middle of the world.
fn middleWith(studio: *Studio, part: *const Part, behind: f32) ![3]f64 {
    const from = -0.5 * part.swung;
    const handle = try studio.play(&.{ .name = part.name, .place = .{ .position = .{ from, 0, -behind } } });
    const ticks = 30;
    for (0..ticks) |tick| {
        const gone = @as(f32, @floatFromInt(tick + 1)) / ticks;
        _ = studio.system.move(handle, .{ .position = .{ from + gone * part.swung, 0, -behind } });
        studio.run(1);
    }
    const pixels = try studio.picture(width, height);
    defer allocator.free(pixels);
    var name: [48]u8 = undefined;
    look_at.save(allocator, try std.fmt.bufPrint(&name, "pane-{s}-{s}", .{ part.name, if (behind > 0) "behind" else "before" }), pixels, width, height);
    _ = studio.system.stop(handle, .now);
    studio.run(1);
    return colorAt(studio, pixels, .{ 0, 1, 0 });
}

test "effects: whatever stands behind a red pane is seen through it, and whatever stands before it is not" {
    for (&solid_parts) |*part| {
        var studio = try emptyStudio(part.post);
        defer studio.deinit();
        studio.renderer.keep_draws = part.kept;
        const own = &studio.renderer.effect_draw;
        own.halving = if (part.halves) .always else .never;
        try addPane(&studio, .{ 0, 1, 0 }, .{ 4, 3 });
        try studio.put(part.name, part.file);
        const pane = try middleOf(&studio);
        const behind = try middleWith(&studio, part, 3);
        try testing.expectEqual(@as(u32, 2), own.layers);
        try testing.expectEqual(part.halves, own.halves);
        const before = try middleWith(&studio, part, -1.5);
        try testing.expectEqual(@as(u32, 1), own.layers);
        errdefer std.debug.print("{s}: the pane {any}, with it behind {any}, with it before {any}\n", .{ part.name, pane, behind, before });
        // It shines through, and the pane reddens it.
        try testing.expect(behind[1] > pane[1] + 20);
        try testing.expect(behind[0] > behind[1] + 15);
        // Nothing of the pane is left where it covers it.
        try testing.expect(before[1] > pane[1] + 20);
        try testing.expect(before[0] < before[1] + 8);
    }
}

test "effects: what is under water is seen through it, what is over it or on its far shore is not" {
    for ([_]bool{ false, true }) |post| {
        var studio = try emptyStudio(post);
        defer studio.deinit();
        studio.eye = .lookingAt(math.vec3(0, 4, 8), math.vec3(0, 0, -2));
        const lake = try studio.world.createNamedEntity("Lake");
        try studio.world.setComponent(lake, Transform, Transform.ident);
        try studio.world.setComponent(lake, components.Water, .{ .size = .{ 20, 20, 0, 0 }, .resolution = 32, .wave_height = 0.1, .color = .{ 0.02, 0.15, 0.6, 1 } });
        try studio.world.setComponent(lake, components.MaterialComponent, .{ .alpha = 0.6, .unlit = true });
        const empty = try studio.picture(width, height);
        defer allocator.free(empty);
        try studio.put("puff",
            \\{"length": 10, "emitters": [{"name": "puffs", "burst": 30, "life": 10, "size": 1.2}]}
        );
        const under: [3]f32 = .{ -1.5, -1, 0 };
        const over: [3]f32 = .{ 1.5, 1, 0 };
        const shore: [3]f32 = .{ 0, 0.7, -11.5 };
        for ([_][3]f32{ under, over, shore }) |place| _ = try studio.play(&.{ .name = "puff", .place = .{ .position = place } });
        studio.run(2);
        const pixels = try studio.picture(width, height);
        defer allocator.free(pixels);
        look_at.save(allocator, if (post) "water-as-light" else "water", pixels, width, height);
        const water = colorAt(&studio, empty, under);
        const wet = colorAt(&studio, pixels, under);
        const dry = colorAt(&studio, pixels, over);
        const far = colorAt(&studio, pixels, shore);
        errdefer std.debug.print("water {any}, under it {any}, over it {any}, on its shore {any}\n", .{ water, wet, dry, far });
        try testing.expectEqual(@as(u32, 2), studio.renderer.effect_draw.layers);
        try testing.expect(wet[0] > water[0] + 20);
        try testing.expect(wet[2] > wet[0] + 20);
        try testing.expect(dry[0] > wet[0] + 20 and dry[2] < dry[0] + 8);
        try testing.expect(far[2] < far[0] + 8);
    }
}

/// Pixels that are far from what they were.
fn strayed(before: []const u8, after: []const u8) usize {
    var count: usize = 0;
    for (0..before.len / 4) |at| {
        var most: u32 = 0;
        for (before[at * 4 ..][0..3], after[at * 4 ..][0..3]) |was, is| most = @max(most, @max(was, is) - @min(was, is));
        count += @intFromBool(most > 12);
    }
    return count;
}

test "effects: hot air behind a pane bends nothing of the pane, hot air before it does" {
    var studio = try emptyStudio(true);
    defer studio.deinit();
    // Its right edge runs through the middle of the picture.
    try addPane(&studio, .{ -2, 1, 0 }, .{ 4, 3 });
    try studio.put("hot",
        \\{"length": 10, "emitters": [{"name": "air", "burst": 20, "life": 10, "offset": [0, 1, 0], "shape": {"kind": "sphere", "radius": 0.6}, "size": 1.4, "distort": 3}]}
    );
    const still = try studio.picture(width, height);
    defer allocator.free(still);
    var bent: [2]usize = undefined;
    for (&bent, [_]f32{ -3, 1.5 }) |*count, away| {
        const handle = try studio.play(&.{ .name = "hot", .place = .{ .position = .{ -0.4, 0, away } }, .seed = 4 });
        studio.run(2);
        const pixels = try studio.picture(width, height);
        defer allocator.free(pixels);
        look_at.save(allocator, if (away < 0) "pane-hot-behind" else "pane-hot-before", pixels, width, height);
        count.* = strayed(still, pixels);
        _ = studio.system.stop(handle, .now);
        studio.run(1);
    }
    errdefer std.debug.print("bent pixels: {d} with it behind, {d} with it before\n", .{ bent[0], bent[1] });
    try testing.expect(bent[0] < 5);
    try testing.expect(bent[1] > 50);
}

test "effects: with more panes among them than a picture has layers, each is still seen through what lies before it" {
    var studio = try emptyStudio(false);
    defer studio.deinit();
    try studio.put("cloud", cloud);
    const own = &studio.renderer.effect_draw;
    for (0..8) |number| {
        const away: f32 = @floatFromInt(number);
        try addPane(&studio, .{ 0, 1, -away }, .{ 4, 3 });
        _ = try studio.play(&.{ .name = "cloud", .place = .{ .position = .{ 0, 0, -away - 0.5 } } });
    }
    studio.run(2);
    const behind = try middleOf(&studio);
    try testing.expectEqual(@as(u32, effects_behind.most_layers), own.layers);
    _ = try studio.play(&.{ .name = "cloud", .place = .{ .position = .{ 0, 0, 1.5 } } });
    studio.run(2);
    const before = try middleOf(&studio);
    try testing.expectEqual(@as(u32, effects_behind.most_layers), own.layers);
    errdefer std.debug.print("behind {any}, before {any}\n", .{ behind, before });
    try testing.expect(behind[1] > 60 and behind[0] > behind[1] + 15);
    try testing.expect(before[1] > behind[1] + 20 and before[0] < before[1] + 8);
}

test "effects: only a pane before one cuts the picture in two: not one behind it, and no glass of its own" {
    var studio = try emptyStudio(false);
    defer studio.deinit();
    try addPane(&studio, .{ 0, 1, -2 }, .{ 4, 3 });
    try studio.put("splinters",
        \\{"length": 10, "emitters": [
        \\  {"name": "glass", "burst": 6, "life": 10, "offset": [0, 1, 1], "shape": {"kind": "sphere", "radius": 0.5}, "draw": "mesh", "mesh": "cube", "size": 0.3, "color": "#20ff2080"},
        \\  {"name": "puffs", "burst": 30, "life": 10, "offset": [0, 1, 0], "size": 1.5}]}
    );
    const own = &studio.renderer.effect_draw;
    _ = try studio.play(&.{ .name = "splinters" });
    studio.run(2);
    _ = try middleOf(&studio);
    // (Its splinters are there, sorted among the world's own glass.)
    try testing.expect(own.thrown.clear_end > own.thrown.clear_first);
    try testing.expectEqual(@as(u32, 1), own.layers);
    try testing.expectEqual(@as(u32, 0), studio.renderer.translucent_passes);
    try addPane(&studio, .{ 0, 1, 2.5 }, .{ 4, 3 });
    _ = try middleOf(&studio);
    try testing.expectEqual(@as(u32, 2), own.layers);
}
