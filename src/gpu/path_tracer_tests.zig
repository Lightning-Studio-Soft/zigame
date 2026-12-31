//! The path tracer (`gpu/path_tracer.zig`) against answers that are known: a
//! closed box that glows, two rooms worked out by hand, shiny surfaces under a
//! white sky, and what the renderer draws where the two must agree. It is what
//! every quicker way of lighting is measured against, so nothing measures it but
//! arithmetic.
const std = @import("std");
const wgpu = @import("wgpu");
const zm = @import("zmath");
const headless = @import("headless.zig");
const support = @import("trace_test_support.zig");
const trace_scene = @import("trace_scene.zig");
const path_tracer = @import("path_tracer.zig");
const passes = @import("passes.zig");
const blocking_io = @import("../util/blocking_io.zig");
const gpu_errors = @import("gpu_errors.zig");
const torus = @import("../scene/mesh/torus.zig");
const light_mod = @import("../scene/light/light.zig");

const testing = std.testing;
const allocator = testing.allocator;
const pi = std.math.pi;
const Stage = support.Stage;

fn matte(colour: f32) trace_scene.Surface {
    return .{ .base = .{ colour, colour, colour }, .roughness = 1, .two_sided = true };
}

fn expectNear(expected: f64, share: f64, light: [3]f64) !void {
    for (light) |lane| try testing.expectApproxEqAbs(expected, lane, expected * share);
}

test "path_tracer: a closed box that glows is as bright everywhere as its walls make it" {
    var stage = try Stage.init();
    defer stage.deinit();
    // Every wall gives 0.5 and sends back 60 % of what falls on it: 0.5 (1 + 0.6 + 0.36 + ...).
    var glowing = matte(0.6);
    glowing.glow = .{ 0.5, 0.5, 0.5 };
    try stage.stand(.{ -1, -1, -1 }, .{ 1, 1, 1 }, glowing);
    const after = try stage.look(.{ 0.3, 0.1, 0.2 }, .{ 1, 0.4, -0.3 }, 1.2, 24, .{ .samples = 64, .bounces = 64, .matte = true });
    try expectNear(0.5 / (1 - 0.6), 0.01, after);
    // Stopped after two bounces it has exactly three terms.
    const early = try stage.look(.{ 0.3, 0.1, 0.2 }, .{ 1, 0.4, -0.3 }, 1.2, 8, .{ .samples = 4, .bounces = 2, .matte = true });
    try expectNear(0.5 * (1 + 0.6 + 0.36), 1e-4, early);
    const none = try stage.look(.{ 0.3, 0.1, 0.2 }, .{ 1, 0.4, -0.3 }, 1.2, 8, .{ .samples = 4, .bounces = 0, .matte = true });
    try expectNear(0.5, 1e-5, none);
}

test "path_tracer: a floor under a lit panel has the brightness its view of the panel gives" {
    var stage = try Stage.init();
    defer stage.deinit();
    try stage.stand(.{ -4, -0.1, -4 }, .{ 4, 0, 4 }, matte(0.7));
    var panel = matte(0);
    panel.glow = .{ 3, 3, 3 };
    // 2 x 1 metres, 1.5 above the floor.
    try stage.stand(.{ -1, 1.5, -0.5 }, .{ 1, 1.6, 0.5 }, panel);
    const wide: f64 = 1.0 / 1.5;
    const deep: f64 = 0.5 / 1.5;
    const across = @sqrt(1 + wide * wide);
    const along = @sqrt(1 + deep * deep);
    const seen: f64 = 4.0 * (wide / across * std.math.atan(deep / across) + deep / along * std.math.atan(wide / along)) / (2 * pi);
    const light = try stage.look(.{ 0, 1, 0 }, .{ 0, 0, 0 }, 0.01, 4, .{ .samples = 8192, .bounces = 1, .matte = true });
    try expectNear(0.7 * 3.0 * seen, 0.01, light);
}

