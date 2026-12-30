//! **A window that gets water one sees into goes on without it, on a real device**
//! (docs/RENDERING.md → "Spikes"): with the flat one until the real one is made, then
//! over a few pictures to that; and a picture that somebody keeps waits. No clock is
//! read here: what is made beside the frames is held back until a test has it made.
const std = @import("std");
const components = @import("../components/mod.zig");
const first_use = @import("first_use_render_tests.zig");
const light_behind = @import("light_behind.zig");
const lit_ahead = @import("lit_ahead.zig");
const picture_shader = @import("picture_shader.zig");
const support = @import("render_test_support.zig");
const Coming = @import("water_coming.zig").Coming;
const Entity = @import("../ecs/world.zig").Entity;
const Side = @import("water_pipeline.zig").Side;
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const world_water = @import("world_water.zig");

const testing = std.testing;
const Window = first_use.Window;

const over_floor = 0.05;
/// The camera looks from 1.5 m.
const over_camera = 3;

/// A calm sea over the window's floor.
fn flood(window: *Window, level: f32) !Entity {
    const sea = try window.slab.world.createNamedEntity("Sea");
    try window.slab.world.setComponent(sea, Transform, Transform.ident.translate(math.vec3(0, level, 0)));
    try window.slab.world.setComponent(sea, components.Water, components.Water{ .size = .{ 400, 400, 0, 0 }, .resolution = 2, .color = .{ 0, 0.1, 0.5, 0.8 }, .clarity = 0.6, .wave_height = 0, .chop = 0, .caustics = 0 });
    return sea;
}

fn has(window: *Window, side: Side) bool {
    const owner = &window.slab.renderer.pipeline;
    return owner.water.has(owner, side, owner.picture_hdr);
}

/// The same world with flat water of `alpha` in the place of `sea`, as somebody keeps it.
fn flatStill(window: *Window, sea: Entity, alpha: f32) !first_use.Shot {
    const water = window.slab.world.getComponentMut(sea, components.Water).?;
    const real = water.*;
    defer water.* = real;
    water.clarity = 0;
    water.color[3] = alpha;
    return window.still();
}

/// The next pictures of `window` go from `before` to `real`, a little in each, and are that
/// when a water has had all its pictures.
fn expectToCome(window: *Window, before: first_use.Shot, real: first_use.Shot) !void {
    const whole = before.furthest(real);
    try testing.expect(whole > 40);
    var left = whole;
    for (0..Coming.pictures) |index| {
        try window.frame();
        const shot = try window.shown();
        defer shot.deinit();
        const now = shot.furthest(real);
        errdefer std.debug.print("\n[water coming] picture {d}: {d} of {d} left, after {d}\n", .{ index, now, whole, left });
        if (support.printMode()) std.debug.print("\n[water coming] picture {d}: {d} of {d} left\n", .{ index, now, whole });
        // The screen's own curve makes some steps larger than a twentieth.
        try testing.expect(now <= left and left - now <= whole / 4);
        // And nothing of it is kept for longer.
        try testing.expectEqual(index + 1 < Coming.pictures, window.slab.renderer.looks.fade.before != null);
        left = now;
    }
    try testing.expectEqual(0, left);
}

test "water that comes in play is flat until it is made, keeps no frame waiting, and becomes clear bit by bit" {
    var window: Window = undefined;
    try window.initOn(false);
    defer window.deinit();
    try window.settle();
    const builder = &window.slab.renderer.pipeline.builder;
    try first_use.hold(builder);
    window.asked = 0;
    const sea = try flood(&window, over_floor);
    const real = try window.still();
    defer real.deinit();
    const flat = try flatStill(&window, sea, 0.8);
    defer flat.deinit();

    for (0..8) |_| {
        window.asked = 0;
        try window.frame();
        try testing.expect(!has(&window, .over));
        const shot = try window.shown();
        defer shot.deinit();
        try testing.expectEqual(0, shot.furthest(flat));
        // The small things that the real one is drawn with come one at a time.
        try testing.expect(window.asked <= 1);
    }

    builder.finish();
    window.asked = 0;
    try expectToCome(&window, flat, real);
    try testing.expectEqual(0, window.asked);
    // What one sees from in it was made with it, before anybody dives.
    try testing.expect(has(&window, .over) and has(&window, .under));
}

