//! The light of what is far away (docs/RENDERING.md → "Bounced light"), picture after picture as a
//! window has them: a garage is as light from afar as from near by, all the way there, after a leap,
//! while a lamp in it goes on and when the world's origin moves.
const std = @import("std");
const wgpu = @import("wgpu");
const adapter_class = @import("adapter_class.zig");
const light_picture = @import("light_picture.zig");
const live_tests = @import("light_follow_tests.zig");
const headless = @import("headless.zig");
const support = @import("trace_test_support.zig");
const world_renderer = @import("world_renderer.zig");
const components = @import("../components/mod.zig");
const floating_origin = @import("../procgen/floating_origin.zig");
const math = @import("../math/vec.zig");
const Entity = @import("../ecs/sparse_set.zig").Entity;
const Transform = @import("../math/transform.zig").Transform;
const lab = support.lab;

const testing = std.testing;
const allocator = testing.allocator;
const Live = live_tests.Live;
const Quality = components.EnvironmentBouncedLight;

/// Five metres wide, two and a half high and ten deep, open towards +z, on a meadow; and the middle of its back wall.
const garage = math.vec3(0, 1.3, -10);

/// The lamp in it, if it is night.
fn openGarage(now: *Live, quality: Quality, day: bool) !?Entity {
    const white = live_tests.painted(.{ 0.82, 0.8, 0.76 }, 0.95);
    _ = try now.build(.{ -80, -0.3, -80 }, .{ 80, 0, 120 }, live_tests.painted(.{ 0.3, 0.42, 0.2 }, 0.95));
    _ = try now.build(.{ -2.7, 0, -10.2 }, .{ -2.5, 2.6, 0.2 }, white);
    _ = try now.build(.{ 2.5, 0, -10.2 }, .{ 2.7, 2.6, 0.2 }, white);
    _ = try now.build(.{ -2.5, 0, -10.2 }, .{ 2.5, 2.6, -10 }, white);
    _ = try now.build(.{ -2.7, 2.6, -10.2 }, .{ 2.7, 2.8, 0.2 }, white);
    if (day) {
        // Behind it, so that its inside has only what the meadow throws back.
        try now.daylightFrom(quality, 20);
        return null;
    }
    const sky = try now.world.createEntity();
    try now.world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0.002, 0.003, 0.006, 1 }, .horizon_color = .{ 0.002, 0.003, 0.006, 1 }, .ground_color = .{ 0.001, 0.001, 0.001, 1 }, .bounced_light = quality });
    return try now.lampAt(.{ 0, 2.2, -4 }, .{ 1, 0.85, 0.6 }, 6);
}

/// Seen from `away` metres before its back wall, which is as large in the picture from everywhere.
fn stands(now: *Live, away: f32) void {
    now.from = .lookingAt(garage + math.vec3(0, 0, away), garage);
    now.from.fov_y = 2 * std.math.atan(@as(f32, 3) / away);
}

/// How bright that wall is now, of 255.
fn wall(now: *Live, away: f32) !f64 {
    const picture = try now.shown();
    defer allocator.free(picture);
    return live_tests.brightBeside(picture, away, now.from.fov_y, .{ 0, 1.6 });
}

test "light_far: driving up to an open garage its inside is as light all the way, by day and at night" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // From afar the probes stand four, six or eight metres apart, none of them in it. Those outdoors made its inside as
    // light as the day and as dark as the night, and it changed once or twice on the way.
    var good = true;
    for ([_]bool{ true, false }) |day| for ([_]Quality{ .low, .medium }) |quality| {
        const now = try Live.init();
        defer now.deinit();
        _ = try openGarage(now, quality, day);
        const starts: f32 = 70;
        const metres_a_picture: f32 = 14.0 / 60.0;
        stands(now, starts);
        try now.rest();
        const first = try wall(now, starts);
        var before = first;
        var most: f64 = 0;
        var where: f32 = 0;
        var brightest = first;
        var darkest = first;
        var away = starts;
        while (away > 14) {
            away -= metres_a_picture;
            stands(now, away);
            try now.frames(1);
            const is = try wall(now, away);
            if (@abs(is - before) > most) {
                most = @abs(is - before);
                where = away;
            }
            brightest = @max(brightest, is);
            darkest = @min(darkest, is);
            before = is;
        }
        const said = "garage {s} {t}: {d:.1} from {d} m, {d:.1} to {d:.1} on the way, {d:.1} at the end; {d:.2} at most from one picture to the next, {d:.1} m away\n";
        const told = .{ if (day) "day" else "night", quality, first, starts, darkest, brightest, before, most, where };
        lab.say(said, told);
        if (brightest - darkest < 16 and most < 3) continue;
        std.debug.print(said, told);
        good = false;
    };
    try testing.expect(good);
}

test "light_far: a wall that is a few texels wide has its light in every picture of a drive" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Now and then none of its texels is one of those that look, and all that was known of it went with that: it was
    // white for one picture.
    var good = true;
    for ([_]Quality{ .low, .medium }) |quality| {
        const now = try Live.init();
        defer now.deinit();
        const white = live_tests.painted(.{ 0.82, 0.8, 0.76 }, 0.95);
        _ = try now.build(.{ -80, -0.3, -80 }, .{ 80, 0, 140 }, live_tests.painted(.{ 0.3, 0.42, 0.2 }, 0.95));
        // A shed with a door, and all that shows of its inside is behind that.
        _ = try now.build(.{ -2.6, 0, -6.2 }, .{ -2.4, 2.6, 0 }, white);
        _ = try now.build(.{ 2.4, 0, -6.2 }, .{ 2.6, 2.6, 0 }, white);
        _ = try now.build(.{ -2.4, 0, -6.2 }, .{ 2.4, 2.6, -6 }, white);
        _ = try now.build(.{ -2.6, 2.6, -6.2 }, .{ 2.6, 2.8, 0 }, white);
        _ = try now.build(.{ -2.4, 0, -0.2 }, .{ -0.9, 2.6, 0 }, white);
        _ = try now.build(.{ 0.9, 0, -0.2 }, .{ 2.4, 2.6, 0 }, white);
        _ = try now.build(.{ -0.9, 2.1, -0.2 }, .{ 0.9, 2.6, 0 }, white);
        try now.daylightFrom(quality, 20);
        const looks_at = math.vec3(0, 1.1, -6);
        now.from.fov_y = math.toRadians(60.0);
        var away: f32 = 60;
        var most: f64 = 0;
        var where: f32 = 0;
        var two: ?[2]f64 = null;
        var before: ?f64 = null;
        while (away > 40) : (away -= 14.0 / 60.0) {
            const fov = now.from.fov_y;
            now.from = .lookingAt(looks_at + math.vec3(0, 0, away), looks_at);
            now.from.fov_y = fov;
            if (before == null) try now.rest() else try now.frames(1);
            const picture = try now.shown();
            defer allocator.free(picture);
            const is = live_tests.brightAround(picture, away, fov, 0.5);
            // One that is unlike both beside it. The wall grows by a row of pixels now and then, and that stays.
            if (two) |was| {
                const off = @min(@abs(was[1] - was[0]), @abs(was[1] - is));
                if ((was[1] > was[0]) == (was[1] > is) and off > most) {
                    most = off;
                    where = away;
                }
            }
            if (before) |was| two = .{ was, is };
            before = is;
        }
        lab.say("few texels {t}: {d:.2} at most in one picture alone, {d:.1} m away\n", .{ quality, most, where });
        if (most < 8) continue;
        std.debug.print("few texels {t}: {d:.2} at most in one picture alone, {d:.1} m away\n", .{ quality, most, where });
        good = false;
    }
    try testing.expect(good);
}

/// Where one of three rows of six small blocks is, in pixels to the right of the middle and up. Each covers one texel of two by
/// two pixels, and none is among the same eight by eight texels as another.
fn placed(block: usize) [2]f32 {
    const along = 20 * @as(f32, @floatFromInt(block % 6)) - 50;
    return .{ along + std.math.copysign(@as(f32, 20), along) + 1, 20 * @as(f32, @floatFromInt(block / 6)) - 19 };
}

/// How light the blocks of `placed` are on average in a picture of 192 by 128.
fn lightOfBlocks(now: *Live) !f64 {
    const picture = try now.shown();
    defer allocator.free(picture);
    var sum: f64 = 0;
    for (0..18) |block| {
        const right, const up = placed(block);
        const x: usize = @intFromFloat(95.5 + right);
        const y: usize = @intFromFloat(63.5 - up);
        for (picture[(y * 192 + x) * 4 ..][0..3]) |lane| sum += @floatFromInt(lane);
    }
    return sum / (18 * 3);
}

test "light_far: things a texel large are as light as large ones in their place, as soon as one looks at them" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Nothing beside such a thing says what light is usual there. What its own rays found was taken for a stroke of luck, and
    // it was dark, at first or for good.
    var good = true;
    for ([_]Quality{ .low, .medium }) |quality| {
        const passes = [_]usize{ 1, 1, 1, 1, 2, 4, 5, 15, 30, 120 };
        var small: [passes.len]f64 = undefined;
        var large: f64 = 0;
        for ([_]f32{ 4, 0.95 }) |half| {
            const now = try Live.init();
            defer now.deinit();
            _ = try now.build(.{ -80, -0.3, -80 }, .{ 80, 0, 140 }, live_tests.painted(.{ 0.3, 0.42, 0.2 }, 0.95));
            // A hall that is open in front, so that all their light has bounced.
            const white = live_tests.painted(.{ 0.82, 0.8, 0.76 }, 0.95);
            _ = try now.build(.{ -9.2, 0, -12.2 }, .{ -9, 7, 0 }, white);
            _ = try now.build(.{ 9, 0, -12.2 }, .{ 9.2, 7, 0 }, white);
            _ = try now.build(.{ -9, 0, -12.2 }, .{ 9, 7, -12 }, white);
            _ = try now.build(.{ -9.2, 7, -12.2 }, .{ 9.2, 7.2, 0 }, white);
            const away: f32 = 30;
            const a_metre = 64 / @tan(math.toRadians(12.0)) / away;
            for (0..18) |block| {
                const right, const up = placed(block);
                _ = try now.build(.{ (right - half) / a_metre, 2.7 + (up - half) / a_metre, -4.2 }, .{ (right + half) / a_metre, 2.7 + (up + half) / a_metre, -4 }, live_tests.painted(.{ 0.3, 0.3, 0.3 }, 0.95));
            }
            // The sun is behind it.
            try now.daylightFrom(quality, 20);
            const eye = math.vec3(0, 2.7, away - 4);
            now.from = .lookingAt(eye, eye + math.vec3(60, 0, away));
            now.from.fov_y = math.toRadians(24.0);
            try now.rest();
            now.from = .lookingAt(eye, math.vec3(0, 2.7, -4));
            now.from.fov_y = math.toRadians(24.0);
            if (half > 1) {
                try now.frames(40);
                large = try lightOfBlocks(now);
            } else for (passes, &small) |pictures, *mean| {
                try now.frames(pictures);
                mean.* = try lightOfBlocks(now);
            }
        }
        var most: f64 = 0;
        var worst: usize = 0;
        var pictures: usize = 0;
        for (passes, small) |passed, is| {
            pictures += passed;
            if (@abs(is - large) <= most) continue;
            most = @abs(is - large);
            worst = pictures;
        }
        const said = "small {t}: {d:.1} off the large ones at most, in picture {d}; {d:.1} in the first and {d:.1} in the last, the large ones {d:.1}\n";
        const told = .{ quality, most, worst, small[0], small[passes.len - 1], large };
        lab.say(said, told);
        if (most < 5) continue;
        std.debug.print(said, told);
        good = false;
    }
    try testing.expect(good);
}
test "light_far: after a leap a lit garage is right within a second, and its light stands still" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var good = true;
    for ([_]Quality{ .low, .medium }) |quality| {
        const now = try Live.init();
        defer now.deinit();
        const lamp = (try openGarage(now, quality, false)).?;
        now.from = .lookingAt(math.vec3(70, 2, 100), math.vec3(80, 2, 200));
        try now.rest();
        const away: f32 = 45;
        stands(now, away);
        try now.frames(60);
        const early = try wall(now, away);
        try now.frames(240);
        const late = try wall(now, away);
        var most: f64 = 0;
        var before = late;
        for (0..60) |_| {
            try now.frames(1);
            const is = try wall(now, away);
            most = @max(most, @abs(is - before));
            before = is;
        }
        // Its lamp goes out, and on again.
        const light = now.world.getComponentMut(lamp, components.LightComponent).?;
        const strength = light.intensity;
        light.intensity = 0;
        try now.frames(90);
        const dark = try wall(now, away);
        now.world.getComponentMut(lamp, components.LightComponent).?.intensity = strength;
        try now.frames(90);
        const again = try wall(now, away);
        const said = "leap {t}: {d:.1} after a second, {d:.1} after five, {d:.2} at most from one picture to the next; {d:.1} without its lamp, {d:.1} with it again\n";
        const told = .{ quality, early, late, most, dark, again };
        lab.say(said, told);
        if (@abs(early - late) < 6 and most < 1 and dark < 0.2 * late and @abs(again - late) < 8) continue;
        std.debug.print(said, told);
        good = false;
    }
    try testing.expect(good);
}

