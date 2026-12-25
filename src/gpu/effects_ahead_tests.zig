//! A level's first picture makes what its effects are drawn with, and the
//! first effect that plays makes nothing more.
const std = @import("std");
const pipeline_share = @import("pipeline_share.zig");
const Studio = @import("effects_studio.zig").Studio;
const support = @import("render_test_support.zig");
const streamed_textures = @import("texture_stream_render_tests.zig");
const reference_picture = @import("reference_picture.zig");
const fixtures = @import("../assets/fixtures.zig");
const components = @import("../components/mod.zig");
const particles = @import("../particles/particles.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const testing = std.testing;
const allocator = testing.allocator;

fn made(studio: *const Studio) usize {
    const counts = pipeline_share.counts(studio.device.device);
    return counts.asked.get(.render_pipeline) + counts.asked.get(.compute_pipeline);
}

/// Air that flows, in a box as small as they get: a ready one takes minutes on
/// a software adapter, and makes the same.
const air =
    \\{"length": 1, "emitters": [{"name": "far", "rate": 4, "life": 0.5, "sprite": "smoke"}],
    \\ "fluids": [{"name": "flames", "size": [1, 1.5, 1], "cells": 16, "pours": [{"radius": 0.3, "fuel": 16}], "instead": "far"}]}
;

test "effects: the first blast of a level finds everything it is drawn with made" {
    // One of each kind of part: sheets, beams, ribbons, marks, what bends and
    // what lies over the picture, and air that flows.
    for ([_][]const u8{ "explosion", "lightning", "slash", "nova", "air" }) |name| {
        var studio = try Studio.init(.day);
        defer studio.deinit();
        const own = &studio.renderer.effect_draw;
        try studio.frame(320, 180);
        try testing.expectEqual(@as(usize, 0), own.pictures.known.count());
        const before = made(&studio);
        if (std.mem.eql(u8, name, "air")) try studio.put(name, air) else studio.system.library.expect(name);
        try studio.frame(320, 180);
        const ready = made(&studio);
        const pictures = own.pictures.known.count();
        errdefer std.debug.print("{s}: {d} pipelines before, {d} when ready, {d} at the end; {d} pictures\n", .{ name, before, ready, made(&studio), pictures });
        try testing.expect(ready > before and pictures > 0);
        _ = try studio.play(&.{ .name = name });
        for (0..12) |_| {
            studio.run(4);
            try studio.frame(320, 180);
        }
        try testing.expectEqual(ready, made(&studio));
        try testing.expectEqual(pictures, own.pictures.known.count());
    }
}

test "effects: a mark whose picture is still being read is not there yet, instead of a plain square, and a model that is thrown is asked for before it is" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "assets");
    try streamed_textures.writePicture(tmp.dir, "hole", 5, false);
    const chunk = try fixtures.cubeGlb(allocator);
    defer allocator.free(chunk);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/chunk.glb", .data = chunk });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", allocator);
    defer allocator.free(root);
    var studio = try Studio.init(.day);
    defer studio.deinit();
    const assets = &studio.renderer.assets;
    studio.renderer.setAssetRoot(root);
    studio.renderer.setAssetLoading(.background);
    var floors: [3][3]f64 = undefined;
    for (&floors, 0..) |*floor, look| {
        if (look == 1) {
            try studio.put("hole",
                \\{"length": 60, "emitters": [{"name": "chunks", "at": 50, "burst": 3, "life": 1, "draw": "mesh", "mesh": "assets/chunk.glb"}],
                \\ "decals": [{"name": "hole", "stays": 60, "fade_in": 0, "size": 3, "depth": 1, "color": "#803030", "sprite": "assets/hole.png"}]}
            );
            _ = try studio.play(&.{ .name = "hole" });
            studio.run(2);
        }
        if (look == 2) for (0..4000) |_| {
            if (!assets.isPending("assets/hole.png")) break;
            try studio.frame(320, 180);
            try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
        };
        const pixels = try studio.seen(320, 180);
        defer allocator.free(pixels);
        floor.* = support.meanColor(pixels, 320, 150, 170, 125, 135);
        if (look == 1) try testing.expect(assets.isPending("assets/hole.png") and assets.isPending("assets/chunk.glb"));
    }
    errdefer std.debug.print("the floor {any}, before its picture {any}, with it {any}\n", .{ floors[0], floors[1], floors[2] });
    for (floors[0], floors[1]) |bare, waits| try testing.expectApproxEqAbs(bare, waits, 0.5);
    try testing.expect(@abs(floors[2][0] - floors[0][0]) + @abs(floors[2][2] - floors[0][2]) > 12);
}

test "effects: a level that names none makes nothing for them" {
    var studio = try Studio.init(.day);
    defer studio.deinit();
    try studio.frame(320, 180);
    const before = made(&studio);
    for (0..3) |_| {
        studio.run(1);
        try studio.frame(320, 180);
    }
    const own = &studio.renderer.effect_draw;
    try testing.expectEqual(before, made(&studio));
    try testing.expect(own.simulation.pipelines == null and own.drawing.pipelines == null and own.facing.pipeline == null and own.half.shrink == null);
}

test "effects: a world without them, with emitters of its own, is the same picture" {
    var pictures: [2][]u8 = undefined;
    for ([_]bool{ true, false }, &pictures) |without, *pixels| {
        var studio = try Studio.init(.day);
        defer studio.deinit();
        studio.without = without;
        const smoke = try studio.world.createNamedEntity("Smoke");
        try studio.world.setComponent(smoke, Transform, .{ .position = math.vec3(-1, 0.4, 0) });
        try studio.world.setComponent(smoke, components.ParticleEmitter, .{ .rate = 40, .gravity = @splat(0), .size_start = 0.5, .size_end = 0.9 });
        for (0..60) |_| particles.tick(&studio.world, 1.0 / 60.0);
        pixels.* = try studio.picture(480, 300);
    }
    defer for (pictures) |pixels| allocator.free(pixels);
    // The emitter shows, over the wall behind it.
    const smoky = support.meanColor(pictures[0], 480, 150, 210, 60, 160);
    const bare = support.meanColor(pictures[0], 480, 270, 330, 60, 160);
    errdefer std.debug.print("smoke {any}, wall {any}\n", .{ smoky, bare });
    try testing.expect(@abs(smoky[0] - bare[0]) > 4);
    try reference_picture.expectSame(pictures[0], pictures[1]);
}

test "effects: no pixel shader throws its pixel away in two places, which Windows' older shader compiler may stop at" {
    // A test binary runs at the build root.
    var folder = try std.Io.Dir.cwd().openDir(testing.io, "src/shaders", .{ .iterate = true });
    defer folder.close(testing.io);
    var each = folder.iterate();
    var once: usize = 0;
    var twice: usize = 0;
    while (try each.next(testing.io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "effects_")) continue;
        const source = try folder.readFileAlloc(testing.io, entry.name, allocator, .limited(1024 * 1024));
        defer allocator.free(source);
        var functions = std.mem.splitSequence(u8, source, "\nfn ");
        _ = functions.first();
        while (functions.next()) |function| {
            const places = std.mem.count(u8, function, "discard;");
            if (places == 1) once += 1;
            if (places < 2) continue;
            twice += 1;
            std.debug.print("src/shaders/{s}: {s} throws it away in {d} places (docs/RENDERING.md -> \"Traps\")\n", .{ entry.name, std.mem.sliceTo(function, '('), places });
        }
    }
    try testing.expectEqual(@as(usize, 0), twice);
    // A green run that read nothing is not a green run.
    try testing.expect(once >= 6);
}