test "the first dive goes on without what one sees from down there until that is made, and then it comes" {
    var window: Window = undefined;
    try window.initOn(false);
    defer window.deinit();
    const sea = try flood(&window, over_floor);
    try window.settle();
    // As in a scene of an older version, whose water was seen from over it alone.
    const owner = &window.slab.renderer.pipeline;
    owner.water.slotOf(owner, .under, owner.picture_hdr).release();
    try first_use.hold(&owner.builder);
    // It is asked for as soon as the camera looks into some water.
    try window.frame();
    try testing.expect(owner.water.slotOf(owner, .under, owner.picture_hdr).order != null);

    window.slab.world.getComponentMut(sea, Transform).?.position = math.vec3(0, over_camera, 0);
    const real = try window.still();
    defer real.deinit();
    window.asked = 0;
    try window.frame();
    const without = try window.shown();
    defer without.deinit();
    try window.frame();
    const again = try window.shown();
    defer again.deinit();
    try testing.expectEqual(0, again.furthest(without));
    try testing.expectEqual(0, window.asked);
    try testing.expect(!has(&window, .under));

    owner.builder.finish();
    try expectToCome(&window, without, real);
}

test "a picture that is read back has the real water at once, before it is made and as it comes" {
    var window: Window = undefined;
    try window.initOn(false);
    defer window.deinit();
    try window.settle();
    const builder = &window.slab.renderer.pipeline.builder;
    try first_use.hold(builder);
    _ = try flood(&window, over_floor);
    const real = try window.still();
    defer real.deinit();
    try window.frame();
    try testing.expect(!has(&window, .over));
    for (0..2) |_| {
        const kept = try window.readBack(&window.slab.renderer);
        defer kept.deinit();
        try testing.expectEqual(0, kept.furthest(real));
        try window.frame();
        const shown = try window.shown();
        defer shown.deinit();
        // The window is on its way still.
        try testing.expect(shown.furthest(real) > 20);
    }
}

test "a scene that begins with water one sees into is drawn at once, on a card whose driver never gets that water ready too" {
    for ([_]bool{ false, true }) |sparing| {
        var window: Window = undefined;
        try window.initOn(sparing);
        defer window.deinit();
        const owner = &window.slab.renderer.pipeline;
        try first_use.hold(&owner.builder);
        owner.water.first_frame_ms = 20;
        const sea = try flood(&window, over_floor);
        // Something that is not seen may be made later than the water.
        const hidden = try window.cube("Hidden", math.vec3(-0.5, 0.2, 0), first_use.deep(.{ .roughness = 0.2 }));
        window.slab.world.getComponentMut(hidden, components.MeshRenderer).?.visible = false;
        const real = try window.still();
        defer real.deinit();
        // A slow driver has nothing to blend it with yet either.
        const flat = try flatStill(&window, sea, if (sparing) 1 else 0.8);
        defer flat.deinit();

        for (0..3) |_| {
            try window.frame();
            try testing.expect(!has(&window, .over) and !has(&window, .under));
            const shot = try window.shown();
            defer shot.deinit();
            try testing.expectEqual(0, shot.furthest(flat));
        }
        // And of all that nobody waits for it is the first that the driver is given.
        for (owner.builder.orders.items) |order| if (order.handed and !order.done) try testing.expect(order.recipe == .water);

        owner.builder.finish();
        lit_ahead.catchUp(owner);
        try expectToCome(&window, flat, real);
        try testing.expect(has(&window, .over) and has(&window, .under));
    }
}