test "light_far: a wall far away stays as light as in a still picture" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // What is known of it is mixed with a little that is new in each picture, and rounded down every time it was darker. So it
    // was while the later chances of a ray's way turned together from picture to picture. In grey paint, for a still picture
    // follows a ray twice as far, which shows in a white garage.
    var good = true;
    for ([_]Quality{ .low, .medium }) |quality| {
        const now = try Live.init();
        defer now.deinit();
        const grey = live_tests.painted(.{ 0.3, 0.3, 0.3 }, 0.95);
        _ = try now.build(.{ -80, -0.3, -80 }, .{ 80, 0, 120 }, live_tests.painted(.{ 0.6, 0.6, 0.6 }, 0.95));
        _ = try now.build(.{ -2.7, 0, -10.2 }, .{ -2.5, 2.6, 0.2 }, grey);
        _ = try now.build(.{ 2.5, 0, -10.2 }, .{ 2.7, 2.6, 0.2 }, grey);
        _ = try now.build(.{ -2.5, 0, -10.2 }, .{ 2.5, 2.6, -10 }, grey);
        _ = try now.build(.{ -2.7, 2.6, -10.2 }, .{ 2.7, 2.8, 0.2 }, grey);
        // Behind it, and so strong that its inside is as bright as another's.
        try now.daylightFrom(quality, 20);
        for (now.world.entitiesWith(components.LightComponent)) |sun| now.world.getComponentMut(sun, components.LightComponent).?.intensity *= 16;
        const away: f32 = 45;
        stands(now, away);
        try now.rest();
        try now.frames(120);
        // Its mean over eight moments: it goes up and down a little.
        var settled: f64 = 0;
        for (0..8) |_| {
            try now.frames(30);
            settled += try wall(now, away) / 8;
        }
        const still = try now.right();
        defer allocator.free(still);
        const right = live_tests.brightBeside(still, away, now.from.fov_y, .{ 0, 1.6 });
        const said = "settled {t}: a wall far away has {d:.2} of 255, and {d:.2} in a still picture\n";
        const told = .{ quality, settled, right };
        lab.say(said, told);
        if (@abs(settled - right) < 1) continue;
        std.debug.print(said, told);
        good = false;
    }
    try testing.expect(good);
}

test "light_far: a wall that a small lamp panel lights has its light as soon as one looks at it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Rays from the wall seldom meet the panel. The first that did lit up metres of it.
    var good = true;
    for ([_]Quality{ .low, .medium }) |quality| {
        const now = try Live.init();
        defer now.deinit();
        _ = try now.build(.{ -80, -0.3, -80 }, .{ 80, 0, 120 }, live_tests.painted(.{ 0.3, 0.42, 0.2 }, 0.95));
        _ = try now.build(.{ -12, 0, -0.4 }, .{ 12, 8, 0 }, live_tests.painted(.{ 0.82, 0.8, 0.76 }, 0.95));
        var panel = live_tests.painted(.{ 0.8, 0.8, 0.8 }, 0.9);
        panel.emissive = .{ 1, 0.85, 0.6, 1 };
        panel.emissive_strength = 100;
        _ = try now.build(.{ -0.2, 0.8, 15 }, .{ 0.2, 1.2, 15.04 }, panel);
        const sky = try now.world.createEntity();
        try now.world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0.002, 0.003, 0.006, 1 }, .horizon_color = .{ 0.002, 0.003, 0.006, 1 }, .ground_color = .{ 0.001, 0.001, 0.001, 1 }, .bounced_light = quality });
        // A world without a sun has one of its own.
        const sun = try now.world.createEntity();
        try now.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 0 });
        const away: f32 = 40;
        const eye = math.vec3(0, 4, away);
        now.from = .lookingAt(eye, eye + math.vec3(60, 0, -away));
        now.from.fov_y = math.toRadians(24.0);
        try now.rest();
        now.from = .lookingAt(eye, math.vec3(0, 4, 0));
        now.from.fov_y = math.toRadians(24.0);
        const passes = [_]usize{ 1, 1, 1, 2, 5, 10, 40, 240 };
        var had: [passes.len][11]f64 = undefined;
        for (passes, &had) |pictures, *row| {
            try now.frames(pictures);
            const picture = try now.shown();
            defer allocator.free(picture);
            for (row, 0..) |*bright, at| bright.* = live_tests.brightBeside(picture, away, now.from.fov_y, .{ @floatFromInt(at), @floatFromInt(at + 1) });
        }
        const last = &had[passes.len - 1];
        var most: f64 = 0;
        var pictures: usize = 0;
        var worst: usize = 0;
        for (passes[0 .. passes.len - 1], had[0 .. passes.len - 1]) |passed, *row| {
            pictures += passed;
            for (row, last) |is, right| if (@abs(is - right) > most) {
                most = @abs(is - right);
                worst = pictures;
            };
        }
        const said = "panel {t}: a metre of the wall is {d:.1} off at most, in picture {d}; its middle has {d:.1}\n";
        const told = .{ quality, most, worst, last[0] };
        lab.say(said, told);
        if (most < 12 and last[0] > 20) continue;
        std.debug.print(said, told);
        good = false;
    }
    try testing.expect(good);
}

/// The middle of that wall in squares of half a metre, each as bright as its pixels are, of 255.
fn squares(now: *Live, sides: [2]u32) ![4 * 8]f64 {
    const picture = try now.shown();
    defer allocator.free(picture);
    const a_metre = @as(f64, @floatFromInt(sides[1])) / 6;
    var sums: [4 * 8]f64 = @splat(0);
    var counts: [4 * 8]f64 = @splat(0);
    for (0..sides[1]) |down| for (0..sides[0]) |along| {
        const x = (@as(f64, @floatFromInt(along)) + 0.5 - @as(f64, @floatFromInt(sides[0])) / 2) / a_metre + 2;
        const y = (@as(f64, @floatFromInt(down)) + 0.5 - @as(f64, @floatFromInt(sides[1])) / 2) / a_metre + 1;
        if (x < 0 or x >= 4 or y < 0 or y >= 2) continue;
        const square = @as(usize, @intFromFloat(y * 2)) * 8 + @as(usize, @intFromFloat(x * 2));
        for (picture[(down * sides[0] + along) * 4 ..][0..3]) |lane| sums[square] += @floatFromInt(lane);
        counts[square] += 3;
    };
    for (&sums, counts) |*sum, count| sum.* /= count;
    return sums;
}

test "light_far: who walks past an open door, runs up to it or looks up and down, sees the floor behind it as dark as who stands there" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // In a row of the picture with it is the foot of the sunlit wall beside the door, a few centimetres above its plane:
    // with each picture a little more of that light was taken for the floor's. And its rows are metres apart: while one
    // looks up, turns or runs up to it, the light before the door ran in from row to row.
    var good = true;
    for ([_]Quality{ .low, .medium }) |quality| {
        const now = try Live.init();
        defer now.deinit();
        const white = live_tests.painted(.{ 0.82, 0.8, 0.76 }, 0.95);
        _ = try now.build(.{ -80, -0.3, -80 }, .{ 80, 0, 120 }, live_tests.painted(.{ 0.3, 0.42, 0.2 }, 0.95));
        _ = try now.build(.{ -5, 0, -10 }, .{ 5, 0.03, 0 }, live_tests.painted(.{ 0.6, 0.6, 0.6 }, 0.95));
        _ = try now.build(.{ -5.2, 0, -10.2 }, .{ -5, 3, 0 }, white);
        _ = try now.build(.{ 5, 0, -10.2 }, .{ 5.2, 3, 0 }, white);
        _ = try now.build(.{ -5, 0, -10.2 }, .{ 5, 3, -10 }, white);
        _ = try now.build(.{ -5.2, 3, -10.2 }, .{ 5.2, 3.2, 0.2 }, white);
        _ = try now.build(.{ -5.2, 0, 0 }, .{ -1.2, 3, 0.2 }, white);
        _ = try now.build(.{ 1.2, 0, 0 }, .{ 5.2, 3, 0.2 }, white);
        _ = try now.build(.{ -1.2, 2.2, 0 }, .{ 1.2, 3, 0.2 }, white);
        try now.daylightFrom(quality, 200);
        const Walk = struct {
            fn to(it: *Live, along: f32, up: f32, away: f32) void {
                it.from = .lookingAt(math.vec3(along, 1.65, away), math.vec3(0, 0.6 + up, 0));
                it.from.fov_y = math.toRadians(5.0);
            }

            /// How bright the floor is from four to six metres behind the door, of 255.
            fn floor(it: *Live, along: f32) !f64 {
                const picture = try it.shown();
                defer allocator.free(picture);
                const scale = 64 / @tan(math.toRadians(2.5));
                const ahead = math.normalize3(math.vec3(-along, -1.05, -32));
                const right = math.normalize3(math.cross3(ahead, math.vec3_up));
                const up = math.cross3(right, ahead);
                var sum: f64 = 0;
                for (0..8) |back| for (0..8) |aside| {
                    const off = math.vec3(-0.4 + 0.1 * @as(f32, @floatFromInt(aside)), 0.03, -4 - 0.25 * @as(f32, @floatFromInt(back))) - math.vec3(along, 1.65, 32);
                    const far = math.dot3(off, ahead)[0];
                    const x: usize = @intFromFloat(96 + scale * math.dot3(off, right)[0] / far);
                    const y: usize = @intFromFloat(64 - scale * math.dot3(off, up)[0] / far);
                    for (picture[(y * 192 + x) * 4 ..][0..3]) |lane| sum += @floatFromInt(lane);
                };
                return sum / (64 * 3);
            }
        };
        Walk.to(now, 4, 0, 32);
        try now.rest();
        try now.frames(120);
        const stood = try Walk.floor(now, 4);
        // Half a metre up at the door and back, in a second.
        for (0..60) |picture| {
            const way = @as(f32, @floatFromInt(picture + 1)) / 30;
            Walk.to(now, 4, 0.5 * if (way < 1) way else 2 - way, 32);
            try now.frames(1);
        }
        const looked = try Walk.floor(now, 4);
        Walk.to(now, 4, 0, 40);
        try now.frames(180);
        for (0..60) |picture| {
            Walk.to(now, 4, 0, 40 - 8 * @as(f32, @floatFromInt(picture + 1)) / 60);
            try now.frames(1);
        }
        const ran = try Walk.floor(now, 4);
        Walk.to(now, -4, 0, 32);
        try now.frames(180);
        for (0..60) |picture| {
            Walk.to(now, -4 + 8 * @as(f32, @floatFromInt(picture + 1)) / 60, 0, 32);
            try now.frames(1);
        }
        const walked = try Walk.floor(now, 4);
        const said = "past {t}: the floor is {d:.1} bright where one stands, {d:.1} after a look up and down, {d:.1} after a run of eight metres up to it, and {d:.1} after eight metres past the door\n";
        const told = .{ quality, stood, looked, ran, walked };
        lab.say(said, told);
        if (@max(@abs(looked - stood), @abs(ran - stood), @abs(walked - stood)) < 5) continue;
        std.debug.print(said, told);
        good = false;
    }
    try testing.expect(good);
}

/// A garage at night that is open in front, with a lamp panel under its ceiling, and three metres from it the wall of a barn.
fn darkLawn(now: *Live, quality: Quality, x: f32) !Entity {
    const white = live_tests.painted(.{ 0.82, 0.8, 0.76 }, 0.95);
    const red = live_tests.painted(.{ 0.55, 0.22, 0.16 }, 0.95);
    _ = try now.build(.{ -150, -0.3, -150 }, .{ 150, 0, 150 }, live_tests.painted(.{ 0.3, 0.42, 0.2 }, 0.95));
    _ = try now.build(.{ x - 1.8, 0, -6.2 }, .{ x - 1.6, 2.4, 0 }, white);
    _ = try now.build(.{ x + 1.6, 0, -6.2 }, .{ x + 1.8, 2.4, 0 }, white);
    _ = try now.build(.{ x - 1.6, 0, -6.2 }, .{ x + 1.6, 2.4, -6 }, white);
    _ = try now.build(.{ x - 1.8, 2.4, -6.2 }, .{ x + 1.8, 2.6, 0 }, white);
    // And the wall of a barn, three metres from it.
    _ = try now.build(.{ x + 4.85, 0, -12.2 }, .{ x + 5.1, 5, 0 }, red);
    _ = try now.build(.{ x + 5.1, 0, -0.2 }, .{ x + 7.9, 5, 0 }, red);
    var panel = live_tests.painted(.{ 0.8, 0.8, 0.8 }, 0.9);
    panel.emissive = .{ 1, 0.93, 0.82, 1 };
    panel.emissive_strength = 100;
    _ = try now.build(.{ x - 0.3, 2.35, -3.3 }, .{ x + 0.3, 2.39, -2.7 }, panel);
    const sky = try now.world.createEntity();
    try now.world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0.0022, 0.0034, 0.0068, 1 }, .horizon_color = .{ 0.006, 0.0068, 0.008, 1 }, .ground_color = .{ 0.0018, 0.00168, 0.00144, 1 }, .bounced_light = quality });
    const sun = try now.world.createEntity();
    try now.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 0 });
    return sky;
}

test "light_far: a film of the dark lawn beside a lit garage has no light that comes and goes on it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // One ray in thousands from that lawn gets into the gap between the lamp and the ceiling, and brought half of all its
    // light in one picture. And in the first picture, which has none before it, three of four texels hadn't looked whether
    // something stands over them: the foot of the garage had the probes' light in one picture and its own in the next.
    var good = true;
    for ([_]Quality{ .low, .medium }) |quality| {
        const now = try Live.init();
        defer now.deinit();
        _ = try darkLawn(now, quality, 0);
        now.from = .lookingAt(math.vec3(0, 1.65, 39), math.vec3(2.4, 0, -1.5));
        now.from.fov_y = math.toRadians(3.6);
        now.renderer.film = true;
        now.renderer.film_number = 1;
        const device = try headless.sharedDevice();
        var before: [24 * 16]f64 = undefined;
        var began: f64 = 0;
        var lawn: f64 = 0;
        var worst: usize = 0;
        for (0..100) |picture| {
            const pixels = try headless.renderToPixels(allocator, &now.renderer, device.instance, &now.world, now.from.camera(), 192, 128, @as(f32, @floatFromInt(picture)) / 60, null);
            defer allocator.free(pixels);
            // In squares of eight pixels.
            var bright: [24 * 16]f64 = @splat(0);
            for (0..128) |down| for (0..192) |along| for (pixels[(down * 192 + along) * 4 ..][0..3]) |lane| {
                bright[down / 8 * 24 + along / 8] += @as(f64, @floatFromInt(lane)) / (64 * 3);
            };
            // All of it in the first ones, and then the lawn before the garage, which is below the ninth row.
            if (picture > 0) for (bright, before, 0..) |is, was, square| {
                if (picture < 10) began = @max(began, @abs(is - was));
                if (square < 9 * 24 or @abs(is - was) <= lawn) continue;
                lawn = @abs(is - was);
                worst = picture + 1;
            };
            before = bright;
            if (picture + 1 == 100) try lab.showPictures("lawn", 192, 128, &.{pixels});
        }
        const said = "film {t}: eight by eight pixels change by {d:.1} at most in the first ten pictures, and those of the lawn by {d:.1}, in picture {d}\n";
        const told = .{ quality, began, lawn, worst };
        lab.say(said, told);
        if (began < 6 and lawn < 5) continue;
        std.debug.print(said, told);
        good = false;
    }
    try testing.expect(good);
}

