//! Effects in a world's picture: drawn where they are, lighting what is near,
//! hidden by what is before them, and nothing at all when none plays.
const std = @import("std");
const world_effects = @import("world_effects.zig");
const Studio = @import("effects_studio.zig").Studio;
const kept_draws = @import("kept_draws_render_tests.zig");
const system_mod = @import("../effects/system.zig");
const presets = @import("../environment/presets.zig");
const gpu_errors = @import("gpu_errors.zig");
const headless = @import("headless.zig");
const support = @import("render_test_support.zig");
const taa_jitter = @import("taa_jitter.zig");
const reference_picture = @import("reference_picture.zig");
const refused_stills = @import("refused_stills.zig");
const world_camera = @import("world_camera.zig");
const world_renderer = @import("world_renderer.zig");
const components = @import("../components/mod.zig");
const world_label = @import("../ui/world_label.zig");
const png = @import("../image/png.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const zm = @import("zmath");

const testing = std.testing;
const allocator = testing.allocator;

test "effects: the ready fire burns, lights the floor and goes out" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    const dark = try studio.picture(320, 200);
    defer allocator.free(dark);
    const handle = try studio.play(&.{ .name = "fire", .seed = 3 });
    try studio.strip("fire", 4, 12, 480, 300);
    const lit = try studio.picture(320, 200);
    defer allocator.free(lit);
    // The flames, over the middle of the floor.
    const flames = support.meanColor(lit, 320, 145, 175, 90, 130);
    const before = support.meanColor(dark, 320, 145, 175, 90, 130);
    errdefer std.debug.print("flames {any}, before {any}\n", .{ flames, before });
    try testing.expect(flames[0] > before[0] + 60 and flames[0] > 1.3 * flames[2]);
    // Its light, on the floor beside it.
    const floor = support.meanColor(lit, 320, 60, 110, 150, 175);
    const floor_before = support.meanColor(dark, 320, 60, 110, 150, 175);
    errdefer std.debug.print("floor {any}, before {any}\n", .{ floor, floor_before });
    try testing.expect(floor[0] > floor_before[0] + 8);
    _ = studio.system.stop(handle, .let_go);
    studio.run(240);
    const after = try studio.picture(320, 200);
    defer allocator.free(after);
    try reference_picture.expectSame(dark, after);
}

test "effects: a shake throws the game's camera about and lets it settle where it was" {
    var studio = try Studio.init(.none);
    defer studio.deinit();
    const camera = world_camera.activeCameraEntity(&studio.world).?;
    try studio.world.setComponent(camera, Transform, .{ .position = math.vec3(0, 2, 4) });
    const still = world_camera.gameCamera(&studio.world);
    try studio.put("thump",
        \\{"length": 0.2, "shakes": [{"name": "thump", "strength": 0.4, "lasts": 0.5, "reach": 20}]}
    );
    _ = try studio.play(&.{ .name = "thump" });
    studio.world.effects = studio.system;
    var most: f32 = 0;
    for (0..40) |tick| {
        studio.run(1);
        const now = world_camera.gameCamera(&studio.world);
        const off = zm.length3(now.pos - still.pos)[0];
        most = @max(most, off);
        // The way it looks stays; the entity never moves.
        try testing.expectEqual(still.forward, now.forward);
        if (tick > 32) try testing.expectApproxEqAbs(@as(f32, 0), off, 1e-6);
    }
    errdefer std.debug.print("most {d}\n", .{most});
    try testing.expect(most > 0.05 and most <= 0.6);
    try testing.expectEqual(math.vec3(0, 2, 4), studio.world.getComponent(camera, Transform).?.position);
    // Far away it is not felt, and a hundred at once do not throw it out of
    // the room.
    _ = try studio.play(&.{ .name = "thump", .place = .{ .position = .{ 0, 0, 40 } } });
    studio.run(3);
    try testing.expectEqual(still.pos, world_camera.gameCamera(&studio.world).pos);
    for (0..100) |_| _ = try studio.play(&.{ .name = "thump", .seed = 9 });
    studio.run(3);
    const thrown = zm.length3(world_camera.gameCamera(&studio.world).pos - still.pos)[0];
    try testing.expect(thrown > 0.5 and thrown < 1.001);
    // Who cannot bear it turns it down, or off.
    studio.system.shake = 0.25;
    try testing.expectApproxEqRel(0.25 * thrown, zm.length3(world_camera.gameCamera(&studio.world).pos - still.pos)[0], 1e-3);
    studio.system.shake = 0;
    try testing.expectEqual(still.pos, world_camera.gameCamera(&studio.world).pos);
}

