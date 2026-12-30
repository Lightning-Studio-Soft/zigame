//! **Wading, on a real device** (docs/RENDERING.md → "Wading"): the rings, the foam
//! and the drops of whoever walks through water one sees into are in the picture,
//! in front of what they are in front of, and a water with no `ripples` has none.
//! Two walks are kept as pictures where a folder `try-out` is there for them.
const std = @import("std");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const fixture = @import("water_wade_fixture.zig");
const look = @import("water_look_fixture.zig");
const sky_stage = @import("sky_stage_fixture.zig");
const reference_picture = @import("reference_picture.zig");
const support = @import("render_test_support.zig");
const wading = @import("../water/water.zig");
const Transform = @import("../math/transform.zig").Transform;

const allocator = std.testing.allocator;
const width = look.width;
const height = look.height;

const still = components.Water{ .size = .{ 60, 60, 0, 0 }, .resolution = 8, .wave_height = 0, .clarity = 4, .foam = 0, .chop = 0, .caustics = 0 };
const lively = components.Water{ .size = .{ 300, 300, 0, 0 }, .resolution = 200, .wave_height = 0.03, .wave_length = 5, .color = .{ 0.01, 0.13, 0.16, 1 }, .clarity = 4, .chop = 0.25 };

test "ripples, drawn: whoever walks leaves rings and foam on the water, and none on one without ripples" {
    var wade = try fixture.Wade.init(.{ .who = .fox, .clip = "Run", .speed = 2.5, .size = 2, .depth = 0.45 }, still);
    defer wade.deinit();
    try wade.walk(50);
    const camera = wade.view(.{ 2.5, 3, 0 }, .{ 0, 0, -0.8 });
    const waded = try wade.picture(camera, width, height, .{});
    defer allocator.free(waded);
    const world = &wade.stage.world;
    // The same walk on a water that wants none: the renderer finds no ripples.
    world.getComponentMut(wade.lake, components.Water).?.ripples = 0;
    try wade.waters.sync(world, null, 0);
    try std.testing.expect(world.getComponent(wade.lake, wading.Handle) == null);
    const calm = try wade.picture(camera, width, height, .{});
    defer allocator.free(calm);
    const off = sky_stage.apart(waded, calm);
    errdefer std.debug.print("\n[ripples] {d:.3} apart\n", .{off});
    if (support.printMode()) std.debug.print("\n[ripples] {d:.3} apart\n", .{off});
    // Of the whole picture, of which one fox stirs a small piece; two pictures of a
    // water nobody stirs are the same to the byte, below.
    // The small shader, which Windows' software driver is given, has foam without bubbles.
    const least: f64 = if (wade.renderer.pipeline.misreads_rays) 0.2 else 0.3;
    try std.testing.expect(off > least);
    // And that one is the picture of a water nobody ever waded in.
    var untouched = try fixture.Wade.init(.{ .who = .fox, .clip = "Run", .speed = 2.5, .size = 2, .depth = 0.45 }, alone: {
        var quiet = still;
        quiet.ripples = 0;
        break :alone quiet;
    });
    defer untouched.deinit();
    try untouched.walk(50);
    const quiet = try untouched.picture(camera, width, height, .{});
    defer allocator.free(quiet);
    try reference_picture.expectSame(calm, quiet);
}

test "ripples, drawn: a drop over the water is drawn on it, also when the camera is over its middle" {
    var wade = try fixture.Wade.init(.{ .who = .fox, .clip = "Survey", .speed = 0, .depth = 0.5 }, still);
    defer wade.deinit();
    const world = &wade.stage.world;
    world.getComponentMut(wade.stage.hero, Transform).?.position[0] = 20;
    try wade.waters.tick(world, null, 0, 1.0 / 60.0);
    // The camera is nearer to the water's middle than to the drop.
    const camera = sky_stage.lookingFrom(.{ 0, 1.6, 0.5 }, .{ 0, 0, -3 });
    const without = try wade.picture(camera, width, height, .{});
    defer allocator.free(without);
    const instance = wade.waters.instances.get(wade.lake).?;
    instance.drops.list[0] = .{ .at = .{ 0, 0.1, -3 }, .speed = .{ 0, 0, 0 }, .size = 0.5 };
    instance.drops.count = 1;
    const with = try wade.picture(camera, width, height, .{});
    defer allocator.free(with);
    const more = sky_stage.brightness(with, width / 2 - 3, height / 2 - 5, 6, 6) - sky_stage.brightness(without, width / 2 - 3, height / 2 - 5, 6, 6);
    errdefer std.debug.print("\n[ripples] the drop is {d:.1} brighter\n", .{more});
    if (support.printMode()) std.debug.print("\n[ripples] the drop is {d:.1} brighter\n", .{more});
    try std.testing.expect(more > 15);
}

test "ripples, drawn: a person and a large animal wade, kept to be looked at" {
    {
        var wade = try fixture.Wade.init(.{ .who = .fighter, .clip = "walk_forward", .speed = 1.3, .depth = 0.42 }, lively);
        defer wade.deinit();
        try wade.walk(170);
        try wade.photograph("water-wading-person.png", wade.view(.{ 2.6, 1.5, 2.2 }, .{ 0, 0.35, -0.3 }));
        try wade.photograph("water-wading-legs.png", wade.view(.{ 1.1, 0.7, 1.0 }, .{ 0, 0, 0 }));
    }
    {
        var wade = try fixture.Wade.init(.{ .who = .fox, .clip = "Run", .speed = 5, .size = 3, .depth = 0.55 }, lively);
        defer wade.deinit();
        try wade.walk(130);
        const instance = wade.waters.instances.get(wade.lake).?;
        if (support.printMode()) std.debug.print("\n[ripples] a large animal: {d} drops in the air\n", .{instance.drops.count});
        try wade.photograph("water-wading-beast.png", wade.view(.{ 5, 2.2, 3.5 }, .{ 0, 0.6, -0.6 }));
        try wade.photograph("water-wading-wake.png", wade.view(.{ 3, 6, -9 }, .{ 0, 0, -2 }));
    }
}