/// Two views of one scene: one moves, and the other has stood for two seconds where that one is.
const Both = struct {
    moves: *Live,
    stands: *Live,
    size: [2]u32,

    fn init(scene: *const fn (*Live, Quality) anyerror!void, quality: Quality, size: [2]u32, from: world_renderer.EntityCamera) !Both {
        const moves = try view(scene, quality, size, from);
        errdefer moves.deinit();
        return .{ .moves = moves, .stands = try view(scene, quality, size, from), .size = size };
    }

    fn view(scene: *const fn (*Live, Quality) anyerror!void, quality: Quality, size: [2]u32, from: world_renderer.EntityCamera) !*Live {
        const now = try before(scene, quality, size, from);
        errdefer now.deinit();
        try now.rest();
        return now;
    }

    /// A view that hasn't drawn anything yet.
    fn before(scene: *const fn (*Live, Quality) anyerror!void, quality: Quality, size: [2]u32, from: world_renderer.EntityCamera) !*Live {
        const now = try Live.init();
        errdefer now.deinit();
        const device = try headless.sharedDevice();
        const large = try world_renderer.ColorTarget.create(device.device, size[0], size[1]);
        now.target.deinit();
        now.target = large;
        try scene(now, quality);
        now.from = from;
        return now;
    }

    fn deinit(self: Both) void {
        self.moves.deinit();
        self.stands.deinit();
    }

    /// What both show from there: the one that moves, and the other after two seconds.
    fn shown(self: Both, from: world_renderer.EntityCamera) ![2][]u8 {
        self.stands.from = from;
        try self.stands.frames(120);
        const moving = try self.moves.shown();
        errdefer allocator.free(moving);
        return .{ moving, try self.stands.shown() };
    }

    fn grey(picture: []const u8, pixel: usize) f64 {
        var sum: f64 = 0;
        for (picture[pixel * 4 ..][0..3]) |lane| sum += @floatFromInt(lane);
        return sum / 3;
    }
};

/// A street by day with houses, and before them posts, masts and twigs that are a texel wide or less.
fn street(now: *Live, quality: Quality) !void {
    const plaster = live_tests.painted(.{ 0.6, 0.58, 0.55 }, 0.95);
    const wood = live_tests.painted(.{ 0.4, 0.38, 0.35 }, 0.95);
    _ = try now.build(.{ -40, -0.3, -80 }, .{ 40, 0, 20 }, live_tests.painted(.{ 0.3, 0.29, 0.25 }, 0.95));
    for (0..7) |house| {
        const near = -6 - 10 * @as(f32, @floatFromInt(house));
        _ = try now.build(.{ -12, 0, near - 7 }, .{ -6, 6, near }, live_tests.painted(.{ 0.2, 0.26, 0.4 }, 0.95));
        _ = try now.build(.{ 6, 0, near - 7 }, .{ 12, 6, near }, plaster);
    }
    for (0..28) |number| {
        const along = -6 - 2 * @as(f32, @floatFromInt(number));
        _ = try now.build(.{ -3.05, 0, along - 0.1 }, .{ -2.95, 3, along }, plaster);
        _ = try now.build(.{ 2.97, 0, along - 0.06 }, .{ 3.03, 4, along }, wood);
        // A twig that lies across and one that hangs.
        const up = 2.2 + 0.31 * @as(f32, @floatFromInt(number % 7));
        _ = try now.build(.{ 3.2, up, along - 0.04 }, .{ 4.4, up + 0.04, along }, wood);
        _ = try now.build(.{ 3.8, up - 0.6, along - 1 }, .{ 3.84, up, along - 0.96 }, wood);
    }
    try now.daylightFrom(quality, 200);
}

test "light_far: slim things far away are as light while one runs past them as where one stands" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // What had just come into view showed what one or two rays had found: posts and twigs were dark in one texel and light in
    // the next, and the walls behind them had patches.
    const from = struct {
        fn from(number: usize) world_renderer.EntityCamera {
            const far = 4 - 8 * @as(f32, @floatFromInt(number)) / 60;
            var camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 1.65, far), math.vec3(0, 1.5, far - 64));
            camera.fov_y = math.toRadians(50.0);
            return camera;
        }
    }.from;
    var good = true;
    for ([_]Quality{ .low, .medium }) |quality| {
        const both = try Both.init(street, quality, .{ 640, 360 }, from(0));
        defer both.deinit();
        var most: usize = 0;
        var worst: usize = 0;
        var lighter: usize = 0;
        for (1..49) |number| {
            both.moves.from = from(number);
            try both.moves.frames(1);
            if (number % 12 != 0) continue;
            const pictures = try both.shown(from(number));
            defer for (pictures) |picture| allocator.free(picture);
            var off: usize = 0;
            var over: usize = 0;
            for (0..640 * 360) |pixel| {
                const more = Both.grey(pictures[0], pixel) - Both.grey(pictures[1], pixel);
                off += @intFromBool(more < -24);
                over += @intFromBool(more > 24);
            }
            lighter = @max(lighter, over);
            if (off < most) continue;
            try lab.showPictures(if (quality == .low) "street, low" else "street, medium", 640, 360, &pictures);
            most = off;
            worst = number;
        }
        const said = "street {t}: {d} pixels are too dark by more than 24 of 255 at most, in picture {d}, and {d} too light\n";
        const told = .{ quality, most, worst, lighter };
        lab.say(said, told);
        if (most < 60 and lighter < 150) continue;
        std.debug.print(said, told);
        good = false;
    }
    try testing.expect(good);
}

const Dots = struct { pixels: usize = 0, first: [2]usize = .{ 0, 0 } };

/// How many places of the middle one of three pictures in a row flash: pixels side by side that are lighter there, by more than 40
/// of 255, than all of the seven by seven around them in the one before and in the one after. And how many of them are wrong: the
/// lightest pixel is by more than 25 lighter than the nine around it are in `settled`, which is what one sees who stands there.
fn flashes(pictures: *const [3][]const u8, settled: []const u8, width: usize) ![2]usize {
    const size = pictures[1].len / 4;
    const lit = try allocator.alloc(bool, size);
    defer allocator.free(lit);
    @memset(lit, false);
    for (3..size / width - 3) |row| pixels: for (3..width - 3) |column| {
        const own = Both.grey(pictures[1], row * width + column);
        for ([_][]const u8{ pictures[0], pictures[2] }) |other| if (own - Both.grey(other, row * width + column) <= 40) continue :pixels;
        for ([_][]const u8{ pictures[0], pictures[2] }) |other| for (row - 3..row + 4) |y| for (column - 3..column + 4) |x| {
            if (own - Both.grey(other, y * width + x) <= 40) continue :pixels;
        };
        lit[row * width + column] = true;
    };
    var found: [2]usize = @splat(0);
    var open: std.ArrayList(usize) = .empty;
    defer open.deinit(allocator);
    for (lit, 0..) |flashing, first| {
        if (!flashing) continue;
        found[0] += 1;
        lit[first] = false;
        var lightest = first;
        try open.append(allocator, first);
        while (open.pop()) |at| {
            if (Both.grey(pictures[1], at) > Both.grey(pictures[1], lightest)) lightest = at;
            for ([_]usize{ at - width, at, at + width }) |line| for (line - 1..line + 2) |beside| {
                if (!lit[beside]) continue;
                lit[beside] = false;
                try open.append(allocator, beside);
            };
        }
        var most: f64 = 0;
        for ([_]usize{ lightest - width, lightest, lightest + width }) |line| for (line - 1..line + 2) |beside| {
            most = @max(most, Both.grey(settled, beside));
        };
        found[1] += @intFromBool(Both.grey(pictures[1], lightest) > most + 25);
    }
    return found;
}

/// The pixels of `picture` that `other` has nowhere near: by more than 45 of 255 darker, or lighter, than all of the five by five
/// around them there.
fn dots(picture: []const u8, other: []const u8, width: usize) Dots {
    var found: Dots = .{};
    for (2..picture.len / 4 / width - 2) |row| for (2..width - 2) |column| {
        const own = Both.grey(picture, row * width + column);
        // Most are as they are there.
        if (@abs(own - Both.grey(other, row * width + column)) <= 45) continue;
        var darkest: f64 = 255;
        var lightest: f64 = 0;
        for (row - 2..row + 3) |y| for (column - 2..column + 3) |x| {
            const grey = Both.grey(other, y * width + x);
            darkest = @min(darkest, grey);
            lightest = @max(lightest, grey);
        };
        if (own >= darkest - 45 and own <= lightest + 45) continue;
        if (found.pixels == 0) found.first = .{ column, row };
        found.pixels += 1;
    };
    return found;
}

/// A street with a bare tree and a fence of thin bars on it: 40 twigs that are a pixel wide from its other end.
fn tree(now: *Live, quality: Quality) !void {
    const plaster = live_tests.painted(.{ 0.82, 0.8, 0.76 }, 0.95);
    const bark = live_tests.painted(.{ 0.42, 0.4, 0.34 }, 0.95);
    _ = try now.build(.{ -40, -0.3, -80 }, .{ 40, 0, 20 }, bark);
    for (0..7) |house| {
        const near = -6 - 10 * @as(f32, @floatFromInt(house));
        const even = house % 2 == 0;
        _ = try now.build(.{ -12, 0, near - 7 }, .{ -6, 6, near }, if (even) live_tests.painted(.{ 0.25, 0.32, 0.5 }, 0.95) else plaster);
        _ = try now.build(.{ 6, 0, near - 7 }, .{ 12, 6, near }, if (even) plaster else live_tests.painted(.{ 0.2, 0.36, 0.24 }, 0.95));
    }
    for (0..28) |number| {
        const along = -6 - 2 * @as(f32, @floatFromInt(number));
        _ = try now.build(.{ 2.97, 0, along - 0.03 }, .{ 3.03, 4, along + 0.03 }, live_tests.painted(.{ 0.45, 0.44, 0.42 }, 0.95));
    }
    for (0..60) |number| {
        const across = -2.4 + 0.08 * @as(f32, @floatFromInt(number));
        _ = try now.build(.{ across - 0.015, 0, -30.02 }, .{ across + 0.015, 1, -29.98 }, plaster);
    }
    _ = try now.build(.{ 4.4, 0, -24.1 }, .{ 4.6, 3, -23.9 }, bark);
    var dice = std.Random.DefaultPrng.init(4);
    const random = dice.random();
    for (0..40) |number| {
        const x = 3.3 + 2.4 * random.float(f32);
        const y = 2.4 + 2 * random.float(f32);
        const z = -25 + 2 * random.float(f32);
        const long = 0.2 + 0.2 * random.float(f32);
        const half: [2]f32 = if (number % 2 == 0) .{ long, 0.02 } else .{ 0.02, long };
        _ = try now.build(.{ x - half[0], y - half[1], z - 0.02 }, .{ x + half[0], y + half[1], z + 0.02 }, bark);
    }
    try now.daylightFrom(quality, 200);
}

/// The same street at night: houses, posts along one side and thin masts along the other, and two of the houses are garages with
/// a lamp panel each.
fn atNight(now: *Live, quality: Quality) !void {
    const plaster = live_tests.painted(.{ 0.82, 0.8, 0.76 }, 0.95);
    var panel = live_tests.painted(.{ 0.8, 0.8, 0.8 }, 0.95);
    panel.emissive = .{ 1, 0.85, 0.6, 1 };
    panel.emissive_strength = 18;
    _ = try now.build(.{ -40, -0.3, -80 }, .{ 40, 0, 20 }, live_tests.painted(.{ 0.42, 0.4, 0.34 }, 0.95));
    for (0..7) |house| {
        const near = -6 - 10 * @as(f32, @floatFromInt(house));
        for ([_]f32{ -9, 9 }, [_]usize{ 2, 1 }) |x, garage_at| {
            if (house != garage_at) {
                _ = try now.build(.{ x - 3, 0, near - 7 }, .{ x + 3, 6, near }, plaster);
                continue;
            }
            const back: f32 = if (x > 0) 11.9 else -11.9;
            _ = try now.build(.{ x - 3, 0, near - 7 }, .{ x + 3, 0.1, near }, plaster);
            _ = try now.build(.{ x - 3, 3, near - 7 }, .{ x + 3, 6, near }, plaster);
            _ = try now.build(.{ back - 0.1, 0, near - 7 }, .{ back + 0.1, 3, near }, plaster);
            _ = try now.build(.{ x - 3, 0, near - 7 }, .{ x + 3, 3, near - 6.8 }, plaster);
            _ = try now.build(.{ x - 3, 0, near - 0.2 }, .{ x + 3, 3, near }, plaster);
            _ = try now.build(.{ x - 0.75, 2.92, near - 4.25 }, .{ x + 0.75, 2.98, near - 2.75 }, panel);
        }
    }
    for (0..28) |number| {
        const along = -4 - 2 * @as(f32, @floatFromInt(number));
        _ = try now.build(.{ -3.05, 0, along - 0.05 }, .{ -2.95, 3, along + 0.05 }, plaster);
        _ = try now.build(.{ 2.97, 0, along - 0.03 }, .{ 3.03, 4, along + 0.03 }, live_tests.painted(.{ 0.45, 0.44, 0.42 }, 0.95));
    }
    // One that has none is given a sun.
    const sun = try now.world.createEntity();
    try now.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 0 });
    const sky = try now.world.createEntity();
    try now.world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0.0011, 0.0017, 0.0034, 1 }, .horizon_color = .{ 0.0028, 0.0034, 0.004, 1 }, .ground_color = .{ 0.0008, 0.0008, 0.0007, 1 }, .bounced_light = quality });
}