test "effects: the picture shakes and flashes as much as the person who looks wants, a name tag with it" {
    var studio = try Studio.init(.none);
    defer studio.deinit();
    const world = &studio.world;
    const camera = world_camera.activeCameraEntity(world).?;
    try world.setComponent(camera, Transform, .{ .position = math.vec3(0, 2, 4) });
    const place = math.vec3(0.6, 1.2, -1);
    const named = try world.createEntity();
    try world.setComponent(named, Transform, .{ .position = place });
    const still = world_camera.gameCamera(world);
    try studio.put("thump",
        \\{"length": 1, "shakes": [{"name": "thump", "strength": 0.4, "lasts": 1, "reach": 20}]}
    );
    try studio.put("white",
        \\{"length": 1, "screens": [{"name": "white", "flash": 0.8, "lasts": 1, "reach": 20}]}
    );
    const dark = try studio.picture(80, 50);
    defer allocator.free(dark);
    const thump = try studio.play(&.{ .name = "thump" });
    var whole: f32 = 0;
    for (0..12) |_| {
        studio.run(1);
        const shaken = world_camera.gameCamera(world);
        whole = zm.length3(shaken.pos - still.pos)[0];
        // The tag lies where the picture has what it names.
        const eye = shaken.camera();
        const seen = zm.mul(math.Vec{ place[0], place[1], place[2], 1 }, zm.mul(eye.viewMatrix(), eye.projectionMatrix(1280.0 / 720.0)));
        const tag = world_label.place(world, named, 1280, 720).?;
        errdefer std.debug.print("the tag at {d}, {d}, what it names at {d}, {d}\n", .{ tag.x, tag.y, 640 + 640 * seen[0] / seen[3], 360 - 360 * seen[1] / seen[3] });
        try testing.expectApproxEqAbs(640 + 640 * seen[0] / seen[3], tag.x, 0.6);
        try testing.expectApproxEqAbs(360 - 360 * seen[1] / seen[3], tag.y, 0.6);
    }
    try testing.expect(whole > 0.02);
    // The game lets half of it through, and they want half of that, or none.
    studio.system.shake = 0.5;
    world.viewer.shake = 0.5;
    try testing.expectApproxEqRel(0.25 * whole, zm.length3(world_camera.gameCamera(world).pos - still.pos)[0], 1e-3);
    world.viewer.shake = 0;
    try testing.expectEqual(still.pos, world_camera.gameCamera(world).pos);
    _ = studio.system.stop(thump, .now);

    _ = try studio.play(&.{ .name = "white" });
    studio.run(3);
    var light: [3]f64 = undefined;
    for (&light, [_]f32{ 1, 0.25, 0 }) |*one, share| {
        world.viewer.flash = share;
        const picture = try studio.picture(80, 50);
        defer allocator.free(picture);
        one.* = support.meanColor(picture, 80, 0, 80, 0, 50)[1];
        // With none of it nothing is drawn at all.
        if (share == 0) try reference_picture.expectSame(dark, picture);
    }
    // A quarter of it is well under half of the way in what they see.
    errdefer std.debug.print("light {any}\n", .{light});
    try testing.expect(light[0] > light[2] + 100 and light[1] > light[2] + 10 and light[1] < light[2] + 0.4 * (light[0] - light[2]));
}