test "path_tracer: a wall gets from a patch of sun on the floor what a hand works out" {
    var stage = try Stage.init();
    defer stage.deinit();
    // A room 4 x 3 x 6 metres. Only its floor and the wall at x = 0 send light back.
    const black = matte(0);
    try stage.stand(.{ -0.2, -0.2, -3 }, .{ 4, 0, 3 }, matte(0.5));
    try stage.stand(.{ -0.2, 0, -3 }, .{ 0, 3.2, 3 }, matte(0.8));
    try stage.stand(.{ 4, -0.2, -3.2 }, .{ 4.2, 3.2, 3.2 }, black);
    try stage.stand(.{ -0.2, -0.2, 3 }, .{ 4.2, 3.2, 3.2 }, black);
    try stage.stand(.{ -0.2, -0.2, -3.2 }, .{ 4.2, 3.2, -3 }, black);
    // The roof has a hole over x 0.25 to 2.25, z -1 to 1; the sun moves its light 0.75 metres on.
    try stage.stand(.{ -0.2, 3, -3.2 }, .{ 0.25, 3.001, 3.2 }, black);
    try stage.stand(.{ 2.25, 3, -3.2 }, .{ 4.2, 3.001, 3.2 }, black);
    try stage.stand(.{ 0.25, 3, 1 }, .{ 2.25, 3.001, 3.2 }, black);
    try stage.stand(.{ 0.25, 3, -3.2 }, .{ 2.25, 3.001, -1 }, black);
    const sun = [_]light_mod.GpuLight{.{ .dir_x = 0.25, .dir_y = -1, .dir_z = 0, .dir_w = 0, .col_r = 1, .col_g = 1, .col_b = 1, .col_w = 10, .param_z = 1 }};
    try stage.scene.setLights(&sun);

    const slant: f64 = 1.0 / @sqrt(1.0 + 0.25 * 0.25);
    const patch: f64 = 0.5 * 10.0 * slant / pi;
    const floor = try stage.look(.{ 2, 1, 0.5 }, .{ 2, 0, 0.5 }, 0.01, 2, .{ .samples = 4, .bounces = 0, .matte = true });
    try expectNear(patch, 1e-3, floor);
    const beside = try stage.look(.{ 3.5, 1, 0.5 }, .{ 3.5, 0, 0.5 }, 0.01, 2, .{ .samples = 4, .bounces = 0, .matte = true });
    try testing.expectEqual(@as(f64, 0), beside[0]);

    // Seen from 1.5 metres up the wall, the patch lies 1 to 3 metres out and 1 to each side.
    const seen = 2.0 * (besideCorner(3, 1, 1.5) - besideCorner(1, 1, 1.5));
    const wall = try stage.look(.{ 1, 1.5, 0 }, .{ 0, 1.5, 0 }, 0.01, 4, .{ .samples = 16384, .bounces = 1, .matte = true });
    try expectNear(0.8 * patch * seen, 0.01, wall);
}