/// Who goes along that street, so many metres a second, sees this after so many sixtieths of one.
fn goes(speed: f32, steps: f32) world_renderer.EntityCamera {
    const far = 4 - speed * steps / 60;
    var camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 1.65, far), math.vec3(0, 1.5, far - 64));
    camera.fov_y = math.toRadians(50.0);
    return camera;
}

test "light_far: few posts flash for a picture while somebody runs past lit garages at night" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // The side of a post is a new texel now and then, with nobody beside it. One or two of its eight rays found the lamp or a
    // lit wall, and it was as bright as the garage. And they began up to half a texel beside the post.
    // A garage behind a gap a pixel wide is there for one picture as well, and that light belongs there: only what one doesn't see
    // who stands there counts.
    var good = true;
    for ([_]Quality{ .low, .medium }, [_]usize{ 30, 8 }) |quality, most| {
        const size = [2]u32{ 1920, 1080 };
        const both = try Both.init(atNight, quality, size, goes(8, 0));
        defer both.deinit();
        var pictures: [3][]const u8 = undefined;
        for (&pictures) |*picture| picture.* = try allocator.dupe(u8, "");
        defer for (pictures) |picture| allocator.free(picture);
        var count: [2]usize = @splat(0);
        for (1..32) |number| {
            both.moves.from = goes(8, @floatFromInt(number));
            try both.moves.frames(1);
            const picture = try both.moves.shown();
            allocator.free(pictures[0]);
            pictures = .{ pictures[1], pictures[2], picture };
            if (number < 3) continue;
            // It goes along as well, a step at a time, so that a third of a second is enough for it.
            both.stands.from = goes(8, @floatFromInt(number - 1));
            try both.stands.frames(20);
            const settled = try both.stands.shown();
            defer allocator.free(settled);
            const places = try flashes(&pictures, settled, size[0]);
            for (&count, places) |*all, more| all.* += more;
            if (places[1] > 0) lab.say("posts {t}: {d} of {d} places that flash in picture {d} are wrong\n", .{ quality, places[1], places[0], number - 1 });
        }
        const said = "light_far: at {t} {d} places flash in thirty pictures, {d} of them wrong, and {d} may\n";
        const told = .{ quality, count[0], count[1], most };
        lab.say(said, told);
        if (count[1] <= most) continue;
        std.debug.print(said, told);
        good = false;
    }
    try testing.expect(good);
}

/// How far the squares of eight pixels of a part of a picture are from a light that changes evenly over it: root mean square and
/// the lightest.
fn cloudy(picture: []const u8, width: usize, from: [2]usize, comptime wide: usize, comptime high: usize) [2]f64 {
    var means: [wide * high]f64 = undefined;
    var mean: f64 = 0;
    for (&means, 0..) |*square, number| {
        square.* = 0;
        for (0..64) |pixel| square.* += Both.grey(picture, (from[1] + number / wide * 8 + pixel / 8) * width + from[0] + number % wide * 8 + pixel % 8) / 64;
        mean += square.* / means.len;
    }
    var across = [2]f64{ 0, 0 };
    var lengths = [2]f64{ 0, 0 };
    for (means, 0..) |square, number| for (&across, &lengths, fromMiddle(wide, high, number)) |*rises, *length, by| {
        rises.* += by * (square - mean);
        length.* += by * by;
    };
    var apart: f64 = 0;
    var lightest: f64 = 0;
    for (means, 0..) |square, number| {
        const by = fromMiddle(wide, high, number);
        const over = square - mean - across[0] / lengths[0] * by[0] - across[1] / lengths[1] * by[1];
        apart += over * over / means.len;
        lightest = @max(lightest, over);
    }
    return .{ @sqrt(apart), lightest };
}

fn fromMiddle(wide: usize, high: usize, number: usize) [2]f64 {
    return .{ @as(f64, @floatFromInt(2 * (number % wide) + 1)) / 2 - @as(f64, @floatFromInt(wide)) / 2, @as(f64, @floatFromInt(2 * (number / wide) + 1)) / 2 - @as(f64, @floatFromInt(high)) / 2 };
}

test "light_far: a wall across the street from a lit garage has no clouds" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // One ray in a hundred goes over into the garage, and the wall had light spots and dark ones, each picture's own, however
    // long one stood there. Seen aslant, next to none of the texels beside one counted for it.
    var good = true;
    for ([_]Quality{ .low, .medium }) |quality| {
        const size = [2]u32{ 1920, 1080 };
        const now = try Both.view(atNight, quality, size, goes(1.4, 0));
        defer now.deinit();
        for (1..31) |number| {
            now.from = goes(1.4, @floatFromInt(number));
            try now.frames(1);
        }
        // Between two posts, the front of the house on the left. Walking, after a second there, and after five.
        for ([_]u32{ 0, 60, 240 }, [_]f64{ 2.5, 1.5, 1.5 }, [_]f64{ 10, 6, 6 }) |pictures, most, lightest| {
            if (pictures > 0) try now.frames(pictures);
            const picture = try now.shown();
            defer allocator.free(picture);
            const is = cloudy(picture, size[0], .{ 604, 390 }, 5, 26);
            const said = "wall {t}, {d} more pictures: {d:.2} apart, and the lightest square {d:.1} over; {d:.1} and {d:.1} may\n";
            const told = .{ quality, pictures, is[0], is[1], most, lightest };
            lab.say(said, told);
            if (is[0] <= most and is[1] <= lightest) continue;
            std.debug.print(said, told);
            good = false;
        }
    }
    try testing.expect(good);
}

/// How much lighter and how much darker than another picture the squares of eight pixels of one are at most, in so many rows of it.
fn squaresApart(picture: []const u8, other: []const u8, width: usize, rows: [2]usize) [2]f64 {
    var most: [2]f64 = @splat(0);
    for (0..(rows[1] - rows[0]) / 8) |down| for (0..width / 8) |along| {
        var off: f64 = 0;
        for (0..64) |pixel| {
            const at = (rows[0] + down * 8 + pixel / 8) * width + along * 8 + pixel % 8;
            off += (Both.grey(picture, at) - Both.grey(other, at)) / 64;
        }
        most = .{ @max(most[0], off), @max(most[1], -off) };
    };
    return most;
}

test "light_far: a lit garage has no dark corners, and the lawn behind its wall none of its light" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // From there on the nearest probes stand a metre and a half or two apart: they don't know one side of its wall from the other, and
    // none stands in its corners. At `high`, fifteen metres away, the lawn was up to 116 of 255 too light and a corner 93 too dark.
    const size = [2]u32{ 240, 160 };
    var good = true;
    for ([_]f32{ 10, 15 }, [_][]const Quality{ &.{ .low, .medium }, &.{.high} }) |away, qualities| {
        var from: world_renderer.EntityCamera = .lookingAt(math.vec3(-3.6, 1.65, away), math.vec3(-3.6, 1.1, 0));
        from.fov_y = 2 * std.math.atan(@as(f32, 1.7) / away);
        const right = try followed(besideIt, size, from, 1024);
        defer allocator.free(right);
        for (qualities) |quality| {
            const now = try Both.view(besideIt, quality, size, from);
            defer now.deinit();
            try now.frames(300);
            const picture = try now.shown();
            defer allocator.free(picture);
            // The lawn before it has light that few rays bring, and the traced picture has grain there.
            const apart = squaresApart(picture, right, size[0], .{ 4, 132 });
            try lab.showPictures("corners", size[0], size[1], &.{ picture, right });
            const said = "corners {t}, {d} metres away: eight by eight pixels are {d:.1} of 255 too light at most, and {d:.1} too dark\n";
            const told = .{ quality, away, apart[0], apart[1] };
            lab.say(said, told);
            if (apart[0] < 26 and apart[1] < 15) continue;
            std.debug.print(said, told);
            good = false;
        }
    }
    try testing.expect(good);
}

test "light_far: after a fast turn the lawn before a lit garage is even within half a second" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // All it shows is new then, and one ray in twenty finds the garage's light: the lawn is mottled until enough are known. For a sixth of a
    // second while one turns that is hardly seen, but it must be gone when the eye has come to rest.
    const size = [2]u32{ 1920, 1080 };
    const looks = [_]usize{ 1, 10, 25 };
    const allowed = [looks.len]f64{ 58, 27, 10 };
    const turned = struct {
        fn turned(degrees: f32) world_renderer.EntityCamera {
            const way = math.toRadians(degrees);
            var from: world_renderer.EntityCamera = .lookingAt(math.vec3(-3.6, 1.65, 15), math.vec3(-3.6 + 400 * @sin(way), 1.65, 15 - 400 * @cos(way)));
            from.fov_y = math.toRadians(50.0);
            return from;
        }
    }.turned;
    const now = try Both.view(besideIt, .high, size, turned(60));
    defer now.deinit();
    try now.frames(300);
    for (1..12) |step| {
        now.from = turned(60 - 5 * @as(f32, @floatFromInt(step)));
        try now.frames(1);
    }
    now.from = turned(0);
    var shows: [looks.len][]u8 = undefined;
    var drawn: usize = 0;
    defer for (shows[0..drawn]) |picture| allocator.free(picture);
    for (looks, 0..) |picture, number| {
        try now.frames(picture - if (number == 0) 0 else looks[number - 1]);
        shows[number] = try now.shown();
        drawn = number + 1;
    }
    try now.frames(300);
    const settled = try now.shown();
    defer allocator.free(settled);
    var most: [looks.len]f64 = undefined;
    for (shows, &most) |picture, *off| off.* = squaresApart(picture, settled, size[0], .{ 0, size[1] })[0];
    try lab.showPictures("turned", size[0], size[1], &.{ shows[0], shows[2], settled });
    const said = "turned: eight by eight pixels are {d:.1}, {d:.1} and {d:.1} of 255 too light in pictures 1, 10 and 25\n";
    const told = .{ most[0], most[1], most[2] };
    lab.say(said, told);
    for (most, allowed) |off, limit| if (off > limit) {
        std.debug.print(said, told);
        return error.TestUnexpectedResult;
    };
}

/// How far the squares of eight pixels of a part of a picture are from the mean of those around them, root mean square: a wall whose
/// light changes evenly has next to none of it, however dark one end is.
fn stains(picture: []const u8, width: usize, from: [2]usize, comptime wide: usize, comptime high: usize) f64 {
    var means: [high][wide]f64 = @splat(@splat(0));
    for (&means, 0..) |*row, down| for (row, 0..) |*square, along| for (0..64) |pixel| {
        square.* += Both.grey(picture, (from[1] + down * 8 + pixel / 8) * width + from[0] + along * 8 + pixel % 8) / 64;
    };
    var sum: f64 = 0;
    for (0..high) |down| for (0..wide) |along| {
        // As many on one side as on the other.
        const rows: usize = @min(down, high - 1 - down, 3);
        const columns: usize = @min(along, wide - 1 - along, 3);
        var around: f64 = 0;
        for (down - rows..down + rows + 1) |row| for (means[row][along - columns .. along + columns + 1]) |mean| {
            around += mean / @as(f64, @floatFromInt((2 * rows + 1) * (2 * columns + 1)));
        };
        sum += (means[down][along] - around) * (means[down][along] - around);
    };
    return @sqrt(sum / (wide * high));
}

/// The same place as rays alone show it.
fn followed(scene: *const fn (*Live, Quality) anyerror!void, size: [2]u32, from: world_renderer.EntityCamera, samples: u32) ![]u8 {
    const now = try Live.init();
    defer now.deinit();
    try scene(now, .off);
    now.renderer.path_traced = .{ .samples = samples, .jitter = false };
    const device = try headless.sharedDevice();
    return headless.renderToPixels(allocator, &now.renderer, device.instance, &now.world, from.camera(), size[0], size[1], 0, null);
}

/// A street by day with houses, some with an awning on posts before their front and some with a ground floor that stands back behind
/// pillars. The sun is on the left ones.
fn awnings(now: *Live, quality: Quality) !void {
    const white = live_tests.painted(.{ 0.82, 0.8, 0.76 }, 0.95);
    const grey = live_tests.painted(.{ 0.5, 0.48, 0.45 }, 0.95);
    const sand = live_tests.painted(.{ 0.78, 0.7, 0.55 }, 0.95);
    const wood = live_tests.painted(.{ 0.4, 0.28, 0.18 }, 0.95);
    _ = try now.build(.{ -300, -0.4, -300 }, .{ 300, -0.02, 220 }, live_tests.painted(.{ 0.3, 0.42, 0.2 }, 0.95));
    _ = try now.build(.{ -4, -0.1, -200 }, .{ 4, 0, 20 }, live_tests.painted(.{ 0.2, 0.2, 0.21 }, 0.95));
    _ = try now.build(.{ 3.6, 0, -22 }, .{ 16.4, 10.6, -8 }, white);
    _ = try now.build(.{ -16, 0, -48 }, .{ -4, 7.8, -34 }, grey);
    _ = try now.build(.{ -15.7, 3.2, -22 }, .{ -4.3, 10.6, -8 }, sand);
    _ = try now.build(.{ -15.7, 0, -22 }, .{ -7.7, 3.2, -8 }, sand);
    _ = try now.build(.{ 4.3, 3.2, -48 }, .{ 15.7, 7.8, -34 }, white);
    _ = try now.build(.{ 7.7, 0, -48 }, .{ 15.7, 3.2, -34 }, white);
    for ([_][3]f32{ .{ 2.4, 1.3, -15 }, .{ -2.8, -1.7, -41 } }) |at| {
        _ = try now.build(.{ at[0] - 1.2, 2.6, at[2] - 6 }, .{ at[0] + 1.2, 2.75, at[2] + 6 }, wood);
        for (0..4) |post| {
            const along = at[2] - 5.9 + 3.93 * @as(f32, @floatFromInt(post));
            _ = try now.build(.{ at[1] - 0.1, 0, along - 0.1 }, .{ at[1] + 0.1, 2.6, along + 0.1 }, wood);
        }
    }
    for ([_][2]f32{ .{ -4.5, -15 }, .{ 4.6, -41 } }, [_]components.MaterialComponent{ sand, white }) |at, material| for (0..5) |pillar| {
        const along = at[1] - 6.75 + 3.375 * @as(f32, @floatFromInt(pillar));
        _ = try now.build(.{ at[0] - 0.25, 0, along - 0.25 }, .{ at[0] + 0.25, 3.2, along + 0.25 }, material);
    };
    const sun = try now.world.createEntity();
    var high = Transform.ident;
    high.rotation = .{ -0.246, 0.547, 0.172, 0.781 };
    try now.world.setComponent(sun, Transform, high);
    try now.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .color = .{ 1, 0.92, 0.78, 1 }, .intensity = 4, .shadow_distance = 250 });
    const sky = try now.world.createEntity();
    try now.world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0.1925, 0.2975, 0.595, 1 }, .horizon_color = .{ 0.525, 0.595, 0.7, 1 }, .ground_color = .{ 0.1575, 0.147, 0.126, 1 }, .bounced_light = quality });
}