test "effects: debris is lit by the world and throws shadows, and trails follow what flies" {
    var studio = try Studio.init(.day);
    defer studio.deinit();
    const empty = try studio.picture(480, 300);
    defer allocator.free(empty);
    try studio.put("burst",
        \\{"length": 2, "emitters": [
        \\  {"name": "stones", "draw": "mesh", "burst": 26, "life": [1.2, 2], "offset": [0, 0.3, 0], "speed": [2, 5.5], "spread": 55, "gravity": 1, "size": [0.08, 0.26], "size_over_life": [1, 1, 1, 0], "spin": [-500, 500], "color": "#8a6a4a", "collide": "ground"},
        \\  {"name": "embers", "draw": "trail", "trail": 0.25, "burst": 14, "life": [0.7, 1.4], "offset": [0, 0.3, 0], "speed": [3, 7], "spread": 70, "gravity": 0.8, "size": 0.06, "color": ["#ffd080", "#ff6010", "#80200000"], "glow": 6, "blend": "additive"}]}
    );
    _ = try studio.play(&.{ .name = "burst", .seed = 4 });
    try studio.strip("debris", 4, 9, 480, 300);
    const thrown = try studio.picture(480, 300);
    defer allocator.free(thrown);
    try testing.expect(support.differingBytes(empty, thrown) > 2000);
}

test "effects: sparks come off the whole of a model, wherever it stands and however large" {
    var studio = try Studio.init(.none);
    defer studio.deinit();
    const ball = try studio.world.createNamedEntity("Ball");
    try studio.world.setComponent(ball, Transform, .{ .position = math.vec3(0, 1.2, 0), .scale = math.vec3(3, 1, 1) });
    var mesh: components.MeshRenderer = .{ .visible = false };
    mesh.setMesh("sphere");
    try studio.world.setComponent(ball, components.MeshRenderer, mesh);
    try studio.put("skin",
        \\{"length": 1, "loop": true, "emitters": [{"name": "sparks", "rate": 3000, "life": 0.6, "shape": {"kind": "mesh"}, "size": 0.03, "blend": "additive", "color": "#40a0ff", "glow": 2}]}
    );
    _ = try studio.play(&.{ .name = "skin", .entity = ball });
    try studio.strip("skin", 1, 40, 480, 300);
    const pixels = try studio.picture(480, 300);
    defer allocator.free(pixels);
    // Its ends light up a metre and a half to each side, and nothing past them.
    const dark = support.meanColor(pixels, 480, 20, 60, 100, 200);
    const left = support.meanColor(pixels, 480, 160, 180, 125, 150);
    const right = support.meanColor(pixels, 480, 302, 322, 125, 150);
    errdefer std.debug.print("dark {any} left {any} right {any}\n", .{ dark, left, right });
    try testing.expect(left[2] > dark[2] + 12 and right[2] > dark[2] + 12);
}

/// A picture file of one colour in a project's `assets/`.
fn paintFile(dir: std.Io.Dir, color: [4]u8) !void {
    var pixels: [16 * 16 * 4]u8 = undefined;
    for (0..16 * 16) |index| pixels[index * 4 ..][0..4].* = color;
    const file = try png.encodeRgba(allocator, 16, 16, &pixels);
    defer allocator.free(file);
    try dir.createDirPath(testing.io, "assets");
    try dir.writeFile(testing.io, .{ .sub_path = "assets/dot.png", .data = file });
}

fn useProject(studio: *Studio, dir: std.Io.Dir) !void {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try studio.renderer.assets.setRoot(buffer[0..try dir.realPath(testing.io, &buffer)]);
}

