//! Effects in the light and the air of a scene: fog, haze and the sky's own
//! air lie before them as before a wall, and what stands before the sun, a
//! lamp or a spot shades them, however many of those there are and however the
//! shadow maps are kept.
const std = @import("std");
const Studio = @import("effects_studio.zig").Studio;
const support = @import("render_test_support.zig");
const presets = @import("../environment/presets.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const zm = @import("zmath");

const testing = std.testing;
const allocator = testing.allocator;
const wide = 160;
const high = 100;

/// What stands out of the middle of a picture most, 0 to 255.
fn unevenness(pixels: []const u8) u8 {
    var least: [3]u8 = @splat(255);
    var most: [3]u8 = @splat(0);
    for (high / 5..high * 4 / 5) |row| for (wide / 5..wide * 4 / 5) |column| {
        const pixel = pixels[(row * wide + column) * 4 ..][0..3];
        for (pixel, &least, &most) |value, *low, *top| {
            low.* = @min(low.*, value);
            top.* = @max(top.*, value);
        }
    };
    var out: u8 = 0;
    for (least, most) |low, top| out = @max(out, top - low);
    return out;
}

/// The same of the means of its little squares: what an eye sees of a thing far off. A single
/// pixel says less. In a picture of 8 bits each soft puff is rounded, and dithered against
/// bands, and thirty before one another leave grain of a step or two, on one card more than
/// on another.
fn patchiness(pixels: []const u8) f64 {
    const side = 8;
    var least: [3]f64 = @splat(255);
    var most: [3]f64 = @splat(0);
    var top: usize = high / 5;
    while (top + side <= high * 4 / 5) : (top += side) {
        var left: usize = wide / 5;
        while (left + side <= wide * 4 / 5) : (left += side) for (&least, &most, 0..) |*low, *peak, channel| {
            var sum: f64 = 0;
            for (top..top + side) |row| for (left..left + side) |column| {
                sum += @floatFromInt(pixels[(row * wide + column) * 4 + channel]);
            };
            low.* = @min(low.*, sum / (side * side));
            peak.* = @max(peak.*, sum / (side * side));
        };
    }
    var out: f64 = 0;
    for (least, most) |low, peak| out = @max(out, peak - low);
    return out;
}

const Kind = enum { smoke, sparks, cloth, live };

/// One of each way an effect is drawn, large enough to be seen from afar.
fn textOf(kind: Kind) []const u8 {
    return switch (kind) {
        .smoke =>
        \\{"length": 9, "far": 500, "emitters": [{"name": "puffs", "burst": 30, "life": 9, "speed": 0, "shape": {"kind": "sphere", "radius": 4},
        \\  "size": 6, "sprite": "soft", "color": "#ff2010", "lit": 1}]}
        ,
        .sparks =>
        \\{"length": 9, "far": 500, "emitters": [{"name": "sparks", "burst": 40, "life": 9, "speed": 0, "shape": {"kind": "sphere", "radius": 4},
        \\  "size": 2, "sprite": "soft", "color": "#ffb040", "glow": 3, "lit": 0, "blend": "additive"}]}
        ,
        .cloth =>
        \\{"length": 9, "far": 500, "beams": [{"name": "band", "toward": "place", "from": [-5, 0, 0], "to": [5, 0, 0], "color": "#ff2010", "glow": 3, "width": 5, "blend": "alpha"}]}
        ,
        .live =>
        \\{"length": 9, "far": 500, "fluids": [{"name": "flames", "size": [8, 12, 8], "cells": 24, "pours": [{"radius": 1.5, "fuel": 14, "smoke": 6}],
        \\  "lift": 10, "cooling": 3, "color": "#ff2010"}]}
        ,
    };
}

test "effects: far off, all that they draw is gone in the fog and in the haze, as a wall is" {
    for ([_]bool{ true, false }) |as_light| for (std.enums.values(Kind)) |kind| {
        var studio = try Studio.init(.none);
        defer studio.deinit();
        const sun = studio.sun;
        if (!as_light) studio.world.removeComponent(studio.camera, components.PostProcess);
        studio.world.getComponentMut(sun, components.LightComponent).?.* = .{ .kind = .directional, .intensity = 2, .cast_shadows = false };
        const around = studio.world.getComponentMut(sun, components.Environment).?;
        around.* = .{ .sky = .color, .sky_color = .{ 0.4, 0.4, 0.4, 1 }, .fog_color = .{ 0.4, 0.4, 0.4, 1 }, .fog_density = 0.2, .air_density = 0.2, .air_height_falloff = 0, .air_anisotropy = 0, .air_distance = 30 };
        studio.eye = .lookingAt(math.vec3(0, 2, 8), math.vec3(0, 2, 0));
        studio.eye.far = 400;
        try studio.put("thing", textOf(kind));
        _ = try studio.play(&.{ .name = "thing", .place = .{ .position = .{ 0, if (kind == .live) -3 else 2, -40 } }, .seed = 4 });
        studio.run(30);
        const clear = try studio.picture(wide, high);
        defer allocator.free(clear);
        // There to be seen without any.
        errdefer std.debug.print("{t}, {s}: {d} out of the sky without air\n", .{ kind, if (as_light) "as light" else "as shown", unevenness(clear) });
        try testing.expect(unevenness(clear) > 40);
        inline for (.{ "fog", "air" }) |which| {
            const now = studio.world.getComponentMut(sun, components.Environment).?;
            now.fog = if (comptime std.mem.eql(u8, which, "fog")) .exponential else .none;
            now.air = comptime std.mem.eql(u8, which, "air");
            const veiled = try studio.picture(wide, high);
            defer allocator.free(veiled);
            errdefer std.debug.print("{t}, {s}: a patch of {d:.2} out of the {s}, a pixel of {d}\n", .{ kind, if (as_light) "as light" else "as shown", patchiness(veiled), which, unevenness(veiled) });
            try testing.expect(patchiness(veiled) <= 1.5);
            try testing.expect(unevenness(veiled) <= 8);
        }
        // In a fog that leaves a twelfth of it, it is seen: these squares would show what is left.
        if (kind != .smoke) continue;
        const thin = studio.world.getComponentMut(sun, components.Environment).?;
        thin.air = false;
        thin.fog = .exponential;
        thin.fog_density = 0.05;
        const seen = try studio.picture(wide, high);
        defer allocator.free(seen);
        errdefer std.debug.print("in a thin fog: a patch of {d:.2}\n", .{patchiness(seen)});
        try testing.expect(patchiness(seen) > 3);
    };
}

/// How bright a grey puff two metres up is, `right` of the middle.
fn puffAt(pixels: []const u8) f64 {
    return support.meanLuma(pixels, wide, wide / 2 - 5, wide / 2 + 5, high / 2 - 5, high / 2 + 5);
}

const puff =
    \\{"length": 9, "emitters": [{"name": "puff", "burst": 1, "life": 9, "speed": 0, "size": 1.2, "sprite": "soft", "color": "#c0c0c0", "lit": 1}]}
;

test "effects: a wall between a puff and a lamp or a spot shades it, among a few of them and among many" {
    for ([_]components.LightKind{ .point, .spot }) |kind| for ([_]u32{ 1, 14 }) |lamps| {
        var bright: [2]f64 = undefined;
        for (&bright, [_]bool{ false, true }) |*one, hides| {
            var studio = try Studio.init(.none);
            defer studio.deinit();
            const world = &studio.world;
            const sun = studio.sun;
            world.getComponentMut(sun, components.LightComponent).?.intensity = 0;
            world.getComponentMut(sun, components.Environment).?.* = .{ .sky = .color, .sky_color = .{ 0, 0, 0, 1 }, .ambient_intensity = 0, .reflection_intensity = 0, .shadow_lights = if (lamps > 8) 32 else 0 };
            // The one that matters shines from the left; the others are over
            // floors of their own, each near enough to be asked for a map.
            for (0..lamps) |number| {
                const lamp = try world.createNamedEntity("Lamp");
                const place = if (number == 0) math.vec3(-4, 2, 0) else math.vec3(-7 + @as(f32, @floatFromInt(number)), 6, -9);
                const toward = if (number == 0) math.vec3(1, 0, 0) else math.vec3(0, -1, 0);
                try world.setComponent(lamp, Transform, .{ .position = place, .rotation = presets.rotationToward(toward) });
                try world.setComponent(lamp, components.LightComponent, .{ .kind = kind, .intensity = if (number == 0) 60 else 3, .range = if (number == 0) 12 else 4, .cast_shadows = true });
                if (number > 0) try Studio.block(world, "Step", .{ place[0], 4.5, -9 }, .{ 0.3, 0.3, 0.3 });
            }
            if (hides) try Studio.block(world, "Screen", .{ -2, 2, 0 }, .{ 0.2, 3, 3 });
            studio.eye = .lookingAt(math.vec3(0, 2, 5), math.vec3(0, 2, 0));
            try studio.put("puff", puff);
            _ = try studio.play(&.{ .name = "puff", .place = .{ .position = .{ 0, 2, 0 } } });
            studio.run(4);
            const pixels = try studio.picture(wide, high);
            defer allocator.free(pixels);
            one.* = puffAt(pixels);
        }
        errdefer std.debug.print("{t}, {d} of them: {d:.1} in the open, {d:.1} behind a wall\n", .{ kind, lamps, bright[0], bright[1] });
        try testing.expect(bright[0] > 40);
        try testing.expect(bright[1] < 0.25 * bright[0]);
    };
}

test "effects: a thin wall right before a puff shades it from a lamp a long way off" {
    // 1.0's margin was a step of the map's own depth: metres, twelve metres from the lamp.
    for ([_]components.LightKind{ .point, .spot }) |kind| {
        const Way = enum { open, shaded, as_before };
        var bright: [3]f64 = undefined;
        for (&bright, std.enums.values(Way)) |*one, way| {
            var studio = try Studio.init(.none);
            defer studio.deinit();
            const world = &studio.world;
            world.shadows_meet_casters = way != .as_before;
            world.getComponentMut(studio.sun, components.LightComponent).?.intensity = 0;
            world.getComponentMut(studio.sun, components.Environment).?.* = .{ .sky = .color, .sky_color = .{ 0, 0, 0, 1 }, .ambient_intensity = 0, .reflection_intensity = 0 };
            const lamp = try world.createNamedEntity("Lamp");
            try world.setComponent(lamp, Transform, .{ .position = math.vec3(-12.8, 2, 0), .rotation = presets.rotationToward(math.vec3(1, 0, 0)) });
            try world.setComponent(lamp, components.LightComponent, .{ .kind = kind, .intensity = 600, .range = 40, .cast_shadows = true });
            if (way != .open) try Studio.block(world, "Screen", .{ -0.75, 2, 0 }, .{ 0.1, 3, 3 });
            studio.eye = .lookingAt(math.vec3(0, 2, 5), math.vec3(0, 2, 0));
            try studio.put("puff", puff);
            _ = try studio.play(&.{ .name = "puff", .place = .{ .position = .{ 0, 2, 0 } } });
            studio.run(4);
            const pixels = try studio.picture(wide, high);
            defer allocator.free(pixels);
            one.* = puffAt(pixels);
        }
        errdefer std.debug.print("a puff under a {t} lamp: {d:.1} in the open, {d:.1} behind a wall, {d:.1} with 1.0's bias\n", .{ kind, bright[0], bright[1], bright[2] });
        try testing.expect(bright[0] > 40);
        try testing.expect(bright[1] < 0.1 * bright[0]);
        if (kind == .point) try testing.expect(bright[2] > 0.5 * bright[0]);
    }
}

test "effects: under a roof a puff stays in the sun's shade while the camera walks up to it" {
    // The sun's map is kept from picture to picture and goes round at its
    // edges as the camera moves.
    var bright: [2]f64 = undefined;
    for (&bright, [_]bool{ false, true }) |*one, roofed| {
        var studio = try Studio.init(.none);
        defer studio.deinit();
        const world = &studio.world;
        const sun = studio.sun;
        try world.setComponent(sun, Transform, .{ .rotation = presets.rotationToward(math.vec3(0.01, -1, 0.01)) });
        world.getComponentMut(sun, components.LightComponent).?.* = .{ .kind = .directional, .intensity = 4, .shadow_distance = 24, .shadow_cascades = 2 };
        world.getComponentMut(sun, components.Environment).?.* = .{ .sky = .color, .sky_color = .{ 0, 0, 0, 1 }, .ambient_intensity = 0, .reflection_intensity = 0 };
        try Studio.block(world, "Ground", .{ 0, -0.5, 0 }, .{ 80, 1, 80 });
        if (roofed) try Studio.block(world, "Roof", .{ 17, 4, 0 }, .{ 4, 0.2, 4 });
        try studio.put("puff", puff);
        _ = try studio.play(&.{ .name = "puff", .place = .{ .position = .{ 17, 2, 0 } } });
        for (0..18) |step| {
            const along: f32 = @floatFromInt(step);
            studio.eye = .lookingAt(math.vec3(along, 2, 5), math.vec3(along, 2, 0));
            studio.run(1);
            try studio.frame(wide, high);
        }
        const pixels = try studio.seen(wide, high);
        defer allocator.free(pixels);
        one.* = puffAt(pixels);
    }
    errdefer std.debug.print("{d:.1} in the sun, {d:.1} under the roof\n", .{ bright[0], bright[1] });
    try testing.expect(bright[0] > 60);
    try testing.expect(bright[1] < 0.3 * bright[0]);
}