test "light_far: the wall under an awning is as even by day as its light is" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Two seconds of rays aren't enough for it: it was stained, and as much so for as long as one stood there. At `high` the probes
    // two metres apart had it, and its foot was lighter than its middle.
    const size = [2]u32{ 1920, 1080 };
    var from: world_renderer.EntityCamera = .lookingAt(math.vec3(0, 1.7, 6), math.vec3(0, 4, -120));
    from.fov_y = math.toRadians(60.0);
    // Its part between the second post and the third, and that alone, looked at from the same place.
    const part = [2]usize{ 1092, 520 };
    const focal = 540 / @tan(from.fov_y / 2);
    var near: world_renderer.EntityCamera = .lookingAt(math.vec3(0, 1.7, 6), math.vec3(176, 1.7 - 28 + focal * 2.3 / 126.0, 6 - focal));
    near.fov_y = 2 * std.math.atan(48 / focal);
    const right = try followed(awnings, .{ 96, 96 }, near, 2048);
    defer allocator.free(right);
    const even = stains(right, 96, .{ 4, 0 }, 11, 12);
    var good = true;
    for ([_]Quality{ .medium, .high }) |quality| {
        const now = try Both.view(awnings, quality, size, from);
        defer now.deinit();
        try now.frames(400);
        const picture = try now.shown();
        defer allocator.free(picture);
        const is = stains(picture, size[0], part, 11, 12);
        try lab.showPictures("awning", size[0], size[1], &.{picture});
        const said = "awning {t}: the squares of eight pixels of that wall are {d:.2} of 255 off those around them, and {d:.2} is right\n";
        const told = .{ quality, is, even };
        lab.say(said, told);
        if (is < even + 0.6) continue;
        std.debug.print(said, told);
        good = false;
    }
    try testing.expect(good);
}

test "light_far: a lamp that grows dim, or a sun behind a cloud, leaves no light of before" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Where nothing changes what was found lasts for eight seconds. Less than a leap, nobody told the picture of it, and the wall
    // had its old light for as long.
    var good = true;
    for ([_]Quality{ .low, .medium }, [_]bool{ false, true }) |quality, day| {
        const now = try Live.init();
        defer now.deinit();
        const lamp = try openGarage(now, quality, day);
        const away: f32 = 45;
        stands(now, away);
        try now.rest();
        try now.frames(600);
        const before = try wall(now, away);
        var all = now.world.entityIterator();
        const light = lamp orelse while (all.next()) |one| {
            if (now.world.getComponent(one, components.LightComponent) != null) break one;
        } else unreachable;
        const strength = now.world.getComponent(light, components.LightComponent).?.intensity;
        // A third of it goes within two seconds.
        for (1..121) |step| {
            now.world.getComponentMut(light, components.LightComponent).?.intensity = strength * (1 - @as(f32, @floatFromInt(step)) / 360);
            try now.frames(1);
        }
        const at_once = try wall(now, away);
        try now.frames(90);
        const soon = try wall(now, away);
        try now.frames(700);
        const after = try wall(now, away);
        const said = "dims {t}, {s}: {d:.1} before, {d:.1} as it stops, {d:.1} a second and a half later, and {d:.1} in the end\n";
        const told = .{ quality, if (day) "the sun" else "the lamp", before, at_once, soon, after };
        lab.say(said, told);
        if (before - after > 8 and @abs(at_once - after) < 0.45 * (before - after) and @abs(soon - after) < 0.15 * (before - after)) continue;
        std.debug.print(said, told);
        good = false;
    }
    try testing.expect(good);
}

test "light_far: the lawn before a garage has its light soon after the door opened, and none soon after it shut" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Few rays a picture find it, and what is known of a place where nothing changed for long would hold it up for seconds. As large as a
    // window is: in a small picture there are rays for all in each.
    const size = [2]u32{ 1920, 1080 };
    var from: world_renderer.EntityCamera = .lookingAt(math.vec3(-3.6, 1.65, 15), math.vec3(-3.6, 1.65, -385));
    from.fov_y = math.toRadians(50.0);
    var good = true;
    for ([_]Quality{ .medium, .high }) |quality| {
        const now = try Both.view(besideIt, quality, size, from);
        defer now.deinit();
        const leaf = try now.build(.{ -5.3, 0, 0.02 }, .{ -1.9, 2.4, 0.1 }, live_tests.painted(.{ 0.82, 0.8, 0.76 }, 0.95));
        const shut = now.world.getComponent(leaf, Transform).?.position;
        try now.rest();
        try now.frames(600);
        var before = try lawnBefore(now, size);
        for ([_]bool{ true, false }) |opens| {
            // To the side, in half a second.
            for (1..31) |step| {
                const way = @as(f32, @floatFromInt(if (opens) step else 30 - step)) / 30;
                now.world.getComponentMut(leaf, Transform).?.position = shut + math.vec3(-3.5 * way, 0, 0);
                try now.frames(1);
            }
            try now.frames(40);
            const soon = try lawnBefore(now, size);
            try now.frames(700);
            const after = try lawnBefore(now, size);
            const said = "door {t}, {s}: the lawn before it was {d:.1} of 255 light, {d:.1} after 40 pictures, and {d:.1} in the end\n";
            const told = .{ quality, if (opens) "opens" else "shuts", before, soon, after };
            lab.say(said, told);
            const fits = @abs(after - before) > 20 and @abs(after - soon) < 0.35 * @abs(after - before);
            before = after;
            if (fits) continue;
            std.debug.print(said, told);
            good = false;
        }
    }
    try testing.expect(good);
}

/// How light the ground right before that garage is, of 255.
fn lawnBefore(now: *Live, size: [2]u32) !f64 {
    const picture = try now.shown();
    defer allocator.free(picture);
    var sum: f64 = 0;
    for (674..698) |row| for (860..1060) |column| {
        sum += Both.grey(picture, row * size[0] + column) / (24 * 200);
    };
    return sum;
}

/// Five garages with a lamp a centimetre under each ceiling.
fn lampsUnderCeilings(now: *Live, quality: Quality) !void {
    try garagesWith(now, quality, .{ 0.3, 0.3 }, .{ 0.3, 0.3 });
}

/// Those with a tube ten centimetres wide in place of the lamp, one across its garage and the next along it.
fn tubesUnderCeilings(now: *Live, quality: Quality) !void {
    try garagesWith(now, quality, .{ 0.6, 0.05 }, .{ 0.05, 0.6 });
}

/// `even` and `odd` are half as wide and as deep as the lamps of every other garage.
fn garagesWith(now: *Live, quality: Quality, even: [2]f32, odd: [2]f32) !void {
    const plaster = live_tests.painted(.{ 0.82, 0.8, 0.76 }, 0.95);
    var panel = live_tests.painted(.{ 0.8, 0.8, 0.8 }, 0.9);
    panel.emissive = .{ 1, 0.93, 0.82, 1 };
    panel.emissive_strength = 9;
    _ = try now.build(.{ -150, -0.3, -150 }, .{ 150, 0, 150 }, live_tests.painted(.{ 0.3, 0.42, 0.2 }, 0.95));
    for (0..5) |number| {
        const x = 5 * @as(f32, @floatFromInt(number)) - 10;
        _ = try now.build(.{ x - 1.8, 0, -6.2 }, .{ x - 1.6, 2.4, 0 }, plaster);
        _ = try now.build(.{ x + 1.6, 0, -6.2 }, .{ x + 1.8, 2.4, 0 }, plaster);
        _ = try now.build(.{ x - 1.6, 0, -6.2 }, .{ x + 1.6, 2.4, -6 }, plaster);
        _ = try now.build(.{ x - 1.8, 2.4, -6.2 }, .{ x + 1.8, 2.6, 0 }, plaster);
        const half = if (number % 2 == 0) even else odd;
        _ = try now.build(.{ x - half[0], 2.35, -3 - half[1] }, .{ x + half[0], 2.39, -3 + half[1] }, panel);
    }
    // One that has none is given a sun.
    const sun = try now.world.createEntity();
    try now.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 0 });
    const sky = try now.world.createEntity();
    try now.world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0.0022, 0.0034, 0.0068, 1 }, .horizon_color = .{ 0.006, 0.0068, 0.008, 1 }, .ground_color = .{ 0.0018, 0.0017, 0.0014, 1 }, .bounced_light = quality });
}

test "light_far: no light comes and goes in garages with a lamp right under the ceiling" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Now and then a ray finds the lit ceiling in the gap over the lamp, and what it finds there is hundreds of times what the
    // others do. For a strip of ceiling three pixels high it was as much as all of them, and it was lighter for two seconds.
    var good = true;
    for ([_]Quality{ .low, .medium }) |quality| {
        const width = 1280;
        var from = world_renderer.EntityCamera.lookingAt(math.vec3(0, 1.65, 39), math.vec3(0, 1.65, -400));
        from.fov_y = math.toRadians(20.0);
        const now = try Both.view(lampsUnderCeilings, quality, .{ width, 720 }, from);
        defer now.deinit();
        var before = try now.shown();
        defer allocator.free(before);
        var most: f64 = 0;
        for (0..240) |_| {
            try now.frames(1);
            const picture = try now.shown();
            // Around the garages, in squares of eight by eight.
            for (36..58) |row| for (0..160) |column| {
                var step: f64 = 0;
                for (0..64) |pixel| {
                    const at = (row * 8 + pixel / 8) * width + column * 8 + pixel % 8;
                    step += (Both.grey(picture, at) - Both.grey(before, at)) / 64;
                }
                most = @max(most, @abs(step));
            };
            allocator.free(before);
            before = picture;
        }
        const said = "lamps under ceilings {t}: a square goes {d:.1} of 255 at most from one picture to the next\n";
        const told = .{ quality, most };
        lab.say(said, told);
        if (most <= 10) continue;
        std.debug.print(said, told);
        good = false;
    }
    try testing.expect(good);
}

test "light_far: the ceiling around a slim lamp isn't white after a turn" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // A centimetre over a tube the ceiling has a hundred times the light it has beside it. The rays of a place there begin in the tube and are
    // left out, but beside a twig or a bar they begin closer, and with those the tube was half as long again.
    const size = [2]u32{ 1280, 720 };
    const eye = [3]f32{ 0, 1, 20 };
    const high = @tan(math.toRadians(16.0));
    var good = true;
    for ([_]Quality{ .low, .medium }) |quality| {
        const away = world_renderer.EntityCamera.lookingAt(math.vec3(eye[0], eye[1], eye[2]), math.vec3(400, eye[1], eye[2]));
        const now = try Both.view(tubesUnderCeilings, quality, size, away);
        defer now.deinit();
        now.from = .lookingAt(math.vec3(eye[0], eye[1], eye[2]), math.vec3(eye[0], eye[1], -400));
        now.from.fov_y = math.toRadians(32.0);
        try now.frames(30);
        const picture = try now.shown();
        defer allocator.free(picture);
        // What is bright and farther than three pixels from the lamps.
        var white: usize = 0;
        for (0..size[1]) |y| for (0..size[0]) |x| {
            if (Both.grey(picture, y * size[0] + x) < 160) continue;
            const is_lamp = for (0..5) |number| {
                const middle = 5 * @as(f32, @floatFromInt(number)) - 10;
                const half: [2]f32 = if (number % 2 == 0) .{ 0.6, 0.05 } else .{ 0.05, 0.6 };
                var least: [2]f32 = @splat(1e9);
                var most: [2]f32 = @splat(-1e9);
                for (0..8) |corner| {
                    const ahead = eye[2] + 3 + if (corner & 1 == 0) half[1] else -half[1];
                    const at = [2]f32{
                        (0.5 + (middle + (if (corner & 2 == 0) half[0] else -half[0]) - eye[0]) / ahead / (2 * high) * 720 / 1280) * 1280,
                        (0.5 - ((if (corner & 4 == 0) @as(f32, 2.35) else 2.39) - eye[1]) / ahead / (2 * high)) * 720,
                    };
                    for (0..2) |axis| {
                        least[axis] = @min(least[axis], at[axis]);
                        most[axis] = @max(most[axis], at[axis]);
                    }
                }
                const pixel = [2]f32{ @as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5 };
                if (pixel[0] > least[0] - 3 and pixel[0] < most[0] + 3 and pixel[1] > least[1] - 3 and pixel[1] < most[1] + 3) break true;
            } else false;
            white += @intFromBool(!is_lamp);
        };
        try lab.showPictures("tubes", size[0], size[1], &.{picture});
        const said = "tubes under ceilings {t}: {d} pixels beside them are white\n";
        const told = .{ quality, white };
        lab.say(said, told);
        if (white <= 10) continue;
        std.debug.print(said, told);
        good = false;
    }
    try testing.expect(good);
}