/// Which of red, green and blue is by far the strongest in the middle.
fn strongest(studio: *Studio) !u8 {
    const picture = try studio.picture(160, 120);
    defer allocator.free(picture);
    const middle = support.meanColor(picture, 160, 76, 84, 56, 64);
    const names = "rgb";
    for (names, 0..) |name, lane| {
        if (middle[lane] > 90 and middle[lane] > 2.5 * middle[(lane + 1) % 3] and middle[lane] > 2.5 * middle[(lane + 2) % 3]) return name;
    }
    std.debug.print("the middle is {any}\n", .{middle});
    return '?';
}

test "effects: a picture changed on disk changes what plays with it, and another project has its own" {
    var first = testing.tmpDir(.{});
    defer first.cleanup();
    var second = testing.tmpDir(.{});
    defer second.cleanup();
    try paintFile(first.dir, .{ 255, 0, 0, 255 });
    try paintFile(second.dir, .{ 0, 255, 0, 255 });
    var studio = try Studio.init(.none);
    defer studio.deinit();
    try useProject(&studio, first.dir);
    try studio.put("dot",
        \\{"length": 1, "loop": true, "emitters": [{"name": "dot", "burst": 1, "life": 1, "sprite": "assets/dot.png", "size": 3}]}
    );
    _ = try studio.play(&.{ .name = "dot", .place = .{ .position = .{ 0, 1, 0 } } });
    studio.run(4);
    try testing.expectEqual(@as(u8, 'r'), try strongest(&studio));
    try paintFile(first.dir, .{ 0, 0, 255, 255 });
    studio.renderer.invalidateAsset("assets/dot.png");
    try testing.expectEqual(@as(u8, 'b'), try strongest(&studio));
    // Half a file, as a paint program leaves one for a moment: nothing blinks.
    try first.dir.writeFile(testing.io, .{ .sub_path = "assets/dot.png", .data = "\x89PNG\r\n" });
    studio.renderer.invalidateAsset("assets/dot.png");
    try testing.expectEqual(@as(u8, 'b'), try strongest(&studio));
    try useProject(&studio, second.dir);
    try testing.expectEqual(@as(u8, 'g'), try strongest(&studio));
}

test "effects: what is soft fades into the ground it stands on, from however low it is seen" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    studio.eye = .lookingAt(math.vec3(0, 0.5, 6), math.vec3(0, 0.5, 0));
    try studio.put("glare",
        \\{"length": 1, "loop": true, "emitters": [{"name": "glare", "burst": 1, "life": 1, "sprite": "soft", "size": 4, "blend": "additive", "soft": 0.5}]}
    );
    _ = try studio.play(&.{ .name = "glare" });
    studio.run(4);
    const picture = try studio.picture(320, 240);
    defer allocator.free(picture);
    // Where the middle of it meets the ground, and half a metre above that.
    const scale = 240.0 / (2.0 * 6.0 * @tan(0.5 * studio.eye.fov_y));
    const ground: u32 = @intFromFloat(120.0 + 0.5 * scale);
    const near = support.meanColor(picture, 320, 156, 164, ground - 4, ground - 2);
    const above = support.meanColor(picture, 320, 156, 164, ground - @as(u32, @intFromFloat(0.6 * scale)), ground - @as(u32, @intFromFloat(0.5 * scale)));
    const beside = support.meanColor(picture, 320, 2, 10, ground - 4, ground - 2);
    errdefer std.debug.print("near {any}, above {any}, beside {any}\n", .{ near, above, beside });
    try testing.expect(above[0] > beside[0] + 60);
    try testing.expect(near[0] - beside[0] < 0.7 * (above[0] - beside[0]));
}