test "path_tracer: a lamp shines through the bulb around it, whose own glow is only seen" {
    const lamp: light_mod.GpuLight = .{ .dir_w = 1, .col_w = 10, .pos_y = 1.5, .pos_w = 12, .param_z = 1 };
    var sized = lamp;
    sized.param_w = 0.04;
    var spot = lamp;
    spot.dir_w = 2;
    spot.dir_y = -1;
    spot.param_x = 0.6;
    spot.param_y = 0.5;
    var glass = matte(0);
    glass.glow = .{ 2000, 2000, 2000 };
    glass.casts = false;
    // How far what stands around the lamp reaches to each side of it, and what that is.
    const Around = struct { half: f32, surface: trace_scene.Surface };
    const tried = [_]Around{
        .{ .half = 0, .surface = matte(0) },
        .{ .half = 0.06, .surface = matte(0) },
        .{ .half = 0.15, .surface = glass },
        .{ .half = 0.2, .surface = matte(0) },
        .{ .half = 0.4, .surface = glass },
    };
    for ([_]light_mod.GpuLight{ lamp, sized, spot }) |light| {
        var floor: [tried.len]f64 = undefined;
        for (&floor, tried) |*mean, around| {
            var stage = try Stage.init();
            defer stage.deinit();
            try stage.stand(.{ -2, 0, -2 }, .{ 2, 3, 2 }, matte(0.5));
            const half = around.half;
            if (half > 0) try stage.stand(.{ -half, 1.5 - half, -half }, .{ half, 1.5 + half, half }, around.surface);
            try stage.scene.setLights(&.{light});
            mean.* = (try stage.look(.{ 0.6, 0.8, 0.5 }, .{ 0.6, 0, 0.5 }, 0.2, 8, .{ .samples = 256, .bounces = 4, .matte = true }))[0];
        }
        support.lab.say("a floor under a lamp of kind {d}, half a size {d:.2}: bare {d:.4}, in a bulb {d:.4}, a glass {d:.4}, a box {d:.4}, a large glowing thing {d:.4}\n", .{ light.dir_w, light.param_w, floor[0], floor[1], floor[2], floor[3], floor[4] });
        try testing.expect(floor[0] > 0.1);
        try testing.expectApproxEqRel(floor[0], floor[1], 0.02);
        // Small, and the lamp is in it: that is the lamp's own light.
        try testing.expectApproxEqRel(floor[0], floor[2], 0.03);
        try testing.expect(floor[3] < 0.001 * floor[0]);
        try testing.expect(floor[4] > 2 * floor[0]);
    }

    // The glass itself, and in a mirror.
    var stage = try Stage.init();
    defer stage.deinit();
    try stage.stand(.{ -0.15, 1.35, -0.15 }, .{ 0.15, 1.65, 0.15 }, glass);
    try stage.stand(.{ 1.9, 0.5, -1 }, .{ 1.95, 2.5, 1 }, .{ .base = .{ 1, 1, 1 }, .metallic = 1, .roughness = 0.04 });
    try stage.scene.setLights(&.{lamp});
    const straight = try stage.look(.{ 1, 1.5, 0 }, .{ 0, 1.5, 0 }, 0.01, 2, .{ .samples = 16, .bounces = 2 });
    try expectNear(2000, 0.01, straight);
    const mirrored = try stage.look(.{ 0, 1.5, 1.2 }, .{ 1.9, 1.5, 0.6 }, 0.01, 2, .{ .samples = 64, .bounces = 2 });
    try testing.expect(mirrored[0] > 1000);
}

/// The share of what a small piece of wall sees that a floor below it takes up:
/// `out` metres from the wall's foot, `aside` to one side, seen from `up`.
fn besideCorner(out: f64, aside: f64, up: f64) f64 {
    const far = std.math.hypot(out, up);
    return (std.math.atan(aside / up) - up / far * std.math.atan(aside / far)) / (2 * pi);
}

test "path_tracer: under a white sky a surface sends back what its material adds up to" {
    var stage = try Stage.init();
    defer stage.deinit();
    try stage.lightUp(1);
    const surfaces = [_]trace_scene.Surface{
        .{ .base = .{ 1, 1, 1 }, .metallic = 1, .roughness = 0.3 },
        .{ .base = .{ 1, 1, 1 }, .metallic = 1, .roughness = 0.8 },
        .{ .base = .{ 0.8, 0.8, 0.8 }, .metallic = 0, .roughness = 0.5 },
        .{ .base = .{ 0.5, 0.5, 0.5 }, .metallic = 0.5, .roughness = 0.6 },
    };
    for (surfaces, 0..) |surface, index| {
        const at: f32 = @floatFromInt(index * 10);
        try stage.stand(.{ at - 4, -1, -4 }, .{ at + 4, 0, 4 }, surface);
    }
    for (surfaces, 0..) |surface, index| {
        const at: f32 = @floatFromInt(index * 10);
        for ([_]f32{ 0.95, 0.5 }) |steep| {
            // One bounce: the sky is what a path finds after it.
            const flat = @sqrt(1 - steep * steep);
            const light = try stage.look(.{ at + flat, steep, 0 }, .{ at, 0, 0 }, 0.01, 4, .{ .samples = 4096, .bounces = 1 });
            try expectNear(sentBack(surface, steep), 0.012, light);
        }
    }
}