/// A passage two metres wide and twenty long with neither a window nor a door, by day. Its walls and its ceiling are twenty centimetres thick.
fn shutPassage(now: *Live, quality: Quality) !void {
    const plaster = live_tests.painted(.{ 0.72, 0.7, 0.66 }, 0.95);
    _ = try now.build(.{ -40, -0.4, -50 }, .{ 40, -0.2, 30 }, live_tests.painted(.{ 0.35, 0.45, 0.25 }, 0.95));
    _ = try now.build(.{ -0.05, -0.2, -20.2 }, .{ 2.35, 0, 0.2 }, live_tests.painted(.{ 0.5, 0.42, 0.33 }, 0.95));
    _ = try now.build(.{ -0.05, 2.6, -20.2 }, .{ 2.35, 2.8, 0.2 }, plaster);
    _ = try now.build(.{ -0.05, 0, -20 }, .{ 0.15, 2.6, 0 }, plaster);
    _ = try now.build(.{ 2.15, 0, -20 }, .{ 2.35, 2.6, 0 }, plaster);
    _ = try now.build(.{ -0.05, 0, -20.2 }, .{ 2.35, 2.6, -20 }, plaster);
    _ = try now.build(.{ -0.05, 0, 0 }, .{ 2.35, 2.6, 0.2 }, plaster);
    const sun = try now.world.createEntity();
    try now.world.setComponent(sun, Transform, .{ .position = .{ 0, 20, 0, 1 }, .rotation = .{ -0.2126, -0.6744, -0.2126, 0.6744 } });
    try now.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 4 });
    const sky = try now.world.createEntity();
    try now.world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0.3, 0.5, 0.85, 1 }, .horizon_color = .{ 0.75, 0.85, 0.95, 1 }, .ground_color = .{ 0.3, 0.28, 0.24, 1 }, .bounced_light = quality });
}

test "light_far: the end of a shut passage stays dark while somebody walks towards it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Beside somebody who goes between who looks and the end of the passage no metre of that wall was in sight. So it was taken for something
    // small, and probes outdoors that look past the edge of a thin wall were believed to see the corner: it was white for a moment.
    const size = [2]u32{ 640, 360 };
    const from = struct {
        fn from(number: usize) world_renderer.EntityCamera {
            const z = -6 - 0.05 * @as(f32, @floatFromInt(number));
            var camera: world_renderer.EntityCamera = .lookingAt(math.vec3(1.15, 1.6, z), math.vec3(1.15, 1.35, z - 5));
            camera.fov_y = math.toRadians(62.0);
            return camera;
        }
    }.from;
    var good = true;
    for ([_]Quality{ .low, .medium }) |quality| {
        const now = try Both.view(shutPassage, quality, size, from(0));
        defer now.deinit();
        // Somebody goes three metres ahead of who looks.
        const who = try now.build(.{ 0.78, 0, -9.15 }, .{ 1.22, 1.72, -8.85 }, live_tests.painted(.{ 0.6, 0.6, 0.62 }, 0.95));
        try now.rest();
        var most: f64 = 0;
        var worst: usize = 0;
        for (1..61) |number| {
            now.from = from(number);
            now.world.getComponentMut(who, Transform).?.position = math.vec3(1, 0.86, -9 - 0.05 * @as(f32, @floatFromInt(number)));
            try now.frames(1);
            const picture = try now.shown();
            defer allocator.free(picture);
            for (0..size[1] / 8) |down| for (0..size[0] / 8) |along| {
                var bright: f64 = 0;
                for (0..64) |pixel| bright += Both.grey(picture, (down * 8 + pixel / 8) * size[0] + along * 8 + pixel % 8) / 64;
                if (bright <= most) continue;
                most = bright;
                worst = number;
            };
            if (worst == number) try lab.showPictures("passage", size[0], size[1], &.{picture});
        }
        const said = "passage {t}: a square is {d:.1} of 255 light at most, in picture {d}\n";
        const told = .{ quality, most, worst };
        lab.say(said, told);
        if (most <= 9) continue;
        std.debug.print(said, told);
        good = false;
    }
    try testing.expect(good);
}

/// A hall by day with thin walls and two windows on its left. Somebody stands near who looks, and a cupboard farther off, so little is in sight of
/// the far window's side.
fn windowedHall(now: *Live, quality: Quality) !void {
    const plaster = live_tests.painted(.{ 0.378, 0.326, 0.368 }, 0.95);
    const grey = live_tests.painted(.{ 0.5, 0.5, 0.52 }, 0.95);
    _ = try now.build(.{ -50, -0.5, -60 }, .{ 50, -0.2, 40 }, live_tests.painted(.{ 0.35, 0.45, 0.25 }, 0.95));
    _ = try now.build(.{ -0.3, -0.2, -10.3 }, .{ 4.4, 0, 0.3 }, plaster);
    _ = try now.build(.{ -0.3, 2.8, -10.3 }, .{ 4.4, 3.1, 0.3 }, plaster);
    _ = try now.build(.{ -0.3, 0, 0 }, .{ 4.4, 2.8, 0.3 }, plaster);
    _ = try now.build(.{ -0.3, 0, -10.3 }, .{ 4.4, 2.8, -10 }, plaster);
    _ = try now.build(.{ -0.3, 0, -6.16 }, .{ 0, 2.8, 0 }, plaster);
    _ = try now.build(.{ -0.3, 0, -6.82 }, .{ 0, 0.9, -6.16 }, plaster);
    _ = try now.build(.{ -0.3, 2.48, -6.82 }, .{ 0, 2.8, -6.16 }, plaster);
    _ = try now.build(.{ -0.3, 0, -8.2 }, .{ 0, 2.8, -6.82 }, plaster);
    _ = try now.build(.{ -0.3, 0, -9.23 }, .{ 0, 0.9, -8.2 }, plaster);
    _ = try now.build(.{ -0.3, 2.67, -9.23 }, .{ 0, 2.8, -8.2 }, plaster);
    _ = try now.build(.{ -0.3, 0, -10 }, .{ 0, 2.8, -9.23 }, plaster);
    // On the right is a wide opening.
    _ = try now.build(.{ 4.1, 0, -4.4 }, .{ 4.4, 2.8, 0 }, plaster);
    _ = try now.build(.{ 4.1, 2.4, -6.2 }, .{ 4.4, 2.8, -4.4 }, plaster);
    _ = try now.build(.{ 4.1, 0, -10 }, .{ 4.4, 2.8, -6.2 }, plaster);
    _ = try now.build(.{ 0.56, 0, -7.43 }, .{ 1.29, 2.04, -6.44 }, grey);
    _ = try now.build(.{ 1.13, 0, -2.6 }, .{ 1.57, 1.72, -2.3 }, grey);
    const sun = try now.world.createEntity();
    try now.world.setComponent(sun, Transform, .{ .position = .{ 0, 20, 0, 1 }, .rotation = .{ 0.0741, 0.8952, 0.4084, -0.1624 } });
    try now.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 4 });
    const sky = try now.world.createEntity();
    try now.world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0.3, 0.5, 0.85, 1 }, .horizon_color = .{ 0.75, 0.85, 0.95, 1 }, .bounced_light = quality });
}

test "light_far: the side of a window far down a hall has the light of the day" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Half a metre on from it, all there is to see is what stands before it. Taken for a wall that something hides, it lost the light
    // of the probes outdoors, which do see it: it was a third as light as rays alone show it.
    const size = [2]u32{ 480, 270 };
    var from: world_renderer.EntityCamera = .lookingAt(math.vec3(1.855, 1.6, -0.517), math.vec3(1.983, 1.6305, -5.5155));
    from.fov_y = math.toRadians(62.0);
    var good = true;
    for ([_]Quality{ .low, .medium }) |quality| {
        const now = try Both.view(windowedHall, quality, size, from);
        defer now.deinit();
        const picture = try now.shown();
        defer allocator.free(picture);
        try lab.showPictures("window's side", size[0], size[1], &.{picture});
        var light: f64 = 0;
        for (108..120) |down| for (180..184) |along| {
            light += Both.grey(picture, down * size[0] + along) / (12 * 4);
        };
        const said = "window's side {t}: {d:.1} of 255\n";
        lab.say(said, .{ quality, light });
        // As rays alone show it, it is 95.
        if (light > @as(f64, if (quality == .low) 52 else 78)) continue;
        std.debug.print(said, .{ quality, light });
        good = false;
    }
    try testing.expect(good);
}

test "light_far: the light of a garage isn't on the end of the next house" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Where the probes stood two metres apart, one in the street saw into the garage past its corner. The end of the next house
    // doesn't, and had that light too, until one was near.
    var good = true;
    for ([_]Quality{ .low, .high }) |quality| {
        const size = [2]u32{ 1920, 1080 };
        // Seven metres farther down that street.
        const starts: f32 = 7.0 * 60.0 / 8.0;
        const now = try Both.view(atNight, quality, size, goes(8, starts));
        defer now.deinit();
        for (1..84) |number| {
            now.from = goes(8, starts + @as(f32, @floatFromInt(number)));
            try now.frames(1);
        }
        const running = try now.shown();
        defer allocator.free(running);
        try now.frames(300);
        const settled = try now.shown();
        defer allocator.free(settled);
        var lighter: usize = 0;
        for (0..14) |row| for (0..10) |column| {
            var over: f64 = 0;
            for (0..256) |pixel| {
                const at = (420 + row * 16 + pixel / 16) * size[0] + 1568 + column * 16 + pixel % 16;
                over += (Both.grey(running, at) - Both.grey(settled, at)) / 256;
            }
            lighter += @intFromBool(over > 10);
        };
        const said = "the next house {t}: {d} of 140 squares are lighter by more than 10 of 255 while one runs\n";
        lab.say(said, .{ quality, lighter });
        if (lighter == 0) continue;
        std.debug.print(said, .{ quality, lighter });
        good = false;
    }
    try testing.expect(good);
}

test "light_far: what a post has just uncovered of a wall at night is no dark patch" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // One ray in a hundred gets over into the lit garage that such a wall has its light from. What had just come out from behind
    // a post had few rays, all too dark alike, and they were believed over the probes, which had it right.
    var good = true;
    for ([_]Quality{ .low, .medium }) |quality| {
        const size = [2]u32{ 1920, 1080 };
        const starts: f32 = 7.0 * 60.0 / 8.0;
        const now = try Both.view(atNight, quality, size, goes(8, starts));
        defer now.deinit();
        for (1..49) |number| {
            now.from = goes(8, starts + @as(f32, @floatFromInt(number)));
            try now.frames(1);
        }
        const running = try now.shown();
        defer allocator.free(running);
        try now.frames(300);
        const settled = try now.shown();
        defer allocator.free(settled);
        var darker: usize = 0;
        for (0..size[1] / 16) |row| for (0..size[0] / 16) |column| {
            var under: f64 = 0;
            for (0..256) |pixel| {
                const at = (row * 16 + pixel / 16) * size[0] + column * 16 + pixel % 16;
                under += (Both.grey(settled, at) - Both.grey(running, at)) / 256;
            }
            darker += @intFromBool(under > 10);
        };
        const said = "the street at night {t}: {d} of 8040 squares are darker by more than 10 of 255 while one runs, 80 may\n";
        lab.say(said, .{ quality, darker });
        if (darker <= 80) continue;
        std.debug.print(said, .{ quality, darker });
        good = false;
    }
    try testing.expect(good);
}

test "light_far: what a post uncovers of a lit garage's ceiling has no dark smudge" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // What has just come into view sends eight rays, and all eight were held back like one lucky find, though every ray finds as
    // much there: beside the post the bright ceiling was 68 of 255 too dark, for 40 pictures.
    const size = [2]u32{ 1920, 1080 };
    const starts: f32 = 168;
    const now = try Both.view(atNight, .low, size, goes(3, starts));
    defer now.deinit();
    for (1..101) |number| {
        now.from = goes(3, starts + @as(f32, @floatFromInt(number)));
        try now.frames(1);
    }
    const walking = try now.shown();
    defer allocator.free(walking);
    try now.frames(300);
    const settled = try now.shown();
    defer allocator.free(settled);
    var most: f64 = 0;
    var where = [2]usize{ 0, 0 };
    var bright: usize = 0;
    for (0..size[1] / 8) |row| for (0..size[0] / 8) |column| {
        var light: f64 = 0;
        var under: f64 = 0;
        for (0..64) |pixel| {
            const at = (row * 8 + pixel / 8) * size[0] + column * 8 + pixel % 8;
            light += Both.grey(settled, at) / 64;
            under += (Both.grey(settled, at) - Both.grey(walking, at)) / 64;
        }
        if (light < 150) continue;
        bright += 1;
        if (under <= most) continue;
        most = under;
        where = .{ column * 8, row * 8 };
    };
    // The strip of ceiling right over the lamp's edge is up to 25 darker at a walk, as it was before.
    const said = "a walk past a lit garage: of {d} bright squares one is {d:.1} of 255 darker than for who stands there, at {any}, 40 may be\n";
    lab.say(said, .{ bright, most, where });
    if (most <= 40 and bright > 2000) return;
    std.debug.print(said, .{ bright, most, where });
    return error.TestUnexpectedResult;
}

test "light_far: no twig has a dot for a picture while somebody walks" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // A twig a texel wide has nobody beside it in the probes' picture: it was shown with a part of a mean that weighed next
    // to nothing, or with what a few rays had found, and was black for a picture.
    var good = true;
    for ([_]Quality{ .low, .medium }) |quality| {
        // Against somebody who walks there twelve times as slowly.
        const both = try Both.init(tree, quality, .{ 1280, 720 }, goes(1.4, 0));
        defer both.deinit();
        var count: usize = 0;
        for (1..61) |number| {
            both.moves.from = goes(1.4, @floatFromInt(number));
            try both.moves.frames(1);
            for (1..13) |step| {
                both.stands.from = goes(1.4, @as(f32, @floatFromInt(12 * (number - 1) + step)) / 12);
                try both.stands.frames(1);
            }
            const picture = try both.moves.shown();
            defer allocator.free(picture);
            const slow = try both.stands.shown();
            defer allocator.free(slow);
            const found = dots(picture, slow, 1280);
            if (found.pixels == 0) continue;
            count += 1;
            const said = "twigs {t}: {d} pixels are off in picture {d}, at {any}\n";
            const told = .{ quality, found.pixels, number, found.first };
            lab.say(said, told);
            std.debug.print(said, told);
            try lab.showPictures(if (quality == .low) "twigs, low" else "twigs, medium", 1280, 720, &.{ picture, slow });
        }
        lab.say("twigs {t}: {d} of 60 pictures have a dot\n", .{ quality, count });
        good = good and count == 0;
    }
    try testing.expect(good);
}