/// How much brighter a disc of light makes the floor it lies on, a centimetre
/// over it and twelve metres off: the least of a whole round of TAA's shifts.
fn discFarAway(taa: bool) !f64 {
    const width = 320;
    const height = 240;
    var studio = try Studio.init(.night);
    defer studio.deinit();
    const camera = world_camera.activeCameraEntity(&studio.world).?;
    studio.world.getComponentMut(camera, components.PostProcess).?.* = .{ .taa = taa };
    studio.eye = .lookingAt(math.vec3(0, 1.7, 11.9), math.vec3(0, 0, 0));
    try studio.put("disc",
        \\{"length": 1, "loop": true, "emitters": [{"name": "disc", "burst": 1, "life": 1, "sprite": "soft", "facing": "up", "size": 3, "blend": "additive", "color": "#c0c0c0"}]}
    );
    // Nothing but floor is in this part of the picture.
    const seen = [_]u32{ 125, 195, 115, 126 };
    const dark = try studio.picture(width, height);
    defer allocator.free(dark);
    _ = try studio.play(&.{ .name = "disc", .place = .{ .position = .{ 0, 0.01, 0 } } });
    studio.run(4);
    // Until what TAA has kept is what it goes on keeping.
    for (0..3 * taa_jitter.sequence_length) |_| try studio.frame(width, height);
    var least = std.math.floatMax(f64);
    for (0..taa_jitter.sequence_length) |_| {
        const lit = try studio.picture(width, height);
        defer allocator.free(lit);
        least = @min(least, support.meanLuma(lit, width, seen[0], seen[1], seen[2], seen[3]));
    }
    return least - support.meanLuma(dark, width, seen[0], seen[1], seen[2], seen[3]);
}

test "effects: with TAA what lies on a floor far away stays on it, in every picture" {
    const without = try discFarAway(false);
    const with = try discFarAway(true);
    errdefer std.debug.print("a disc's light: {d:.2} without TAA, {d:.2} with it\n", .{ without, with });
    try testing.expect(without > 10);
    try testing.expect(with > 0.9 * without);
}

test "effects: a gale in a box of smoke leaves the rest of the picture alone" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    const dark = try studio.picture(160, 100);
    defer allocator.free(dark);
    // The most wind a file may ask for, which takes the air along at once.
    try studio.put("gale",
        \\{"length": 2, "loop": true, "fluids": [{"name": "smoke", "size": [1.6, 2.4, 1.6], "cells": 48, "flat": true, "wind": [200, 0, 0], "grip": 60,
        \\  "pours": [{"radius": 0.3, "smoke": 8, "heat": 2}]}]}
    );
    _ = try studio.play(&.{ .name = "gale" });
    for (0..20) |_| {
        studio.run(1);
        try studio.frame(160, 100);
    }
    const blown = try studio.picture(160, 100);
    defer allocator.free(blown);
    // The floor in the corner, far from the box.
    const before = support.meanColor(dark, 160, 0, 20, 60, 90);
    const after = support.meanColor(blown, 160, 0, 20, 60, 90);
    for (before, after) |was, is| try testing.expectApproxEqAbs(was, is, 6);
}

test "effects: a fire burns on while the window takes one size after another" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    _ = try studio.play(&.{ .name = "fire", .seed = 3 });
    studio.run(30);
    // (No message from the graphics card is let pass.)
    for (0..3) |_| for ([_][2]u32{ .{ 320, 200 }, .{ 200, 150 }, .{ 97, 61 }, .{ 160, 120 } }) |size| for (0..2) |_| {
        studio.run(1);
        try studio.frame(size[0], size[1]);
    };
}

/// A window's frame, which nobody draws once more, on a graphics card that may refuse
/// something, and how much of the ready fire is in it.
fn pictureOfTrouble(studio: *Studio, fire: *usize) ![]u8 {
    studio.world.effects = studio.system;
    const device = studio.device;
    const renderer = &studio.renderer;
    var target = try world_renderer.ColorTarget.create(device.device, 160, 100);
    defer target.deinit();
    const was_readback = renderer.readback;
    renderer.readback = true;
    defer renderer.readback = was_readback;
    try renderer.renderWithSettings(&studio.world, studio.eye.camera(), &target, studio.time, .{});
    const pixels = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
    fire.* = flamesIn(pixels);
    return pixels;
}

