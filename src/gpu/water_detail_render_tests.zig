//! **What water one sees into may leave out, on a real device** (docs/RENDERING.md →
//! "Water one sees into"): the short way to its surface ends where the search does, and
//! at a lower picture quality it is the same water with less in it.
const std = @import("std");
const components = @import("../components/mod.zig");
const fixture = @import("water_look_fixture.zig");
const stage_fixture = @import("sky_stage_fixture.zig");
const reference_picture = @import("reference_picture.zig");
const support = @import("render_test_support.zig");
const first_use = @import("first_use_render_tests.zig");
const gpu_errors = @import("gpu_errors.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const testing = std.testing;
const allocator = testing.allocator;
const width = fixture.width;
const height = fixture.height;
const path = "assets/shaders/searched.wgsl";

const View = struct { eye: [3]f32, at: [3]f32 };

test "water detail: where a look can meet the surface only once, it is found where the search finds it" {
    var stage = try fixture.day();
    defer stage.deinit();
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    try folder.dir.createDirPath(testing.io, "assets/shaders");
    // The engine's look on the engine's waves; but a file's surface is always searched for.
    try folder.dir.writeFile(testing.io, .{ .sub_path = path, .data = "fn water(in: Water) -> vec4<f32> { return water_shaded(in); }" });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try folder.dir.realPath(testing.io, &buffer);
    stage.renderer.setAssetRoot(buffer[0..length]);
    stage.renderer.setInstance(stage.device.instance);
    // A driver that has much else to do compiles for longer than a picture waits: flat water would be compared.
    stage.renderer.water_shaders.whole_picture_ms = 300_000;

    try fixture.slope(&stage, 0.15, fixture.sand);
    const lake = try fixture.water(&stage, 0, .{ .size = .{ 400, 400, 0, 0 }, .resolution = 2, .clarity = 3, .foam = 0.4, .chop = 0, .caustics = 0, .wetness = 0 });
    const water = stage.world.getComponentMut(lake, components.Water).?;
    stage.time = 3;
    for ([_][2]f32{ .{ 0.35, 7 }, .{ 0.8, 4 }, .{ 0, 7 } }) |sea| for ([_]View{
        .{ .eye = .{ 1, 1.9, 3.4 }, .at = .{ 3.3, -0.6, -0.6 } },
        .{ .eye = .{ 0, 0.7, 6 }, .at = .{ 12, 0.2, -6 } },
        .{ .eye = .{ 4, 6, 1 }, .at = .{ 4.2, 0, 0 } },
        .{ .eye = .{ -6, 3, 9 }, .at = .{ 20, 0, -12 } },
    }, 0..) |view, index| {
        water.wave_height = sea[0];
        water.wave_length = sea[1];
        stage.view = fixture.lookingFrom(view.eye, view.at);
        water.shader_len = 0;
        const short = try stage.picture();
        defer allocator.free(short);
        water.setShader(path);
        const searched = try stage.picture();
        defer allocator.free(searched);
        try testing.expectEqual(0, stage.renderer.custom_failures);
        var other: usize = 0;
        for (0..width * height) |pixel| {
            for (short[pixel * 4 ..][0..3], searched[pixel * 4 ..][0..3]) |one, two| if (@abs(@as(i32, one) - two) > 6) {
                other += 1;
                break;
            };
        }
        errdefer std.debug.print("\n[water detail] waves of {d} m, view {d}: {d} pixels are another water\n", .{ sea[0], index, other });
        if (support.printMode()) std.debug.print("\n[water detail] waves of {d} m, view {d}: {d} pixels are another water\n", .{ sea[0], index, other });
        // A crest against the water behind it may be a pixel further.
        try testing.expect(other < width * height / 400);
    };
}

test "water detail: a lower picture quality has the same water, its small waves from a picture of them" {
    var stage = try fixture.day();
    defer stage.deinit();
    try fixture.slope(&stage, 0.15, fixture.sand);
    _ = try fixture.water(&stage, 0, .{ .size = .{ 400, 400, 0, 0 }, .resolution = 2, .wave_height = 0.1, .clarity = 5, .foam = 0, .chop = 0.6, .caustics = 0.8, .wetness = 0 });
    stage.time = 4;
    const waters = &stage.renderer.pipeline.water;
    // From over it, near enough to see each small wave and what it does to the light on the
    // floor, and from in it.
    for ([_]View{
        .{ .eye = .{ 4, 1.6, 2.5 }, .at = .{ 5, -0.4, 0 } },
        .{ .eye = .{ 14, -1.2, 2 }, .at = .{ 10, -1.6, -4 } },
    }, 0..) |view, index| {
        stage.view = fixture.lookingFrom(view.eye, view.at);
        var full: [2]f64 = undefined;
        for ([_]rendering_settings.Resolution.Quality{ .standard, .balanced, .low }) |quality| {
            stage.settings.resolution = .{ .quality = quality };
            const pixels = try stage.picture();
            defer allocator.free(pixels);
            try testing.expectEqual(quality.water(), waters.detail);
            const seen = fixture.spread(pixels, width, 8, height / 2, width - 16, height / 2 - 8);
            errdefer std.debug.print("\n[water detail] view {d}, {t}: {d:.1} bright, {d:.1} apart\n", .{ index, quality, seen[0], seen[1] });
            if (support.printMode()) std.debug.print("\n[water detail] view {d}, {t}: {d:.1} bright, {d:.1} apart\n", .{ index, quality, seen[0], seen[1] });
            if (quality == .standard) {
                // Nothing of it is made for who never asks for less, or is never given all of it.
                if (index == 0) try testing.expectEqual(stage.renderer.pipeline.misreads_rays, waters.chops != null);
                full = seen;
                try testing.expect(full[1] > 4);
                continue;
            }
            try testing.expect(waters.chops != null);
            try testing.expect(@abs(seen[0] - full[0]) < 0.12 * full[0]);
            try testing.expect(seen[1] > 0.6 * full[1] and seen[1] < 1.5 * full[1]);
            // And it runs: a moment on it is another picture, and the same moment is the same.
            const again = try stage.picture();
            defer allocator.free(again);
            try reference_picture.expectSame(pixels, again);
            stage.time += 0.2;
            const later = try stage.picture();
            defer allocator.free(later);
            stage.time -= 0.2;
            try reference_picture.expectNotSame(pixels, later);
        }
    }
}

test "water detail: small waves the graphics card refused are drawn again, in a still of the same moment too" {
    var stage = try fixture.day();
    defer stage.deinit();
    defer gpu_errors.resetForTest();
    try fixture.slope(&stage, 0.15, fixture.sand);
    _ = try fixture.water(&stage, 0, .{ .size = .{ 400, 400, 0, 0 }, .resolution = 2, .wave_height = 0.1, .clarity = 5, .foam = 0, .chop = 0.6, .caustics = 0.8, .wetness = 0 });
    stage.view = fixture.lookingFrom(.{ 4, 1.6, 2.5 }, .{ 5, -0.4, 0 });
    stage.settings.resolution = .{ .quality = .low };
    stage.renderer.film = false;
    allocator.free(try stage.picture());
    const waters = &stage.renderer.pipeline.water;
    stage.time = 4.2;
    const good = try stage.picture();
    defer allocator.free(good);
    gpu_errors.refuseForTest(0, 0);
    allocator.free(try stage.picture());
    // It is the moment of the picture before, so the waves were not drawn: one more with them.
    const count = gpu_errors.submitsForTest() + 1;
    for (0..count) |refused| {
        errdefer std.debug.print("\n[water detail] refused: {d} of {d}\n", .{ refused, count });
        gpu_errors.refuseForTest(0, 0);
        // Before each try the squares have the waves of another moment.
        stage.time = 4;
        allocator.free(try stage.picture());
        try testing.expectEqual(4, waters.chops.?.time.?);
        stage.time = 4.2;
        gpu_errors.refuseForTest(@intCast(refused), 1);
        const again = try stage.picture();
        defer allocator.free(again);
        try reference_picture.expectSame(good, again);
    }
}

test "water detail: another picture quality in play keeps the water there was until its own is made" {
    var window: first_use.Window = undefined;
    try window.initOn(false);
    defer window.deinit();
    try flood(&window);
    window.pace = 1.0 / 30.0;
    window.settings.resolution = .{ .quality = .standard };
    try window.settle();
    const owner = &window.slab.renderer.pipeline;
    const waters = &owner.water;
    try testing.expectEqual(.full, waters.detail);
    const hdr = waters.slotOf(owner, .over, true).pipeline != null;
    try testing.expect(waters.slotOf(owner, .over, hdr).pipeline != null);
    try testing.expect(try isBlue(&window));

    // Each step of it from the one before, and one that skips a level.
    for ([_]rendering_settings.Resolution.Quality{ .balanced, .low, .standard }) |quality| {
        // The way back is there already: who changes their mind waits for nothing.
        const known = quality == .standard or owner.misreads_rays;
        try first_use.hold(&owner.builder);
        window.settings.resolution = .{ .quality = quality };
        for (0..2) |_| {
            try window.frame();
            try testing.expectEqual(quality.water(), waters.detail);
            try testing.expectEqual(known, waters.slotOf(owner, .over, hdr).pipeline != null);
            try testing.expect(try isBlue(&window));
        }
        owner.builder.finish();
        try window.frame();
        try testing.expect(waters.slotOf(owner, .over, hdr).pipeline != null);
        try testing.expect(try isBlue(&window));
        // The picture of the small waves is drawn for who looks at it, and for no other.
        try window.frame();
        try testing.expectEqual(quality != .standard or owner.misreads_rays, waters.chops.?.time == window.seconds);
    }
}

test "water detail: a lower quality's water that stands in for the full one has waves that run" {
    var window: first_use.Window = undefined;
    try window.initOn(false);
    defer window.deinit();
    try flood(&window);
    window.pace = 1.0 / 30.0;
    window.settings.resolution = .{ .quality = .low };
    try window.settle();
    const owner = &window.slab.renderer.pipeline;
    const waters = &owner.water;
    // Nobody is given the full one there.
    try fixture.needsAll(owner);
    try first_use.hold(&owner.builder);
    window.settings.resolution = .{ .quality = .standard };
    for (0..3) |_| {
        try window.frame();
        try testing.expectEqual(window.seconds, waters.chops.?.time.?);
        try testing.expect(try isBlue(&window));
    }
    owner.builder.finish();
    for (0..2) |_| try window.frame();
    try testing.expect(waters.chops.?.time.? < window.seconds);
    try testing.expect(try isBlue(&window));
}

test "water detail: the water of another picture quality comes while one plays, on a card whose driver is fast too" {
    var window: first_use.Window = undefined;
    try window.initOn(false);
    defer window.deinit();
    try flood(&window);
    window.settings.resolution = .{ .quality = .standard };
    try window.settle();
    const owner = &window.slab.renderer.pipeline;
    const waters = &owner.water;
    const hdr = waters.slotOf(owner, .over, true).pipeline != null;
    // Nobody but the frames themselves has it made.
    window.settings.resolution = .{ .quality = .low };
    try window.frame();
    try testing.expectEqual(.least, waters.detail);
    const began = std.Io.Timestamp.now(testing.io, .awake);
    while (waters.slotOf(owner, .over, hdr).pipeline == null) {
        if (began.durationTo(.now(testing.io, .awake)).toMilliseconds() > 3 * std.time.ms_per_min) return error.NeverMade;
        try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
        try window.frame();
    }
    try testing.expect(try isBlue(&window));
}

test "water detail: when light begins to bounce the water there was draws on, and one that nobody has made is said to be missing" {
    var window: first_use.Window = undefined;
    try window.initOn(false);
    defer window.deinit();
    try flood(&window);
    window.settings.resolution = .{ .quality = .standard };
    try window.settle();
    const owner = &window.slab.renderer.pipeline;
    const waters = &owner.water;
    const hdr = waters.slotOf(owner, .over, true).pipeline != null;
    const before = waters.slotOf(owner, .over, hdr).pipeline;
    try first_use.hold(&owner.builder);
    owner.probes = !owner.probes;
    defer owner.probes = !owner.probes;
    try testing.expectEqual(null, waters.slotOf(owner, .over, hdr).pipeline);
    try testing.expect(waters.has(owner, .over, hdr));
    try testing.expectEqual(before, waters.own(owner, .over, hdr));
    try testing.expectEqual(null, waters.slotOf(owner, .over, hdr).pipeline);
    owner.builder.finish();
    try testing.expect(waters.own(owner, .over, hdr) != before);
    // Nor was a picture of the other kind ever drawn.
    try testing.expect(!waters.has(owner, .over, !hdr));
}

test "water detail: where Auto may lower the quality in play, no frame makes the picture of the small waves" {
    for ([_]rendering_settings.Resolution.Quality{ .standard, .auto }) |quality| {
        var window: first_use.Window = undefined;
        try window.initOn(false);
        defer window.deinit();
        try flood(&window);
        window.slab.renderer.frame_rate.on = true;
        window.settings.resolution = .{ .quality = quality };
        try window.frame();
        try testing.expectEqual(.full, window.slab.renderer.pipeline.water.detail);
        try testing.expectEqual(quality == .auto or window.slab.renderer.pipeline.misreads_rays, window.slab.renderer.pipeline.water.chops != null);
    }
}

test "water detail: water is there under every sun and in every light, also where Windows draws in software" {
    // A driver that never ends gives no test back.
    var limit = try testing.io.concurrent(endAfter, .{10 * 60});
    defer limit.cancel(testing.io);
    for ([_]bool{ false, true }) |bounces| for ([_]bool{ false, true }) |is_soft| try drawnUnder(bounces, is_soft, false);
}

test "water detail: Windows' software driver is given the small shader of it under a hard sun, whatever is asked for" {
    for ([_]bool{ false, true }) |bounces| for ([_]bool{ false, true }) |is_soft| try drawnUnder(bounces, is_soft, true);
}

fn endAfter(seconds: i64) void {
    testing.io.sleep(.fromSeconds(seconds), .awake) catch return;
    std.debug.panic("the water has not come for {d} seconds", .{seconds});
}

/// A lake one sees into, blue where the floor alone is sand. With `in_software` as Windows' own driver would be given it.
fn drawnUnder(bounces: bool, is_soft: bool, in_software: bool) !void {
    var stage = try fixture.day();
    defer stage.deinit();
    const owner = &stage.renderer.pipeline;
    if (in_software) owner.misreads_rays = true;
    // Nobody looks at how right the light is here: one round of it will do.
    stage.renderer.bounced.rounds = 1;
    stage.world.getComponentMut(stage.sky, components.Environment).?.bounced_light = if (bounces) .low else .off;
    for (stage.world.entitiesWith(components.LightComponent)) |sun| stage.world.getComponentMut(sun, components.LightComponent).?.shadow_softness = if (is_soft) 3 else 0;
    try fixture.slope(&stage, 0.05, fixture.sand);
    _ = try fixture.water(&stage, 1, .{ .size = .{ 400, 400, 0, 0 }, .resolution = 2, .color = .{ 0, 0.05, 0.6, 1 }, .clarity = 0.5 });
    stage.view = fixture.lookingFrom(.{ 0, 4, 8 }, .{ 0, 0, 0 });
    const pixels = try stage.picture();
    defer allocator.free(pixels);
    try testing.expect(owner.probes == bounces and owner.soft_sun == is_soft);
    const middle = pixels[(height / 2 * width + width / 2) * 4 ..][0..3];
    errdefer std.debug.print("\n[water detail] bounced light {}, soft sun {}: the middle is {any}\n", .{ bounces, is_soft, middle.* });
    if (support.printMode()) std.debug.print("\n[water detail] bounced light {}, soft sun {}: the middle is {any}\n", .{ bounces, is_soft, middle.* });
    try testing.expect(middle[2] > 60 and middle[2] > 2 * @as(u32, middle[0]));
    var made: usize = 0;
    for (owner.water.sides.get(.over), 0..) |lights, detail| for (lights, 0..) |kinds, probes| for (kinds) |suns| for (suns, 0..) |slot, soft| {
        if (slot.pipeline == null) continue;
        made += 1;
        if (owner.misreads_rays) try testing.expect(detail == @backingInt(rendering_settings.WaterDetail.least) and probes == @intFromBool(bounces) and soft == 0);
    };
    try testing.expectEqual(1, made);
}

/// A sea over the window's floor, so blue and so thick that the gray under it is another picture.
fn flood(window: *first_use.Window) !void {
    // The first frame goes on without it otherwise, where a driver compiles slowly.
    window.slab.renderer.pipeline.water.first_frame_ms = 600_000;
    const sea = try window.slab.world.createNamedEntity("Sea");
    try window.slab.world.setComponent(sea, Transform, Transform.ident.translate(math.vec3(0, 0.05, 0)));
    try window.slab.world.setComponent(sea, components.Water, components.Water{ .size = .{ 4000, 4000, 0, 0 }, .resolution = 2, .color = .{ 0, 0.05, 0.6, 1 }, .clarity = 0.02, .wave_height = 0, .foam = 0, .chop = 0, .caustics = 0, .wetness = 0 });
}

/// Whether the middle of what the window shows is water and not the floor under it.
fn isBlue(window: *first_use.Window) !bool {
    const shot = try window.shown();
    defer shot.deinit();
    const side = std.math.sqrt(shot.pixels.len / 4);
    const middle = shot.pixels[(side / 2 * side + side / 2) * 4 ..][0..3];
    if (support.printMode()) std.debug.print("\n[water detail] the middle is {any}\n", .{middle.*});
    return middle[2] > 60 and middle[2] > 2 * @as(u32, middle[0]);
}

test "water detail: a window draws it for the sun of its picture quality, however wide the scene's own is" {
    for ([_]rendering_settings.Resolution.Quality{ .standard, .balanced, .low }) |quality| {
        var window: first_use.Window = undefined;
        try window.initOn(false);
        defer window.deinit();
        const owner = &window.slab.renderer.pipeline;
        try fixture.needsAll(owner);
        try flood(&window);
        const world = &window.slab.world;
        const suns = world.entitiesWith(components.LightComponent);
        try testing.expect(suns.len > 0);
        for (suns) |sun| world.getComponentMut(sun, components.LightComponent).?.shadow_softness = 3;
        window.settings.resolution = .{ .quality = quality };
        try window.settle();
        try testing.expect(try isBlue(&window));
        try testing.expectEqual(quality == .standard, owner.soft_sun);
        // The one for a wide sun would draw a hard one as well, and for good: more of a shader for the same picture.
        const waters = &owner.water;
        const hdr = !waters.has(owner, .over, false);
        try testing.expect(waters.slotOf(owner, .over, hdr).pipeline != null);
        try testing.expectEqual(waters.slotOf(owner, .over, hdr).pipeline, waters.own(owner, .over, hdr));
    }
}