/// What of an even light from all around a surface sends to a viewer `steep`
/// (the cosine) above it, added up over the sky piece by piece.
fn sentBack(surface: trace_scene.Surface, steep: f64) f64 {
    const pieces = 250;
    const view = [3]f64{ @sqrt(1 - steep * steep), 0, steep };
    const base: f64 = surface.base[0];
    const metallic: f64 = surface.metallic;
    const normal_shine = 0.04 * (1 - metallic) + base * metallic;
    const alpha = @as(f64, surface.roughness) * surface.roughness;
    const hidden = alpha / 2;
    var total: f64 = 0;
    for (0..pieces) |ring| {
        const up = (@as(f64, @floatFromInt(ring)) + 0.5) / pieces;
        const flat = @sqrt(1 - up * up);
        for (0..pieces) |step| {
            const turn = (@as(f64, @floatFromInt(step)) + 0.5) / pieces * pi;
            const light = [3]f64{ flat * @cos(turn), flat * @sin(turn), up };
            var half = [3]f64{ view[0] + light[0], view[1] + light[1], view[2] + light[2] };
            const long = @sqrt(half[0] * half[0] + half[1] * half[1] + half[2] * half[2]);
            for (&half) |*lane| lane.* /= long;
            const facing = @max(half[0] * view[0] + half[1] * view[1] + half[2] * view[2], 0);
            const spread = half[2] * half[2] * (alpha * alpha - 1) + 1;
            const distribution = alpha * alpha / (pi * spread * spread);
            const geometry = steep / (steep * (1 - hidden) + hidden) * (up / (up * (1 - hidden) + hidden));
            const fresnel = normal_shine + (1 - normal_shine) * std.math.pow(f64, 1 - facing, 5);
            const shine = distribution * geometry * fresnel / (4 * steep * up + 0.0001);
            total += ((1 - fresnel) * (1 - metallic) * base / pi + shine) * up;
        }
    }
    // Half the sky was walked, the other half is its mirror.
    return total * 2 * (1.0 / @as(f64, pieces)) * (pi / @as(f64, pieces));
}

/// The same light in every pixel, to the last bit where a GPU repeats itself. On one
/// that doesn't (`HeadlessDevice.repeats`) a path may turn off at an edge now and then.
fn expectSameSums(one: []const [4]f32, other: []const [4]f32) !void {
    if ((try headless.sharedDevice()).repeats) return testing.expectEqualSlices(u8, std.mem.sliceAsBytes(one), std.mem.sliceAsBytes(other));
    try testing.expectEqual(one.len, other.len);
    var strays: usize = 0;
    for (one, other) |left, right| {
        const off = @abs(@as(@Vector(4, f32), left) - @as(@Vector(4, f32), right));
        strays += @intFromBool(@reduce(.Max, off) > 0.01 * @max(1, @reduce(.Max, @as(@Vector(4, f32), left))));
    }
    try testing.expect(strays * 100 <= one.len);
}

test "path_tracer: the same picture comes out however the work is cut" {
    var stage = try Stage.init();
    defer stage.deinit();
    try stage.lightUp(0.7);
    try stage.stand(.{ -4, -1, -4 }, .{ 4, 0, 4 }, .{ .base = .{ 0.8, 0.3, 0.2 }, .roughness = 0.4 });
    try stage.stand(.{ -0.5, 0, -0.5 }, .{ 0.5, 1, 0.5 }, .{ .base = .{ 0.9, 0.9, 0.9 }, .metallic = 1, .roughness = 0.2 });
    const lamps = [_]light_mod.GpuLight{
        .{ .dir_w = 1, .col_r = 1, .col_g = 0.8, .col_b = 0.6, .col_w = 20, .pos_x = 2, .pos_y = 2, .pos_z = 1, .pos_w = 12, .param_z = 1 },
        .{ .dir_w = 1, .col_r = 0.4, .col_g = 0.6, .col_b = 1, .col_w = 9, .pos_x = -2, .pos_y = 1, .pos_z = 2, .pos_w = 12, .param_z = 1 },
    };
    try stage.scene.setLights(&lamps);
    // More rows than a tile's first piece takes.
    const whole = try stage.sumsOf(.{ 2, 2, 3 }, .{ 0, 0.3, 0 }, 0.8, 144, .{ .samples = 24, .piece = 24 });
    defer allocator.free(whole);
    for ([_]u32{ 1, 5, 0 }) |piece| {
        const cut = try stage.sumsOf(.{ 2, 2, 3 }, .{ 0, 0.3, 0 }, 0.8, 144, .{ .samples = 24, .piece = piece });
        defer allocator.free(cut);
        try expectSameSums(whole, cut);
    }
}