test "a scene's first frame has its water where the driver has it within a second, and in a run that is measured" {
    for ([_]bool{ false, true }) |measured| for ([_]bool{ false, true }) |sparing| {
        if (sparing and !measured) continue;
        var window: Window = undefined;
        try window.initOn(sparing);
        defer window.deinit();
        const renderer = &window.slab.renderer;
        renderer.measured = measured;
        // However long that second is on this machine.
        renderer.pipeline.water.first_frame_ms = 600_000;
        _ = try flood(&window, over_floor);
        const real = try window.still();
        defer real.deinit();
        try window.frame();
        try testing.expect(has(&window, .over) and has(&window, .under));
        const shown = try window.shown();
        defer shown.deinit();
        try testing.expectEqual(0, shown.furthest(real));
    };
}

test "where the driver compiles slowly the first frame of a scene under a soft sun goes on with the water of a hard one" {
    var window: Window = undefined;
    try window.initOn(true);
    defer window.deinit();
    const renderer = &window.slab.renderer;
    const owner = &renderer.pipeline;
    // There a soft sun has the water of a hard one.
    if (owner.misreads_rays) return error.SkipZigTest;
    _ = try flood(&window, over_floor);
    try window.frame();
    owner.builder.finish();
    lit_ahead.catchUp(owner);
    try window.settle();
    try testing.expect(has(&window, .over) and !owner.soft_sun);
    try first_use.hold(&owner.builder);
    // The next scene.
    window.slab.world.getComponentMut(window.slab.sun, components.LightComponent).?.shadow_softness = 2;
    renderer.warmed = .{};
    try window.frame();
    try testing.expect(owner.soft_sun and has(&window, .over));
    const own = owner.water.slotOf(owner, .over, owner.picture_hdr);
    try testing.expect(own.pipeline == null and own.order != null);
}

test "water comes bit by bit too where a probe takes its picture in every frame of the window" {
    var window: Window = undefined;
    try window.initOn(false);
    defer window.deinit();
    // Far off: what it shows is in nothing here.
    const probe = try window.slab.world.createNamedEntity("Probe");
    try window.slab.world.setComponent(probe, Transform, Transform.ident.translate(math.vec3(60, 1, 60)));
    try window.slab.world.setComponent(probe, components.ReflectionProbe, .{ .size = .{ 1, 1, 1, 0 }, .resolution = 16, .realtime = true });
    try window.settle();
    const builder = &window.slab.renderer.pipeline.builder;
    try first_use.hold(builder);
    const sea = try flood(&window, over_floor);
    const real = try window.still();
    defer real.deinit();
    const flat = try flatStill(&window, sea, 0.8);
    defer flat.deinit();
    const taken = window.slab.renderer.probe_captures_total;
    for (0..3) |_| try window.frame();
    try testing.expect(window.slab.renderer.probe_captures_total >= taken + 3);
    builder.finish();
    try expectToCome(&window, flat, real);
}

/// How far a picture is from the one before: its furthest pixel, and how many differ by more than 24.
const Step = struct { furthest: u32, pixels: u32 };

fn printSteps(sparing: bool, steps: []const Step) void {
    for (steps, 0..) |step, index| std.debug.print("[water waves] sparing {}, picture {d}: the furthest pixel moved by {d}, {d} pixels by more than 24\n", .{ sparing, index, step.furthest, step.pixels });
}