/// Upright slats three centimetres wide and as far apart, on a lawn.
fn slats(now: *Live, quality: Quality) !void {
    _ = try now.build(.{ -60, -0.3, -80 }, .{ 60, 0, 40 }, live_tests.painted(.{ 0.42, 0.4, 0.34 }, 0.95));
    for (0..100) |number| {
        const across = -3 + 0.06 * @as(f32, @floatFromInt(number));
        _ = try now.build(.{ across - 0.015, 0, -0.02 }, .{ across + 0.015, 1.6, 0.02 }, live_tests.painted(.{ 0.82, 0.8, 0.76 }, 0.95));
    }
    try now.daylightFrom(quality, 200);
}

test "light_far: a fence of slats has no dark stripes, standing before it or walking" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // From twenty metres away the rays of a slat's side would begin in the next slat. Only what was new was asked for that: the
    // others went on sending them from there, and every seventh pixel of a fence like this was too dark, up to 95 of 255.
    const size = [2]u32{ 1280, 720 };
    const at = struct {
        fn at(steps: usize) world_renderer.EntityCamera {
            const x = -12 + 1.4 * @as(f32, @floatFromInt(steps)) / 60;
            var from = world_renderer.EntityCamera.lookingAt(math.vec3(x, 1.65, 16), math.vec3(x + 12, 0.8, 0));
            from.fov_y = math.toRadians(50.0);
            return from;
        }
    }.at;
    var good = true;
    for ([_]Quality{ .low, .medium }) |quality| {
        const now = try Both.view(slats, quality, size, at(0));
        defer now.deinit();
        for ([_][]const u8{ "stands", "walks" }) |does| {
            if (does[0] == 'w') for (1..41) |step| {
                now.from = at(step);
                try now.frames(1);
            } else try now.frames(30);
            const picture = try now.shown();
            defer allocator.free(picture);
            // The middle of the fence: the darkest side of a slat has 186 there.
            var dark: usize = 0;
            for (332..381) |row| for (540..716) |column| {
                dark += @intFromBool(Both.grey(picture, row * size[0] + column) < 170);
            };
            const said = "slats {t}, one {s}: {d} of 8624 pixels are too dark\n";
            const told = .{ quality, does, dark };
            lab.say(said, told);
            if (dark == 0) continue;
            std.debug.print(said, told);
            try lab.showPictures(if (quality == .low) "slats, low" else "slats, medium", size[0], size[1], &.{picture});
            good = false;
        }
    }
    try testing.expect(good);
}

/// And where one of the probes three metres apart is between the two.
fn besideIt(now: *Live, quality: Quality) !void {
    _ = try darkLawn(now, quality, -3.6);
}

test "light_far: what comes into view beside a lit garage has none of its light" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // The probes have it on the other side of the garage's wall too. Shown until enough rays were known, it was a bright stripe
    // on the barn beside it for a few pictures, after a turn and after a cut, up to 185 of 255 too light. And what one or two rays
    // found made bright flecks on the garage's own front.
    // And on the lawn on both sides of the garage it was a bright dash after a cut, for twelve pictures, up to 222 of 255 too light:
    // nothing seemed to stand near by yet, and there nobody asks.
    const from = struct {
        fn from(number: usize) world_renderer.EntityCamera {
            const turned = @max(60 - 100 * @as(f32, @floatFromInt(number)) / 60, 0) * std.math.rad_per_deg;
            var camera = world_renderer.EntityCamera.lookingAt(math.vec3(-3.6, 1.65, 39), math.vec3(400 * @sin(turned) - 3.6, 1.65, 39 - 400 * @cos(turned)));
            camera.fov_y = math.toRadians(20.0);
            return camera;
        }
    }.from;
    // As large as a window is: in a small picture there are rays for all.
    const size = [2]u32{ 1280, 720 };
    var good = true;
    for ([_]Quality{ .low, .medium }) |quality| {
        const both = try Both.init(besideIt, quality, size, from(0));
        defer both.deinit();
        for ([_]bool{ false, true }) |cut| {
            both.moves.from = from(0);
            if (cut) try both.moves.frames(200);
            // Of the barn, of the garage's front and of the lawn.
            var most: [3]f64 = @splat(0);
            for (if (cut) 36 else 1..if (cut) 41 else 40) |number| {
                both.moves.from = from(number);
                try both.moves.frames(1);
                if (!cut and (number < 24 or number % 4 != 0)) continue;
                const pictures = try both.shown(from(number));
                defer for (pictures) |picture| allocator.free(picture);
                // In squares of eight pixels, those above the lawn: almost black where one stands is the barn, and dark the garage's
                // front, which has the light of the lawn before it. And below them the lawn itself, but for what is lit.
                const before = most;
                for (0..size[1] / 8) |down| for (0..size[0] / 8) |along| {
                    var bright: [2]f64 = @splat(0);
                    for (pictures, &bright) |picture, *sum| for (0..64) |pixel| {
                        sum.* += Both.grey(picture, (down * 8 + pixel / 8) * size[0] + along * 8 + pixel % 8) / 64;
                    };
                    if (bright[1] > 24) continue;
                    const is: usize = if (down >= 53) 2 else @intFromBool(bright[1] > 12);
                    most[is] = @max(most[is], bright[0] - bright[1]);
                };
                if (!std.meta.eql(most, before)) try lab.showPictures(if (cut) "beside, cut" else "beside, turn", size[0], size[1], &pictures);
            }
            const said = "beside {t}, {s}: eight by eight pixels of the barn are {d:.1} of 255 too light at most, of the garage's front {d:.1} and of the lawn {d:.1}\n";
            const told = .{ quality, if (cut) "a cut" else "a turn", most[0], most[1], most[2] };
            lab.say(said, told);
            if (most[0] < 12 and most[1] < 25 and most[2] < 25) continue;
            std.debug.print(said, told);
            good = false;
        }
    }
    try testing.expect(good);
}

/// How much brighter a spot two pixels large is there than what lies six rows above and below it, at most. `from` its left upper corner.
fn brightestSpot(picture: []const u8, width: usize, from: [2]usize, sides: [2]usize) f64 {
    var most: f64 = 0;
    for (from[1]..from[1] + sides[1]) |row| for (from[0]..from[0] + sides[0]) |column| {
        var is: [3]f64 = @splat(0);
        for (&is, [_]usize{ row, row - 6, row + 6 }) |*grey, there| for (0..4) |pixel| {
            grey.* += Both.grey(picture, (there + pixel / 2) * width + column + pixel % 2) / 4;
        };
        most = @max(most, is[0] - @max(is[1], is[2]));
    };
    return most;
}

test "light_far: no bright dot comes and goes behind the edge of a lit garage while one walks past" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // At `medium` every other texel asks, and one between them took what the one in its cell had found. Right behind the garage that was its
    // wall: the dark lawn there is a few texels wide before the barn, and one of it showed what the probes have, the garage's own light.
    const size = [2]u32{ 1280, 720 };
    const Walk = struct {
        eye: math.Vec,
        yaw: f32,

        fn at(picture: usize) @This() {
            const time = @as(f32, @floatFromInt(picture)) / 60;
            return .{ .eye = math.vec3(-9 + 1.2 * time, 1.65, 24 - 2 * time), .yaw = math.toRadians(20 * @sin(time * std.math.pi / 2.0)) };
        }

        fn camera(self: @This()) world_renderer.EntityCamera {
            var from: world_renderer.EntityCamera = .lookingAt(self.eye, self.eye + math.vec3(400 * @sin(self.yaw), 0, -400 * @cos(self.yaw)));
            from.fov_y = math.toRadians(55.0);
            return from;
        }

        /// The column of the picture in which the garage's outer wall ends.
        fn edge(self: @This()) usize {
            const off = [2]f32{ -1.8 - self.eye[0], -self.eye[2] };
            const right = off[0] * @cos(self.yaw) + off[1] * @sin(self.yaw);
            const ahead = off[0] * @sin(self.yaw) - off[1] * @cos(self.yaw);
            return @intFromFloat(size[0] / 2 + size[1] / 2 / @tan(math.toRadians(27.5)) * right / ahead);
        }
    };
    const now = try Both.view(besideIt, .medium, size, Walk.at(49).camera());
    defer now.deinit();
    try now.frames(300);
    var most: f64 = 0;
    var count: usize = 0;
    for (50..105) |number| {
        const walk: Walk = .at(number);
        now.from = walk.camera();
        try now.frames(1);
        const picture = try now.shown();
        defer allocator.free(picture);
        const spot = brightestSpot(picture, size[0], .{ walk.edge() + 1, 390 }, .{ 24, 12 });
        count += @intFromBool(spot > 20);
        if (spot > most) try lab.showPictures("a dot", size[0], size[1], &.{picture});
        most = @max(most, spot);
    }
    const said = "a dot behind the garage's edge, medium: {d} of 55 pictures have one, the brightest by {d:.0} of 255\n";
    lab.say(said, .{ count, most });
    errdefer std.debug.print(said, .{ count, most });
    try testing.expectEqual(0, count);
}

test "light_far: after a cut the lawn before a lit garage has a soft glow and no patches" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // All probes are new then. One that met the lamp panel by chance counted that for all its rays that had missed it, and around it
    // the lawn was a bright patch with frayed edges, up to 142 of 255 too light, which faded within half a second.
    const size = [2]u32{ 1920, 1080 };
    // Somewhere else, and looking the other way.
    const away: world_renderer.EntityCamera = .lookingAt(math.vec3(60, 1.65, 80), math.vec3(200, 1.65, 300));
    var there: world_renderer.EntityCamera = .lookingAt(math.vec3(-3.6, 1.65, 15), math.vec3(-3.6, 1.65, -385));
    there.fov_y = math.toRadians(50.0);
    const looks = [_]usize{ 1, 5, 10, 20, 40 };
    const starts = 3;
    // At `low` the ends of the garage's walls have the light of the probes inside it for some pictures: more of that is allowed.
    const allowed = [_][looks.len]f64{ .{ 90, 75, 70, 62, 45 }, .{ 50, 40, 30, 20, 14 }, .{ 50, 35, 25, 20, 14 } };
    var good = true;
    for ([_]Quality{ .low, .medium, .high }, allowed) |quality, may| {
        // The square of eight by eight pixels that is most too light in each of those pictures, on average.
        var most: [looks.len]f64 = @splat(0);
        for (0..starts) |start| {
            // ⚠ Each with probes that have never been there: those of the wide grids keep what they know of the garage.
            const now = try Both.before(besideIt, quality, size, away);
            defer now.deinit();
            try now.frames(300 + start);
            now.from = there;
            var shows: [looks.len][]u8 = undefined;
            var drawn: usize = 0;
            defer for (shows[0..drawn]) |picture| allocator.free(picture);
            for (looks, 0..) |picture, number| {
                try now.frames(picture - if (number == 0) 0 else looks[number - 1]);
                shows[number] = try now.shown();
                drawn = number + 1;
            }
            try now.frames(300);
            const settled = try now.shown();
            defer allocator.free(settled);
            for (shows, looks, &most) |picture, number, *sum| {
                var worst: f64 = 0;
                for (0..size[1] / 8) |down| for (0..size[0] / 8) |along| {
                    var off: f64 = 0;
                    for (0..64) |pixel| {
                        const at = (down * 8 + pixel / 8) * size[0] + along * 8 + pixel % 8;
                        off += (Both.grey(picture, at) - Both.grey(settled, at)) / 64;
                    }
                    worst = @max(worst, off);
                };
                lab.say("cut to the lawn {t}, start {d}, picture {d}: {d:.1}\n", .{ quality, start, number, worst });
                sum.* += worst / starts;
            }
            if (start == 0) try lab.showPictures("cut to the lawn", size[0], size[1], &.{ shows[0], shows[2], settled });
        }
        const said = "cut to the lawn {t}: eight by eight pixels are {d:.1}, {d:.1}, {d:.1}, {d:.1} and {d:.1} of 255 too light in pictures 1, 5, 10, 20 and 40\n";
        const told = .{ quality, most[0], most[1], most[2], most[3], most[4] };
        lab.say(said, told);
        var fits = true;
        for (most, may) |is, limit| fits = fits and is < limit;
        if (fits) continue;
        std.debug.print(said, told);
        good = false;
    }
    try testing.expect(good);
}

test "light_far: the lawn beside a lit garage has none of the light on its floor" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Both are one plane, and from the front the wall between them is a few pixels wide. The light of a surface is taken together
    // from up to fourteen texels away, in steps that went past that wall: up to 147 of 255, at rest, on a lawn that is black.
    const size = [2]u32{ 1280, 720 };
    var good = true;
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        var camera = world_renderer.EntityCamera.lookingAt(math.vec3(-3.6, 1.65, 39), math.vec3(-3.6, 1.65, -361));
        camera.fov_y = math.toRadians(50.0);
        const now = try Both.view(besideIt, quality, size, camera);
        defer now.deinit();
        try now.frames(200);
        const picture = try now.shown();
        defer allocator.free(picture);
        var lit: usize = 0;
        var lightest: f64 = 0;
        // Its front is at row 393, and what lies before that is lit.
        for (380..392) |row| for ([_]usize{ 540, 678 }) |from| for (from..from + 63) |column| {
            const is = Both.grey(picture, row * size[0] + column);
            lit += @intFromBool(is > 40);
            lightest = @max(lightest, is);
        };
        const said = "the lawn {t}: {d} pixels beside the garage are lighter than 40 of 255, 20 may, and the lightest is {d:.0}\n";
        lab.say(said, .{ quality, lit, lightest });
        if (lit <= 20) continue;
        std.debug.print(said, .{ quality, lit, lightest });
        good = false;
    }
    try testing.expect(good);
}