test "path_tracer: a GPU error leaves no hole in a picture, and a lost graphics card ends it" {
    var stage = try Stage.init();
    defer stage.deinit();
    try stage.lightUp(0.7);
    try stage.stand(.{ -4, -1, -4 }, .{ 4, 0, 4 }, matte(0.8));
    const options = path_tracer.Options{ .samples = 8 };
    const whole = try stage.sumsOf(.{ 2, 2, 3 }, .{ 0, 0.3, 0 }, 0.8, 32, options);
    defer allocator.free(whole);

    gpu_errors.test_expects_errors = true;
    defer gpu_errors.resetForTest();
    const dropped = gpu_errors.droppedSubmits();
    const missing = gpu_errors.unmadeSubmits();
    // It has the next work dropped, whoever's that is.
    gpu_errors.report("validation", "one a test makes");
    const after = try stage.sumsOf(.{ 2, 2, 3 }, .{ 0, 0.3, 0 }, 0.8, 32, options);
    defer allocator.free(after);
    try expectSameSums(whole, after);
    // Nothing is missing that anybody would begin the picture again for.
    try testing.expectEqual(dropped + 1, gpu_errors.droppedSubmits());
    try testing.expectEqual(missing, gpu_errors.unmadeSubmits());

    gpu_errors.reportLost(wgpu.WGPUDeviceLostReason_Unknown, "one a test stands in for");
    try testing.expectError(error.DeviceLost, stage.sumsOf(.{ 2, 2, 3 }, .{ 0, 0.3, 0 }, 0.8, 32, options));
}

test "path_tracer: thousands of things under a thousand lamps, after a tile of sky, never hold the graphics card" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var stage = try Stage.init();
    defer stage.deinit();
    try stage.lightUp(1);
    var ring = try torus.torus(allocator, 0.4, 0.06, 48, 16);
    defer ring.deinit();
    const mesh = try stage.scene.addMesh(.{ .source = 2 }, try support.trianglesOf(allocator, &ring));
    var chance = std.Random.DefaultPrng.init(7);
    const random = chance.random();
    // All of them right of the middle: the picture's left half shows sky.
    for (0..6000) |_| {
        const turned = zm.mul(zm.rotationX(random.float(f32) * 6), zm.rotationZ(random.float(f32) * 6));
        const at = zm.translation(random.float(f32) * 8 + 0.6, random.float(f32) * 12 - 6, random.float(f32) * -8);
        _ = try stage.scene.place(mesh, zm.mul(turned, at), matte(0.7));
    }
    var lamps: [1000]light_mod.GpuLight = undefined;
    for (&lamps) |*lamp| lamp.* = .{
        .dir_w = 1,
        .col_w = 1,
        .pos_x = random.float(f32) * 8 + 0.6,
        .pos_y = random.float(f32) * 12 - 6,
        .pos_z = random.float(f32) * -8,
        .pos_w = 6,
        .param_z = 1,
    };
    try stage.scene.setLights(&lamps);
    // Two seconds and more before a piece knew what a lamp costs. Where the card doesn't tell its
    // time, what another program draws in the meantime counts as well: the best of three pictures does.
    var longest: u64 = std.math.maxInt(u64);
    for (0..3) |_| {
        const sums = try stage.sumsOf(.{ 0, 0, 10 }, .{ 0, 0, 0 }, 0.9, 512, .{ .samples = 40 });
        allocator.free(sums);
        longest = @min(longest, stage.tracer.longest_ns / std.time.ns_per_ms);
        support.lab.say("6,000 rings under 1,000 lamps: the longest piece took {d} ms\n", .{longest});
        if (longest < 500) break;
    }
    testing.expect(longest < 500) catch |err| {
        std.debug.print("one piece held the graphics card for {d} ms\n", .{longest});
        return err;
    };
}