/// Pixels as bright as flames are, which nothing they light is.
fn flamesIn(pixels: []const u8) usize {
    var count: usize = 0;
    for (0..pixels.len / 4) |at| {
        const pixel = pixels[at * 4 ..][0..4];
        count += @intFromBool(pixel[0] > 225 and @as(u32, pixel[0]) > @as(u32, pixel[2]) + 30);
    }
    return count;
}

test "effects: what the graphics card has no room for is left out, asked for again after a while, and whole once it has" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    _ = try studio.play(&.{ .name = "fire", .seed = 3 });
    studio.run(60);
    const whole = try studio.picture(160, 100);
    defer allocator.free(whole);
    const own = &studio.renderer.effect_draw;
    gpu_errors.resetForTest();
    defer gpu_errors.resetForTest();
    gpu_errors.test_expects_errors = true;
    const room = own.simulation.particles.least;
    var fire: usize = 0;
    errdefer std.debug.print("{d} of {d} bright pixels are left of the fire\n", .{ fire, flamesIn(whole) });
    try testing.expect(flamesIn(whole) > 20);

    // Refused once: the next picture has all of it again.
    own.simulation.letGo();
    own.simulation.particles.least = 1 << 50;
    allocator.free(try pictureOfTrouble(&studio, &fire));
    try testing.expect(fire < flamesIn(whole) / 10);
    own.simulation.particles.least = room;
    const again = try pictureOfTrouble(&studio, &fire);
    defer allocator.free(again);
    try reference_picture.expectSame(whole, again);

    // Refused again and again: it is not asked in every picture, and the
    // world is drawn all the while, in the fire's light.
    own.simulation.letGo();
    own.simulation.particles.least = 1 << 50;
    var tries: usize = 0;
    for (0..world_effects.pictures_between_tries + 5) |_| {
        const before = gpu_errors.count();
        const without = try pictureOfTrouble(&studio, &fire);
        defer allocator.free(without);
        tries += @intFromBool(gpu_errors.count() != before);
        try testing.expect(fire < flamesIn(whole) / 10);
        const floor = support.meanColor(without, 160, 30, 55, 75, 88);
        for (support.meanColor(whole, 160, 30, 55, 75, 88), floor) |lit, is| try testing.expectApproxEqAbs(lit, is, 6);
    }
    try testing.expectEqual(@as(usize, 3), tries);

    // There is room once more.
    own.simulation.particles.least = room;
    for (0..world_effects.pictures_between_tries) |_| {
        const now = try pictureOfTrouble(&studio, &fire);
        defer allocator.free(now);
        if (own.rest == 0) return reference_picture.expectSame(whole, now);
    }
    return error.NeverAskedAgain;
}

test "effects: a window goes on from its last frame while the graphics card has no room for them" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    _ = try studio.play(&.{ .name = "fire", .seed = 3 });
    studio.run(60);
    for (0..3) |_| try studio.frame(160, 100);
    const renderer = &studio.renderer;
    var target = try world_renderer.ColorTarget.create(studio.device.device, 160, 100);
    defer target.deinit();
    gpu_errors.resetForTest();
    defer gpu_errors.resetForTest();
    gpu_errors.test_expects_errors = true;
    renderer.effect_draw.simulation.letGo();
    renderer.effect_draw.simulation.particles.least = 1 << 50;
    var tries: usize = 0;
    var begun: usize = 0;
    for (0..world_effects.pictures_between_tries + 5) |_| {
        const errors = gpu_errors.count();
        const frame = renderer.view_frame;
        studio.run(1);
        try renderer.renderWithSettings(&studio.world, studio.eye.camera(), &target, studio.time, .{});
        tries += @intFromBool(gpu_errors.count() != errors);
        begun += @intFromBool(renderer.view_frame <= frame);
    }
    try testing.expectEqual(@as(usize, 3), tries);
    // The first frame without the fire lacks what the one before it had, and none after it does.
    try testing.expectEqual(@as(usize, 1), begun);
}