fn underBlack(now: *Live, quality: Quality) !void {
    const sky = try darkLawn(now, quality, -3.6);
    try now.world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0, 0, 0, 1 }, .horizon_color = .{ 0, 0, 0, 1 }, .ground_color = .{ 0, 0, 0, 1 }, .bounced_light = quality });
}

test "light_far: under a black sky no more places ask for rays than under a dark one" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // What has more light than the open sky could give is asked at once, and under a black sky that was all there is. A picture has
    // as many rays for them as before, and after a cut the lawn was dark for longer: 13,700 places asked at `medium`, not 2,100.
    const device = try headless.sharedDevice();
    var good = true;
    for ([_]Quality{ .low, .medium }) |quality| {
        var asks: [2]u32 = undefined;
        for (&asks, [_]*const fn (*Live, Quality) anyerror!void{ besideIt, underBlack }) |*count, scene| {
            var camera = world_renderer.EntityCamera.lookingAt(math.vec3(-3.6, 1.65, 39), math.vec3(-3.6, 1.65, -361));
            camera.fov_y = math.toRadians(50.0);
            const now = try Both.view(scene, quality, .{ 1280, 720 }, camera);
            defer now.deinit();
            try now.frames(150);
            const words = try support.readBuffer(allocator, u32, device, now.renderer.light_picture.?.held[0].far.?, 1);
            defer allocator.free(words);
            count.* = words[0];
        }
        const said = "the lawn {t}: {d} places ask for rays, and {d} under a black sky\n";
        lab.say(said, .{ quality, asks[0], asks[1] });
        if (asks[0] > 0 and asks[1] * 2 <= asks[0] * 3) continue;
        std.debug.print(said, .{ quality, asks[0], asks[1] });
        good = false;
    }
    try testing.expect(good);
}

/// A street by day with a gallery along its houses, three metres deep and in the shade: what light it has comes from the street.
fn gallery(now: *Live, quality: Quality) !void {
    const white = live_tests.painted(.{ 0.75, 0.72, 0.68 }, 0.95);
    _ = try now.build(.{ -80, -0.3, -80 }, .{ 80, 0, 80 }, live_tests.painted(.{ 0.5, 0.48, 0.44 }, 0.95));
    _ = try now.build(.{ -20, 0, -60 }, .{ -9, 9, 30 }, white);
    _ = try now.build(.{ -9, 3.4, -60 }, .{ -5.6, 9, 30 }, white);
    for (0..22) |column| {
        const z = 28 - 4 * @as(f32, @floatFromInt(column));
        _ = try now.build(.{ -6.1, 0, z - 0.25 }, .{ -5.6, 3.4, z + 0.25 }, white);
    }
    _ = try now.build(.{ 7, 0, -60 }, .{ 20, 7, 30 }, live_tests.painted(.{ 0.7, 0.5, 0.35 }, 0.95));
    try now.daylightFrom(quality, 20);
}

test "light_far: a gallery in the shade is as light as it comes into view as where one stands" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // One or two of eight rays find the sunny street from there, and they are most of its light. Held down as a post's are, which
    // has nobody beside it to say that a find is lucky, they left it too dark for some pictures.
    const from = struct {
        fn from(number: usize) world_renderer.EntityCamera {
            const turned = @max(65 - 300 * @as(f32, @floatFromInt(number)) / 60, 0) * std.math.rad_per_deg;
            return .lookingAt(math.vec3(1, 1.7, 14), math.vec3(1 + 40 * @sin(turned - 0.15), 1.7, 14 - 40 * @cos(turned - 0.15)));
        }
    }.from;
    const size = [2]u32{ 1280, 720 };
    var good = true;
    for ([_]Quality{ .low, .medium }) |quality| {
        const both = try Both.init(gallery, quality, size, from(0));
        defer both.deinit();
        var most: usize = 0;
        for (1..19) |number| {
            both.moves.from = from(number);
            try both.moves.frames(1);
            if (number < 9 or number % 3 != 0) continue;
            const pictures = try both.shown(from(number));
            defer for (pictures) |picture| allocator.free(picture);
            // In squares of sixteen pixels.
            var dark: usize = 0;
            for (0..size[1] / 16) |down| for (0..size[0] / 16) |along| {
                var bright: [2]f64 = @splat(0);
                for (pictures, &bright) |picture, *sum| for (0..256) |pixel| {
                    sum.* += Both.grey(picture, (down * 16 + pixel / 16) * size[0] + along * 16 + pixel % 16) / 256;
                };
                dark += @intFromBool(bright[0] < bright[1] - 10);
            };
            if (dark > most) try lab.showPictures("gallery", size[0], size[1], &pictures);
            most = @max(most, dark);
        }
        const said = "gallery {t}: {d} of 3600 squares are darker by more than 10 of 255 as they come into view\n";
        const told = .{ quality, most };
        lab.say(said, told);
        if (most <= 20) continue;
        std.debug.print(said, told);
        good = false;
    }
    try testing.expect(good);
}

test "light_far: a shelf a pixel high is as dark as the wall behind it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // It is the second surface of its texels, which have rays for the first alone: it kept the light of the day outside.
    var good = true;
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        const now = try Live.init();
        defer now.deinit();
        _ = try openGarage(now, quality, true);
        const wood = live_tests.painted(.{ 0.82, 0.8, 0.76 }, 0.95);
        for ([_]f32{ 0.7, 1.31, 1.86 }) |high| _ = try now.build(.{ -1.6, high, -10 }, .{ 1.6, high + 0.05, -9.7 }, wood);
        var most: f64 = 0;
        const away: f32 = 60;
        const behind = lit: {
            stands(now, away);
            try now.rest();
            try now.frames(60);
            const picture = try now.shown();
            defer allocator.free(picture);
            var rows: [44]f64 = undefined;
            for (&rows, 0..) |*row, down| {
                row.* = 0;
                for (0..40) |along| for (picture[((42 + down) * 192 + 76 + along) * 4 ..][0..3]) |lane| {
                    row.* = @max(row.*, @as(f64, @floatFromInt(lane)));
                };
                most = @max(most, row.*);
            }
            std.mem.sort(f64, &rows, {}, std.sort.asc(f64));
            break :lit rows[rows.len / 2];
        };
        const said = "shelf {t}: the brightest row of pixels has {d:.0} of 255, and the wall {d:.0}\n";
        const told = .{ quality, most, behind };
        lab.say(said, told);
        if (most < behind + 25) continue;
        std.debug.print(said, told);
        good = false;
    }
    try testing.expect(good);
}

test "light_far: a window that changes its size keeps the light of a lit garage" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // A frame rate that is held does it, and a hand that drags the window: the wall began again from the rays of one picture.
    const device = try headless.sharedDevice();
    var good = true;
    for ([_]Quality{ .low, .medium }) |quality| {
        const now = try Live.init();
        defer now.deinit();
        _ = try openGarage(now, quality, false);
        stands(now, 45);
        try now.rest();
        try now.frames(120);
        const before = try squares(now, .{ 192, 128 });
        var brightest: f64 = 0;
        for (before) |is| brightest = @max(brightest, is);
        var most: f64 = 0;
        for ([_][2]u32{ .{ 180, 120 }, .{ 168, 112 }, .{ 168, 112 }, .{ 192, 128 } }) |sides| {
            now.target.deinit();
            now.target = try .create(device.device, sides[0], sides[1]);
            try now.frames(1);
            for (before, try squares(now, sides)) |was, is| most = @max(most, @abs(is - was));
        }
        const said = "size {t}: a square is {d:.1} off at most, of {d:.1}\n";
        const told = .{ quality, most, brightest };
        lab.say(said, told);
        if (most < 2 and brightest > 60) continue;
        std.debug.print(said, told);
        good = false;
    }
    try testing.expect(good);
}

test "light_far: a lamp that somebody carries leaves the wall of a garage far from it as still as it was" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // It made the picture forget the light of everything there is, and the lit wall was as blotched as one just seen.
    var good = true;
    for ([_]Quality{ .low, .medium }) |quality| {
        var wander: [2]f64 = .{ 0, 0 };
        for (&wander, 0..) |*most, carried| {
            const now = try Live.init();
            defer now.deinit();
            _ = try openGarage(now, quality, false);
            const lantern = try now.lampAt(.{ 1.5, 1.2, 33 }, .{ 1, 0.8, 0.5 }, 2);
            now.world.getComponentMut(lantern, components.LightComponent).?.range = 6;
            stands(now, 45);
            try now.rest();
            var sums: [4 * 8]f64 = @splat(0);
            var powers: [4 * 8]f64 = @splat(0);
            const each = 8;
            const looks = 12;
            for (0..120 + looks * each) |picture| {
                const way = @as(f32, @floatFromInt(picture % 120)) / 60;
                if (carried == 1) now.world.getComponentMut(lantern, Transform).?.position[0] = 1.5 + if (way < 1) way else 2 - way;
                try now.frames(1);
                if (picture < 120 or picture % each != 0) continue;
                for (&sums, &powers, try squares(now, .{ 192, 128 })) |*sum, *power, is| {
                    sum.* += is / looks;
                    power.* += is * is / looks;
                }
            }
            for (sums, powers) |sum, power| most.* += @sqrt(@max(power - sum * sum, 0)) / sums.len;
        }
        const said = "carried {t}: the wall wanders by {d:.2} with a lamp far away, and by {d:.2} with one that is carried there\n";
        const told = .{ quality, wander[0], wander[1] };
        lab.say(said, told);
        if (wander[1] < 1.3 * wander[0] + 0.02) continue;
        std.debug.print(said, told);
        good = false;
    }
    try testing.expect(good);
}

test "light_far: when the world's origin moves the inside of a garage far away stays as it is" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const now = try Live.init();
    defer now.deinit();
    _ = try openGarage(now, .low, false);
    const carrier = try now.world.createEntity();
    try now.world.setComponent(carrier, components.FloatingOrigin, .{});
    const away: f32 = 45;
    stands(now, away);
    try now.rest();
    try now.frames(120);
    const picture = try now.shown();
    defer allocator.free(picture);
    floating_origin.applyShift(&now.world, .{ 1, 0, 0 }, 512);
    now.world.getComponentMut(carrier, components.FloatingOrigin).?.origin_x += 1;
    now.from.pos[0] -= 512;
    try now.frames(1);
    const after = try now.shown();
    defer allocator.free(after);
    // A place that is counted as new has another light in its first picture.
    var most: f64 = 0;
    var count: usize = 0;
    for (picture, after) |one, other| {
        const off: f64 = @abs(@as(f64, @floatFromInt(one)) - @as(f64, @floatFromInt(other)));
        most = @max(most, off);
        count += @intFromBool(off > 6);
    }
    lab.say("origin: {d} of 255 at most, {d} values are more than 6 off\n", .{ most, count });
    try testing.expect(count < 40);
}

test "light_far: Windows' software driver sends out none of these rays, and a garage far away is still drawn" {
    // The pass that does never came to its end there in one of five starts of a program, whatever its loops were held to.
    try testing.expect(!light_picture.findsFar(.{ .type = wgpu.WGPUAdapterType_CPU, .backend = wgpu.WGPUBackendType_D3D12 }));
    try testing.expect(light_picture.findsFar(.{ .type = wgpu.WGPUAdapterType_CPU, .backend = wgpu.WGPUBackendType_Vulkan }));
    try testing.expect(light_picture.findsFar(.{ .type = wgpu.WGPUAdapterType_DiscreteGPU, .backend = wgpu.WGPUBackendType_D3D12 }));
    const now = try Live.init();
    defer now.deinit();
    const before = adapter_class.current();
    defer adapter_class.note(before);
    adapter_class.note(.{ .type = wgpu.WGPUAdapterType_CPU, .backend = wgpu.WGPUBackendType_D3D12 });
    _ = try openGarage(now, .low, true);
    stands(now, 40);
    try now.frames(3);
    const light = &now.renderer.light_picture.?;
    for (std.enums.values(light_picture.Step)) |step| {
        const place = @backingInt(step);
        // Nobody waits for one that is not made.
        try testing.expect(light.hasPipeline(false, false, true, place));
        const is_far = std.mem.startsWith(u8, @tagName(step), "far");
        if (step != .airs) try testing.expectEqual(!is_far and step != .asks and step != .few and step != .toons, light.pipelines.get(step) != null);
    }
    try testing.expect(try wall(now, 40) > 20);
    // What a toon surface asks is made as soon as one is there, with this driver as well, and nothing of the rays comes with it.
    var toon = live_tests.painted(.{ 0.8, 0.4, 0.3 }, 0.95);
    toon.model = .toon;
    _ = try now.build(.{ -2, 0, -7 }, .{ -1, 1, -6 }, toon);
    try now.frames(3);
    for (std.enums.values(light_picture.Step)) |step| {
        const is_far = std.mem.startsWith(u8, @tagName(step), "far");
        if (is_far or step == .toons) try testing.expectEqual(step == .toons, light.pipelines.get(step) != null);
    }
    try testing.expect(try wall(now, 40) > 20);
}

test "light_far: one line of the shader sends out each kind of ray, for the first thing on its way as for the last" {
    // The whole walk through the scene is in each such line: with twice as many Direct3D 12's old compiler took twice as long.
    const far = @embedFile("../shaders/light_far.wgsl");
    const path = far[std.mem.indexOf(u8, far, "fn probe_far_path(").?..];
    try testing.expectEqual(1, std.mem.count(u8, path, " probe_far_ask("));
    try testing.expectEqual(1, std.mem.count(u8, path, " probe_straight("));
    const update = @embedFile("../shaders/light_probe_update.wgsl");
    const straight = update[std.mem.indexOf(u8, update, "fn probe_straight(").?..];
    try testing.expectEqual(1, std.mem.count(u8, straight[0..std.mem.indexOf(u8, straight, "\n}\n").?], "trace_lit("));
}