test "of water with waves on a shore nothing of the flat one goes all at once" {
    for ([_]bool{ false, true }) |sparing| {
        var window: Window = undefined;
        try window.initOn(sparing);
        defer window.deinit();
        try window.settle();
        const owner = &window.slab.renderer.pipeline;
        try first_use.hold(&owner.builder);
        const sea = try flood(&window, over_floor);
        const water = window.slab.world.getComponentMut(sea, components.Water).?;
        // As a sea of 200 m with the 64 points of a side that it has unasked: two of them to a wave.
        water.size = .{ 8, 8, 0, 0 };
        water.resolution = 9;
        water.wave_length = 2;
        water.wave_height = 0.3;
        water.foam = 0;
        for (0..3) |_| try window.frame();
        owner.builder.finish();
        lit_ahead.catchUp(owner);
        var last = try window.shown();
        defer last.deinit();
        var steps: [Coming.pictures]Step = undefined;
        for (&steps) |*step| {
            try window.frame();
            const now = try window.shown();
            step.* = .{ .furthest = now.furthest(last), .pixels = 0 };
            for (0..now.pixels.len / 4) |at| {
                for (0..3) |channel| if (@abs(@as(i32, now.pixels[at * 4 + channel]) - last.pixels[at * 4 + channel]) > 24) {
                    step.pixels += 1;
                    break;
                };
            }
            last.deinit();
            last = now;
        }
        errdefer printSteps(sparing, &steps);
        if (support.printMode()) printSteps(sparing, &steps);
        try testing.expect(steps[steps.len - 1].pixels < 10);
        // And the last one is the real water, whatever the driver.
        const real = try window.still();
        defer real.deinit();
        try testing.expectEqual(0, last.furthest(real));
    }
}

test "light that begins to bounce while water is being made keeps no frame waiting for the water" {
    var window: Window = undefined;
    try window.initOn(false);
    defer window.deinit();
    const renderer = &window.slab.renderer;
    renderer.bounced.behind.patience = 0;
    try window.settle();
    try first_use.hold(&renderer.pipeline.builder);
    _ = try flood(&window, over_floor);
    try window.slab.world.setComponent(try window.slab.world.createNamedEntity("Sky"), components.Environment, .{ .bounced_light = .low });
    for (0..400) |_| {
        try window.frame();
        errdefer std.debug.print("\n[water light] the light is there: {t}\n", .{renderer.bounced.behind.shown});
        try testing.expect(!has(&window, .over) and !has(&window, .under));
        // Nor for a file of the project's.
        try testing.expectEqual(0, picture_shader.patienceOf(renderer, 60_000));
        if (renderer.bounced.behind.shown == .low) return;
        light_behind.finish(renderer);
    }
    return error.NoLight;
}

test "where the driver is quick too the next scene's water gets the light that bounces there" {
    var window: Window = undefined;
    try window.initOn(false);
    defer window.deinit();
    const renderer = &window.slab.renderer;
    const owner = &renderer.pipeline;
    owner.water.first_frame_ms = 600_000;
    _ = try flood(&window, over_floor);
    try window.settle();
    try testing.expect(has(&window, .over) and !owner.probes);
    // The next scene.
    try window.slab.world.setComponent(try window.slab.world.createNamedEntity("Sky"), components.Environment, .{ .bounced_light = .low });
    renderer.warmed = .{};
    try window.settle();
    try testing.expect(owner.probes);
    const own = owner.water.slotOf(owner, .over, owner.picture_hdr);
    for (0..3000) |_| {
        if (own.pipeline != null) return;
        try std.Io.sleep(testing.io, .fromMilliseconds(5), .awake);
        try window.frame();
    }
    std.debug.print("\n[water light] ordered {}, given to a worker {}\n", .{ own.order != null, if (own.order) |order| order.handed else false });
    return error.NeverMade;
}

test "whoever takes a picture beside a window is told while its water is being made, before a frame has asked for it too" {
    for ([_]bool{ false, true }) |sparing| {
        var window: Window = undefined;
        try window.initOn(sparing);
        defer window.deinit();
        try window.settle();
        const renderer = &window.slab.renderer;
        const owner = &renderer.pipeline;
        try testing.expect(!world_water.isMaking(renderer, &window.slab.world));
        try first_use.hold(&owner.builder);
        _ = try flood(&window, over_floor);
        for (0..2) |_| try testing.expect(world_water.isMaking(renderer, &window.slab.world));
        owner.builder.finish();
        try testing.expect(!world_water.isMaking(renderer, &window.slab.world));
        try testing.expect(owner.water.slotOf(owner, .over, owner.picture_hdr).pipeline != null);
    }
}
