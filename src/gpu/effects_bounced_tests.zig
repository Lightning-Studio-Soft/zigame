//! Effects where light bounces (`Environment.bounced_light`, docs/RENDERING.md →
//! "Bounced light"): what lights them, and where their own lights go on to.
const std = @import("std");
const Studio = @import("effects_studio.zig").Studio;
const support = @import("render_test_support.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const testing = std.testing;
const allocator = testing.allocator;
const wide = 160;
const high = 100;

/// Four walls, a floor and a roof with `inside` metres between them, the middle of
/// the floor at zero.
fn room(studio: *Studio, inside: [3]f32) !void {
    const thick = 0.4;
    const middle = 0.5 * inside[1];
    for ([_]f32{ -1, 1 }) |side| {
        try Studio.block(&studio.world, "Wall", .{ side * 0.5 * (inside[0] + thick), middle, 0 }, .{ thick, inside[1] + 2 * thick, inside[2] + 2 * thick });
        try Studio.block(&studio.world, "Wall", .{ 0, middle, side * 0.5 * (inside[2] + thick) }, .{ inside[0], inside[1] + 2 * thick, thick });
        try Studio.block(&studio.world, "Slab", .{ 0, middle + side * 0.5 * (inside[1] + thick), 0 }, .{ inside[0], thick, inside[2] });
    }
}

const Smoke = enum { puff, live };

fn textOf(smoke: Smoke) []const u8 {
    return switch (smoke) {
        .puff =>
        \\{"length": 9, "emitters": [{"name": "puff", "burst": 1, "life": 9, "speed": 0, "size": 1.2, "sprite": "soft", "color": "#c0c0c0", "lit": 1}]}
        ,
        .live =>
        \\{"length": 9, "fluids": [{"name": "smoke", "size": [2, 2, 2], "cells": 24, "pours": [{"radius": 0.7, "smoke": 9}], "color": "#c0c0c0"}]}
        ,
    };
}

test "effects: where light bounces smoke in a closed room is as dark as the room, and outdoors as bright as ever" {
    for (std.enums.values(Smoke)) |smoke| {
        const Case = struct { closed: bool, bounces: bool };
        const cases = [_]Case{ .{ .closed = false, .bounces = false }, .{ .closed = false, .bounces = true }, .{ .closed = true, .bounces = false }, .{ .closed = true, .bounces = true } };
        var bright: [cases.len]f64 = undefined;
        for (cases, &bright) |case, *one| {
            var studio = try Studio.init(.none);
            defer studio.deinit();
            studio.world.getComponentMut(studio.sun, components.LightComponent).?.intensity = 0;
            studio.world.getComponentMut(studio.sun, components.Environment).?.* = .{ .sky = .color, .sky_color = .{ 0.5, 0.5, 0.5, 1 }, .bounced_light = if (case.bounces) .medium else .off };
            if (case.closed) try room(&studio, .{ 8, 4, 8 }) else try Studio.block(&studio.world, "Ground", .{ 0, -0.5, 0 }, .{ 40, 1, 40 });
            studio.eye = .lookingAt(math.vec3(0, 2, 3.5), math.vec3(0, 2, 0));
            try studio.put("smoke", textOf(smoke));
            _ = try studio.play(&.{ .name = "smoke", .place = .{ .position = .{ 0, if (smoke == .live) 1.2 else 2, 0 } } });
            studio.run(30);
            const pixels = try studio.picture(wide, high);
            defer allocator.free(pixels);
            one.* = support.meanLuma(pixels, wide, wide / 2 - 5, wide / 2 + 5, high / 2 - 5, high / 2 + 5);
        }
        std.debug.print("effects, {t} where light bounces: outdoors {d:.1}, without {d:.1}; in a closed room {d:.1}, without {d:.1}\n", .{ smoke, bright[1], bright[0], bright[3], bright[2] });
        // There to be seen, or being dark says nothing.
        try testing.expect(bright[2] > 40);
        try testing.expect(bright[3] < 6);
        try testing.expect(@abs(bright[1] - bright[0]) < 0.2 * bright[0]);
    }
}

/// How bright the end of the room is that whoever plays looks at.
fn endOf(studio: *Studio) !f64 {
    const pixels = try studio.seen(wide, high);
    defer allocator.free(pixels);
    return support.meanLuma(pixels, wide, wide / 4, wide * 3 / 4, high / 4, high * 3 / 4);
}

test "effects: a fire's light goes on into the room when somebody turns away from it, a mirror's pictures or not" {
    for ([_]bool{ false, true }) |mirrors| {
        var studio = try Studio.init(.none);
        defer studio.deinit();
        const world = &studio.world;
        world.getComponentMut(studio.sun, components.LightComponent).?.intensity = 0;
        world.getComponentMut(studio.sun, components.Environment).?.* = .{ .sky = .color, .sky_color = .{ 0, 0, 0, 1 }, .bounced_light = .low };
        try room(&studio, .{ 5, 3, 12 });
        if (mirrors) {
            const probe = try world.createNamedEntity("Mirror");
            try world.setComponent(probe, Transform, .{ .position = math.vec3(0, 1.5, 0) });
            try world.setComponent(probe, components.ReflectionProbe, .{ .size = .{ 5, 3, 12, 0 }, .resolution = 16, .realtime = true });
        }
        try studio.put("fire",
            \\{"length": 30, "lights": [{"name": "glow", "color": "#ffffff", "strength": 60, "range": 3.5}]}
        );
        _ = try studio.play(&.{ .name = "fire", .place = .{ .position = .{ 0, 1.2, 4.5 } } });
        const at = math.vec3(0, 1.5, 0);
        // Facing the fire until its light has settled, then away from it: none of what is
        // seen now is within its range.
        studio.eye = .lookingAt(at, math.vec3(0, 1.4, 4));
        for (0..90) |_| {
            studio.run(1);
            try studio.frame(wide, high);
        }
        studio.eye = .lookingAt(at, math.vec3(0, 1.4, -4));
        studio.run(1);
        const first = try endOf(&studio);
        var least = first;
        var most = first;
        for (0..12) |_| {
            for (0..9) |_| {
                studio.run(1);
                try studio.frame(wide, high);
            }
            studio.run(1);
            const now = try endOf(&studio);
            least = @min(least, now);
            most = @max(most, now);
        }
        std.debug.print("effects, a fire behind the camera{s}: {d:.1} at once, then {d:.1} to {d:.1}\n", .{ if (mirrors) ", with a mirror" else "", first, least, most });
        try testing.expect(first > 12);
        try testing.expect(least > 0.85 * first and most < 1.15 * first);
    }
}