test "path_tracer: a piece counts by the graphics card's own clock, but for a render that somebody times" {
    var stage = try Stage.init();
    defer stage.deinit();
    try stage.lightUp(1);
    try stage.stand(.{ -4, -1, -4 }, .{ 4, 0, 4 }, matte(0.7));
    const device = try headless.sharedDevice();
    const eye = [3]f32{ 2, 2, 3 };
    const options = path_tracer.Options{ .samples = 200, .piece = 2 };
    var timed: passes.FrameClock = .{};
    defer timed.deinit();
    timed.beginTimes(allocator, device.device, device.queue);
    const first = try stage.sumsOf(eye, .{ 0, 0.3, 0 }, 0.8, 64, options);
    defer allocator.free(first);
    timed.end();
    timed.finish();
    // Whoever times the render has every piece, and the tracer took none of them away.
    try testing.expectEqual(null, stage.tracer.card.since);
    if (timed.timers == null) return error.SkipZigTest;
    try testing.expectEqual(100, timed.latest().?.count);

    const second = try stage.sumsOf(eye, .{ 0, 0.3, 0 }, 0.8, 64, options);
    defer allocator.free(second);
    try expectSameSums(first, second);
    const since = stage.tracer.card.since.?;
    const third = try stage.sumsOf(eye, .{ 0, 0.3, 0 }, 0.8, 64, options);
    defer allocator.free(third);
    try expectSameSums(first, third);
    // The clocks agree on this card: from the end of one picture to the end of the next.
    const now: u64 = @intCast(std.Io.Timestamp.now(blocking_io.io(), .awake).nanoseconds);
    const newest = stage.tracer.clock.timers.?.latest_frame;
    const by_card: f64 = @floatFromInt(newest.ended_ns.? - since.card_ns);
    const by_wall: f64 = @floatFromInt(now - since.wall_ns);
    errdefer std.debug.print("{d:.3} ms went by on the wall and {d:.3} on the card\n", .{ by_wall / std.time.ns_per_ms, by_card / std.time.ns_per_ms });
    try testing.expect(by_card > 0 and by_card < 2 * by_wall and by_wall < 2 * by_card + 50 * std.time.ns_per_ms);
}

test "path_tracer: far from the world's zero a camera sees what it sees there" {
    var stage = try Stage.init();
    defer stage.deinit();
    try stage.lightUp(0);
    try stage.stand(.{ -4, -1, -4 }, .{ 4, 0, 4 }, .{ .base = .{ 0, 0, 0 }, .glow = .{ 0.2, 0.2, 0.2 } });
    try stage.stand(.{ -0.5, 0, -0.5 }, .{ 0.5, 1, 0.5 }, .{ .base = .{ 0, 0, 0 }, .glow = .{ 1, 1, 1 } });
    var eye = [3]f32{ 2, 2, 3 };
    var target = [3]f32{ 0, 0.3, 0 };
    const options = path_tracer.Options{ .samples = 1, .bounces = 0, .jitter = false };
    const near = try stage.sumsOf(eye, target, 0.8, 64, options);
    defer allocator.free(near);
    const by = [3]f64{ 4096, 512, -2048 };
    stage.scene.shiftOrigin(by);
    for (&eye, &target, by) |*from, *to, metres| {
        from.* += @floatCast(metres);
        to.* += @floatCast(metres);
    }
    const far = try stage.sumsOf(eye, target, 0.8, 64, options);
    defer allocator.free(far);
    var seen: usize = 0;
    var others: usize = 0;
    for (near, far) |one, other| {
        seen += @intFromBool(one[0] > 0.5);
        others += @intFromBool(@abs(one[0] - other[0]) > 0.05);
    }
    support.lab.say("far from zero: {d} of {d} pixels show something else\n", .{ others, near.len });
    // A few lie just on an edge.
    try testing.expect(seen > 200 and others < near.len / 200);
}