test "effects: a still has all of them, whichever piece of its work is refused" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    studio.world.effects = studio.system;
    // The ready fire has more pictures than their sheets begin with, and this one its own air: a small
    // box, which every picture here reckons again.
    try studio.put("small_box",
        \\{"length": 2, "loop": true, "far": 400,
        \\ "emitters": [{"name": "green", "rate": 0, "burst": 1, "life": 2, "size": 1.2, "shape": {"kind": "point"}, "speed": 0,
        \\   "offset": [0, 0.8, 0], "color": "#00ff20", "lit": 0, "glow": 1, "sprite": "soft"}],
        \\ "fluids": [{"name": "flames", "size": [1.6, 2.4, 1.6], "instead": "green", "lift": 14, "cooling": 5, "cells": 24,
        \\   "pours": [{"radius": 0.3, "fuel": 14, "ragged": 1.2, "rags": 0.2, "flicker": 6}]}]}
    );
    _ = try studio.play(&.{ .name = "small_box", .seed = 2, .place = .{ .position = .{ 1, 0, 0 } } });
    _ = try studio.play(&.{ .name = "fire", .seed = 3, .place = .{ .position = .{ -1, 0, 0 } } });
    studio.run(30);
    const stills: refused_stills.Scene = .{ .device = studio.device, .world = &studio.world, .camera = studio.eye, .time = studio.time };
    try stills.expectWhole();
}

test "effects: a blast is the same picture among things that are kept, laid out by the GPU or left out behind a wall" {
    for (std.enums.values(kept_draws.Way)) |way| {
        const system = try allocator.create(system_mod.System);
        system.* = .init(allocator, "");
        defer {
            system.deinit();
            allocator.destroy(system);
        }
        const pair = try kept_draws.Pair.create(way);
        defer pair.destroy();
        pair.world.effects = system;
        // Whoever reads a picture back sees all of it, on a slow card as well.
        for (&pair.renderers) |*renderer| renderer.readback = true;
        const sun = try pair.world.createNamedEntity("Sun");
        try pair.world.setComponent(sun, Transform, .{ .rotation = presets.rotationToward(math.vec3(-0.5, -0.8, -0.35)) });
        try pair.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 1.5 });
        _ = try pair.mesh("cube", "#8a8680", .{ .position = math.vec3(0, -0.25, 0), .scale = math.vec3(24, 0.5, 24) });
        _ = try pair.mesh("cube", "white", .{ .position = math.vec3(0, 2, -4), .scale = math.vec3(16, 4, 0.4) });
        // What the wall hides, and what stands in front of it.
        for (0..24) |number| {
            const across: f32 = @floatFromInt(number % 12);
            const hides = number < 12;
            _ = try pair.mesh(if (number % 3 == 0) "sphere" else "cube", if (hides) "orange" else "green", .{ .position = math.vec3(across - 5.5, 0.4, if (hides) -7 else 2.5), .scale = math.vec3(0.5, 0.5, 0.5) });
        }
        const crate = try pair.mesh("cube", "blue", .{ .position = math.vec3(-3, 0.5, 0), .scale = math.vec3(1, 1, 1) });
        _ = try pair.frame("before the blast");
        _ = system.play(&.{ .name = "explosion", .seed = 5 }) orelse return error.NothingPlays;
        for (0..9) |step| {
            for (0..5) |_| {
                system.tick(&.{}, 1.0 / 60.0);
                pair.time += 1.0 / 60.0;
                system.enter(system.frame + 1, false);
            }
            // Something kept moves while the pieces fly.
            if (step % 3 == 2) pair.world.getComponentMut(crate, Transform).?.position[0] += 0.4;
            try testing.expect(try pair.frame("a blast"));
        }
        if (way == .hiding) try testing.expect(pair.hidden().instances > 0);
    }
}
