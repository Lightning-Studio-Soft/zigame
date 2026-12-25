//! Smoke and fire that flow in a world: drawn in place of what stands in for
//! them, hidden by what is before them, four at a time, one step a picture.
const std = @import("std");
const Studio = @import("effects_studio.zig").Studio;
const effects_air = @import("effects_air.zig");
const world_effects = @import("world_effects.zig");
const reference_picture = @import("reference_picture.zig");
const effects = @import("../effects/effects.zig");
const budget = @import("../effects/budget.zig");
const look_at = @import("../effects/look_at.zig");
const ready = @import("../effects/ready.zig");
const gpu_timings = @import("../harness/gpu_timings.zig");
const math = @import("../math/vec.zig");

const testing = std.testing;
const allocator = testing.allocator;

/// A fire in a box, `cells` along its highest side, with a green square to be
/// seen where the box is not.
fn fireOf(comptime cells: []const u8) []const u8 {
    return
    \\{"length": 2, "loop": true, "far": 400,
    \\ "emitters": [{"name": "green", "rate": 0, "burst": 1, "life": 2, "size": 1.2, "shape": {"kind": "point"}, "speed": 0,
    \\   "offset": [0, 0.8, 0], "color": "#00ff20", "lit": 0, "glow": 1, "sprite": "soft"}],
    \\ "fluids": [{"name": "flames", "size": [1.6, 2.4, 1.6], "instead": "green",
    \\   "pours": [{"radius": 0.3, "fuel": 14, "ragged": 1.2, "rags": 0.2, "flicker": 6}],
    \\   "lift": 14, "cooling": 5, "color": "#444444", "cells":
    ++ " " ++ cells ++ "}]}";
}

const fire = fireOf("48");
/// With an eighth of the cells, for the tests that only ask which box takes a
/// step: a graphics card made of software is slow. And the cells of its box.
const quick_fire = fireOf("24");
const box_cells = 16 * 24 * 16;

/// A ball of burning fuel, over after four seconds, with the same green in its
/// place.
const blast =
    \\{"length": 4, "loop": false, "far": 400,
    \\ "emitters": [{"name": "green", "rate": 0, "burst": 1, "life": 4, "size": 1.2, "shape": {"kind": "point"}, "speed": 0,
    \\   "offset": [0, 0.8, 0], "color": "#00ff20", "lit": 0, "glow": 1, "sprite": "soft"}],
    \\ "fluids": [{"name": "ball", "size": [1.6, 2.4, 1.6], "cells": 24, "instead": "green",
    \\   "pours": [{"radius": 0.4, "fuel": 30, "smoke": 6, "lasts": 0.3}], "lift": 10, "cooling": 3, "color": "#444444"}]}
;

fn live(studio: *const Studio) usize {
    return studio.renderer.effect_draw.airs.wanted_count;
}

/// Milliseconds all effects may take so that there is room for `steps` steps
/// of one box, and for the light in `boxes` of them, in each picture on a
/// graphics card that is `slow` times as slow as a middling one.
fn budgetFor(steps: f32, boxes: f32, slow: f32) f32 {
    return slow * (budget.Rates{}).of(&.{ .cells = steps * box_cells, .lit = boxes * box_cells }) / (budget.air_share * 1e6);
}

/// And what the passes over the particles take on a small card as soon as
/// there is one, such as a stand-in.
fn withStandIns() f32 {
    return budget.small_card * (budget.Rates{}).of(&.{ .emitters = world_effects.no_emitters }) / 1e6;
}

/// One picture on a graphics card that takes `slow` times as long for air as a
/// middling one, whatever the real one does.
fn pictureOn(studio: *Studio, slow: f32) !void {
    studio.run(1);
    try studio.frame(80, 50);
    const own = &studio.renderer.effect_draw;
    if (own.airs.stepped == 0) return;
    const work: budget.Load = .{ .cells = @floatFromInt(own.airs.stepped), .lit = @floatFromInt(own.airs.lit) };
    var frame: gpu_timings.Frame = .{};
    frame.add(.of("effects fluid"), @intFromFloat(slow * (budget.Rates{}).of(&work)), 0);
    own.meter.learn(&work, &frame);
}

fn reds(pixels: []const u8) usize {
    var count: usize = 0;
    for (0..pixels.len / 4) |at| {
        const pixel = pixels[at * 4 ..][0..4];
        if (pixel[0] > 150 and @as(u32, pixel[0]) > @as(u32, pixel[2]) + 60) count += 1;
    }
    return count;
}

fn greens(pixels: []const u8) usize {
    var count: usize = 0;
    for (0..pixels.len / 4) |at| {
        const pixel = pixels[at * 4 ..][0..4];
        if (@as(u32, pixel[1]) > @as(u32, pixel[0]) + 60 and @as(u32, pixel[1]) > @as(u32, pixel[2]) + 60) count += 1;
    }
    return count;
}

test "effects: a live fire is drawn in place of what stands in for it, and far off the other way round" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    try studio.put("burn", fire);
    _ = try studio.play(&.{ .name = "burn", .seed = 3 });
    studio.run(90);
    const near = try studio.picture(320, 200);
    defer allocator.free(near);
    errdefer std.debug.print("near: {d} red, {d} green\n", .{ reds(near), greens(near) });
    try testing.expectEqual(@as(usize, 1), live(&studio));
    try testing.expectEqual(@as(usize, 0), greens(near));
    try testing.expect(reds(near) > 300);
    // From sixty metres off nobody could see it flow.
    studio.eye = .lookingAt(math.vec3(0, 6, 60), math.vec3(0, 1, 0));
    const far = try studio.picture(320, 200);
    defer allocator.free(far);
    try testing.expectEqual(@as(usize, 0), live(&studio));
    try testing.expect(greens(far) > 0);
}

/// Where the lowest fifth of what `pixels` has and `bare` has not lies, from
/// the left, as a share of how high all of it is.
fn footOf(pixels: []const u8, bare: []const u8, width: usize) f64 {
    var rows: [2]usize = .{ std.math.maxInt(usize), 0 };
    for ([_]bool{ false, true }) |second| {
        var sum: [2]f64 = @splat(0);
        const high = (rows[1] -| rows[0]) + 1;
        for (0..pixels.len / 4) |at| {
            const off = @abs(@as(f64, @floatFromInt(pixels[at * 4])) - @as(f64, @floatFromInt(bare[at * 4])));
            if (off < 60) continue;
            const row = at / width;
            if (!second) {
                rows = .{ @min(rows[0], row), @max(rows[1], row) };
            } else if (5 * (rows[1] - row) < high) {
                sum[0] += off * @as(f64, @floatFromInt(at % width));
                sum[1] += off;
            }
        }
        if (second) return sum[0] / @max(sum[1], 1) / @as(f64, @floatFromInt(high));
    }
    unreachable;
}

/// How much further to the right the top third of what `pixels` has and `bare`
/// has not lies than its bottom third, for each pixel between the two.
fn leaningOf(pixels: []const u8, bare: []const u8, width: usize) f64 {
    var rows: [2]usize = .{ std.math.maxInt(usize), 0 };
    for (0..2) |turn| {
        var sums: [2][2]f64 = @splat(@splat(0));
        const high = (rows[1] -| rows[0]) + 1;
        for (0..pixels.len / 4) |at| {
            const off = @abs(@as(f64, @floatFromInt(pixels[at * 4])) - @as(f64, @floatFromInt(bare[at * 4])));
            if (off < 60) continue;
            const row = at / width;
            if (turn == 0) {
                rows = .{ @min(rows[0], row), @max(rows[1], row) };
                continue;
            }
            const third = 3 * (row - rows[0]) / high;
            if (third == 1) continue;
            sums[third / 2][0] += off * @as(f64, @floatFromInt(at % width));
            sums[third / 2][1] += off;
        }
        if (turn == 1) return (sums[0][0] / @max(sums[0][1], 1) - sums[1][0] / @max(sums[1][1], 1)) / (2 * @as(f64, @floatFromInt(high)) / 3);
    }
    unreachable;
}

test "effects: a flame and a live fire lean in the weather's wind, and their foot stays where it is" {
    const live_one = try std.mem.replaceOwned(u8, allocator, quick_fire, "\"lift\": 14", "\"drift\": 1, \"lift\": 14");
    defer allocator.free(live_one);
    const flame =
        \\{"length": 9, "emitters": [{"name": "flame", "burst": 1, "life": 9, "space": "effect", "speed": 0, "drift": 1, "size": 1.8,
        \\  "offset": [0, 0.9, 0], "color": "#ff6020", "glow": 2, "sprite": "soft"}]}
    ;
    for ([_][]const u8{ flame, live_one }, [_][]const u8{ "flame", "fire" }) |text, name| {
        var studio = try Studio.init(.night);
        defer studio.deinit();
        const bare = try studio.picture(320, 200);
        defer allocator.free(bare);
        try studio.put(name, text);
        _ = try studio.play(&.{ .name = name, .seed = 3 });
        studio.run(90);
        var leans: [2]f64 = undefined;
        var feet: [2]f64 = undefined;
        for (&leans, &feet, [_]f32{ 0, 14 }) |*lean, *foot, wind| {
            for (studio.system.instances.items) |one| one.wind = .{ wind, 0, 0 };
            const pixels = try studio.picture(320, 200);
            defer allocator.free(pixels);
            lean.* = leaningOf(pixels, bare, 320);
            foot.* = footOf(pixels, bare, 320);
        }
        errdefer std.debug.print("{s}: leans {d:.2} still, {d:.2} in the wind; its foot at {d:.2} and {d:.2}\n", .{ name, leans[0], leans[1], feet[0], feet[1] });
        // Four tenths of what it is high; round as it is, some of that is seen.
        try testing.expect(@abs(leans[0]) < 0.12);
        try testing.expect(leans[1] - leans[0] > 0.15 and leans[1] - leans[0] < 0.6);
        // About its middle it would be two tenths of its height to the left.
        try testing.expect(@abs(feet[1] - feet[0]) < 0.11);
    }
}

test "effects: at most four boxes are live, the nearest ones" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    try studio.put("burn", quick_fire);
    for (0..6) |number| {
        const along: f32 = @floatFromInt(number);
        _ = try studio.play(&.{ .name = "burn", .place = .{ .position = .{ -3 + 1.2 * along, 0, 1.5 - 0.9 * along } } });
    }
    studio.run(90);
    const pixels = try studio.picture(480, 200);
    defer allocator.free(pixels);
    try testing.expectEqual(@as(usize, 4), live(&studio));
    try testing.expect(greens(pixels) > 0);
    var farthest: f32 = 0;
    for (studio.renderer.effect_draw.airs.wanted[0..4]) |*one| farthest = @max(farthest, one.place[0]);
    try testing.expectApproxEqAbs(@as(f32, 0.6), farthest, 1e-3);
}

test "effects: a live fire is hidden by what stands before it" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    const dark = try studio.picture(320, 200);
    defer allocator.free(dark);
    try studio.put("burn", fire);
    // Behind the wall, no higher than it from where the camera is.
    _ = try studio.play(&.{ .name = "burn", .place = .{ .position = .{ 0, 0, -6 } } });
    studio.run(90);
    const behind = try studio.picture(320, 200);
    defer allocator.free(behind);
    try testing.expectEqual(@as(usize, 1), live(&studio));
    try reference_picture.expectSame(dark, behind);
}

test "effects: the air takes one step a picture, none while time stands still, and hands over once it has caught up" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    try studio.put("burn", quick_fire);
    const handle = try studio.play(&.{ .name = "burn" });
    // It burned a while before anyone looked.
    studio.run(120);
    const airs = &studio.renderer.effect_draw.airs;
    const work = &studio.renderer.effect_draw.meter.now.load;
    // (Nothing is measured here and below, or what steps would follow how fast
    // the real graphics card is.)
    studio.renderer.effect_draw.meter.clock.cannot = true;
    try studio.frame(80, 50);
    try testing.expectEqual(@as(u32, 4), airs.steps);
    try testing.expectEqual(@as(f32, 0), airs.shareOf(studio.system.id, studio.system.find(handle).?, 0));
    // What it takes is laid to all four of them.
    try testing.expectEqual(@as(f32, 4 * box_cells), work.cells);
    var pictures: usize = 0;
    while (airs.shareOf(studio.system.id, studio.system.find(handle).?, 0) < 1) : (pictures += 1) {
        if (pictures > 60) return error.NeverHandedOver;
        studio.run(1);
        try studio.frame(80, 50);
        try testing.expect(airs.steps <= 4);
    }
    // Caught up with long steps, then handed over in three tenths of a second.
    try testing.expect(pictures > 25);
    studio.run(1);
    try studio.frame(80, 50);
    try testing.expectEqual(@as(u32, 1), airs.steps);
    try testing.expectEqual([2]f32{ box_cells, box_cells }, .{ work.cells, work.lit });
    try studio.frame(80, 50);
    try testing.expectEqual(@as(u32, 0), airs.steps);
    // (Light falls into it all the same.)
    try testing.expectEqual([2]f32{ 0, box_cells }, .{ work.cells, work.lit });
    // What begins while it is looked at is live from its first smoke on.
    const second = try studio.play(&.{ .name = "burn", .place = .{ .position = .{ 1.5, 0, 0 } } });
    studio.run(1);
    try studio.frame(80, 50);
    try testing.expectEqual(@as(f32, 1), airs.shareOf(studio.system.id, studio.system.find(second).?, 0));
}

test "effects: with many cells to step, the boxes past the nearest take turns and none falls behind" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    try studio.put("burn", quick_fire);
    var handles: [4]effects.Handle = undefined;
    for (&handles, 0..) |*handle, number| handle.* = try studio.play(&.{ .name = "burn", .place = .{ .position = stand(number, 0) } });
    const airs = &studio.renderer.effect_draw.airs;
    studio.renderer.effect_draw.meter.clock.cannot = true;
    studio.run(1);
    try studio.frame(80, 50);
    for (0..4) |_| {
        studio.run(1);
        try studio.frame(80, 50);
        try testing.expectEqual(@as(u32, 4), airs.steps);
    }
    // Three quarters of what they have fits in what effects may take.
    studio.system.budget_ms = budgetFor(0.75 * 4, 4, budget.small_card);
    var steps: u32 = 0;
    for (0..12) |number| {
        studio.run(1);
        try studio.frame(80, 50);
        // (Told in the middle of it, they need a few pictures to fall in.)
        if (number < 4) continue;
        errdefer tell(airs, number);
        steps += airs.steps;
        try testing.expect(airs.steps == 2 or airs.steps == 3);
        try testing.expect(airs.wanted[0].behind() < 1e-3);
        for (airs.wanted[0..4]) |*one| try testing.expect(one.behind() < 1.5 / 60.0);
    }
    // The nearest in each of eight pictures, the three others in four.
    try testing.expectEqual(@as(u32, 8 + 3 * 4), steps);
    // Carried along, further than a cell in each picture, none of them waits.
    for (0..4) |number| {
        for (handles, 0..) |handle, which| _ = studio.system.move(handle, .{ .position = stand(which, 0.15 * @as(f32, @floatFromInt(number + 1))) });
        studio.run(1);
        try studio.frame(80, 50);
        errdefer tell(airs, number);
        for (airs.wanted[0..4]) |*one| try testing.expect(one.behind() < 1e-3);
    }
}

/// What the boxes of picture `number` did, for a test that fails.
fn tell(airs: *const effects_air.Airs, number: usize) void {
    std.debug.print("picture {d}: {d} steps, {d} more cells might have;", .{ number, airs.steps, airs.may_step -| airs.stepped });
    for (airs.wanted[0..airs.wanted_count]) |*one| std.debug.print(" {d:.4} s behind, {d:.2} of it seen;", .{ one.behind(), one.kept.share });
    std.debug.print("\n", .{});
}

fn stand(number: usize, further: f32) [3]f32 {
    const along: f32 = @floatFromInt(number);
    return .{ -2 + 1.2 * along + further, 0, 1 - 0.9 * along };
}

test "effects: fires that come into sight together catch up within what a picture may step, the nearest first" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    try studio.put("burn", quick_fire);
    var handles: [4]effects.Handle = undefined;
    for (&handles, 0..) |*handle, number| handle.* = try studio.play(&.{ .name = "burn", .place = .{ .position = stand(number, 0) } });
    // They burned a while before anyone looked.
    studio.run(75);
    const own = &studio.renderer.effect_draw;
    own.meter.clock.cannot = true;
    // Room for the nearest in every picture and the three others in every
    // second one, not for all of them at once.
    studio.system.budget_ms = budgetFor(3.3, 4, budget.small_card) + withStandIns();
    // What nothing else of a picture takes is the air's, two pictures taken
    // together.
    const card: budget.Rates = .{ .particles = .{ .now = budget.small_card }, .air = .{ .now = budget.small_card } };
    const room = card.cellsIn(studio.system.budget_ms * 1e6 - card.of(&.{ .emitters = world_effects.no_emitters, .lit = 4 * box_cells }));
    var since: [4]usize = @splat(0);
    var before: [4]f32 = @splat(0);
    var most: usize = 0;
    var sum: usize = 0;
    const pictures = for (1..400) |picture| {
        studio.run(1);
        try studio.frame(80, 50);
        try testing.expectEqual(@as(usize, 4), own.airs.wanted_count);
        most = @max(most, own.airs.stepped);
        sum += own.airs.stepped;
        var there: usize = 0;
        for (handles, &since, &before) |handle, *first, *last| {
            const share = own.airs.shareOf(studio.system.id, studio.system.find(handle).?, 0);
            if (share > 0 and first.* == 0) first.* = picture;
            there += @intFromBool(share == 1);
            // Who is there stays.
            try testing.expect(share >= last.*);
            last.* = share;
        }
        if (there == 4) break picture;
    } else return error.NeverThere;
    errdefer std.debug.print("live from {any} on, at most {d} boxes stepped in a picture, all there after {d}, {d} a picture\n", .{ since, @as(f32, @floatFromInt(most)) / box_cells, pictures, @as(f32, @floatFromInt(sum)) / box_cells / @as(f32, @floatFromInt(pictures)) });
    try testing.expect(@as(f32, @floatFromInt(most)) <= room + box_cells);
    try testing.expect(@as(f32, @floatFromInt(sum)) <= room * @as(f32, @floatFromInt(pictures)) + box_cells);
    try testing.expect(since[0] < since[1] and since[1] < since[2] and since[2] < since[3]);
}

test "effects: whatever is drawn beside live fires, a picture stays within its budget" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    try studio.put("burn", quick_fire);
    // Puffs that take more than the whole budget when all of them are drawn.
    try studio.put("cloud",
        \\{"length": 2, "loop": true, "warm": 2,
        \\ "emitters": [{"name": "puffs", "rate": 900, "life": 2, "size": 2.5, "shape": {"kind": "box", "size": [3, 2, 1]}, "speed": 0,
        \\   "offset": [0, 1.2, 0], "color": "#80808010", "lit": 0, "sprite": "soft"}]}
    );
    const own = &studio.renderer.effect_draw;
    own.meter.clock.cannot = true;
    own.halving = .never;
    for (0..4) |number| _ = try studio.play(&.{ .name = "burn", .place = .{ .position = stand(number, 0) } });
    studio.system.budget_ms = budgetFor(2.5, 4, budget.small_card) + withStandIns();
    const all = studio.system.budget_ms * 1e6;
    // What a step of one box takes: as much may one picture take more than
    // the budget when the pictures before it took less.
    const step = own.meter.rates.of(&.{ .cells = budget.small_card * box_cells });
    var cloud: effects.Handle = 0;
    var over: f32 = 0;
    var live_with: usize = 0;
    for (0..200) |number| {
        // Nothing but the fires, then the cloud comes, then it goes.
        if (number == 40) cloud = try studio.play(&.{ .name = "cloud" });
        if (number == 100) {
            live_with = live(&studio);
            _ = studio.system.stop(cloud, .now);
        }
        studio.run(1);
        try studio.frame(80, 50);
        var work = own.base;
        for (own.wishes.items) |*one| work.add(&one.drawn());
        work.cells = @floatFromInt(own.airs.stepped);
        const now = own.meter.rates.of(&work);
        over = @max(over + now - all, 0);
        errdefer std.debug.print("picture {d}: {d} of {d}, {d} too much so far; {d} live, level {d}\n", .{ number, now, all, over, live(&studio), own.meter.level });
        try testing.expect(over <= 1.01 * step);
        try testing.expect(studio.system.costs.ms <= 1.01 * studio.system.budget_ms);
    }
    // The cloud was drawn with less and the fires kept their share of it.
    try testing.expect(live_with >= 1);
    try testing.expectEqual(@as(usize, 4), live(&studio));
}

test "effects: on a slower card than it is held to be, fires and a cloud soon take what they may, on average" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    try studio.put("burn", quick_fire);
    try studio.put("cloud",
        \\{"length": 2, "loop": true, "warm": 2,
        \\ "emitters": [{"name": "puffs", "rate": 900, "life": 2, "size": 2.5, "shape": {"kind": "box", "size": [3, 2, 1]}, "speed": 0,
        \\   "offset": [0, 1.2, 0], "color": "#80808010", "lit": 0, "sprite": "soft"}]}
    );
    const own = &studio.renderer.effect_draw;
    own.meter.clock.cannot = true;
    own.halving = .never;
    for (0..2) |number| _ = try studio.play(&.{ .name = "burn", .place = .{ .position = stand(number, 0) } });
    _ = try studio.play(&.{ .name = "cloud" });
    // Twice as slow as is thought, for air even more; no two pictures take the
    // same; and what one took is known three pictures later.
    const slow = budget.small_card;
    const card: budget.Rates = .{ .drawing = .{ .now = 2 * slow }, .particles = .{ .now = 1.5 * slow }, .air = .{ .now = 2.5 * slow } };
    studio.system.budget_ms = budgetFor(1.5, 2, 2.5 * slow) + 1.5 * withStandIns();
    var random: std.Random.DefaultPrng = .init(11);
    var loads: [3]budget.Load = @splat(.{});
    var taken: [3]f32 = @splat(1);
    var sums: [3]f64 = @splat(0);
    const each = 40;
    for (0..sums.len * each) |number| {
        studio.run(1);
        try studio.frame(80, 50);
        const slot = number % loads.len;
        if (number >= loads.len) {
            var frame: gpu_timings.Frame = .{};
            const load = &loads[slot];
            inline for (.{ "effects", "effects sort", "effects fluid" }, .{ "drawing", "particles", "air" }) |name, kind| {
                var one = card;
                inline for (.{ "drawing", "particles", "air" }) |other| {
                    if (comptime !std.mem.eql(u8, kind, other)) @field(one, other).now = 0;
                }
                frame.add(.of(name), @intFromFloat(taken[slot] * one.of(load)), 0);
            }
            own.meter.learn(load, &frame);
        }
        loads[slot] = own.meter.now.load;
        taken[slot] = 0.75 + 0.5 * random.random().float(f32);
        sums[number / each] += taken[slot] * card.of(&loads[slot]) / 1e6 / each;
    }
    errdefer std.debug.print("{any} ms a picture where {d} is the limit; {d} live\n", .{ sums, studio.system.budget_ms, live(&studio) });
    for (sums[1..]) |mean| try testing.expect(mean <= 1.03 * studio.system.budget_ms and mean > 0.8 * studio.system.budget_ms);
    try testing.expect(live(&studio) > 0);
}

test "effects: seen by two cameras that take turns, each fire is caught up with and handed over to" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    try studio.put("burn", quick_fire);
    // One before each camera and behind the other's back.
    var handles: [2]effects.Handle = undefined;
    for (&handles, [_]f32{ 0, 12 }) |*handle, far| handle.* = try studio.play(&.{ .name = "burn", .place = .{ .position = .{ 0, 0, far } } });
    studio.run(45);
    const airs = &studio.renderer.effect_draw.airs;
    studio.renderer.effect_draw.meter.clock.cannot = true;
    var there: [2]bool = @splat(false);
    for (0..45) |_| {
        studio.run(1);
        for (handles, &there, [_]f32{ -1, 1 }) |handle, *one, way| {
            studio.eye = .lookingAt(math.vec3(0, 1.7, 6), math.vec3(0, 1, 6 + 6 * way));
            try studio.frame(80, 50);
            try testing.expectEqual(@as(usize, 1), live(&studio));
            one.* = airs.shareOf(studio.system.id, studio.system.find(handle).?, 0) == 1;
        }
    }
    try testing.expectEqual([2]bool{ true, true }, there);
}

test "effects: a live fire that was sent away in a slow moment comes back, and nobody sees that it is tried" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    // (Of a smaller one a time says too little: it has 3.375 times the cells.)
    try studio.put("burn", fireOf("36"));
    const cells = 3.375;
    const handle = try studio.play(&.{ .name = "burn" });
    studio.run(60);
    const own = &studio.renderer.effect_draw;
    own.meter.clock.cannot = true;
    // Room for one such box on a middling card, and a little more.
    studio.system.budget_ms = budgetFor(1.2 * cells, cells, 1) + withStandIns();
    const air = &own.meter.rates.air;
    air.* = .{ .measured = 3 };
    for (0..45) |_| try pictureOn(&studio, 1);
    try testing.expectEqual(@as(f32, 1), own.airs.shareOf(studio.system.id, studio.system.find(handle).?, 0));
    // One slow picture is no reason to send it away, several in a row are.
    var slow: usize = 0;
    while (own.airs.shareOf(studio.system.id, studio.system.find(handle).?, 0) > 0) : (slow += 1) try pictureOn(&studio, 28);
    errdefer std.debug.print("sent away after {d} slow pictures\n", .{slow});
    try testing.expect(slow >= 3 and slow <= 9);
    var away: usize = 0;
    while (away == 0 or own.airs.shareOf(studio.system.id, studio.system.find(handle).?, 0) < 1) : (away += 1) {
        if (away > 200) return error.GoneForGood;
        try pictureOn(&studio, 1);
        // Its stand-in is there meanwhile, all of it.
        if (own.airs.trial) try testing.expectEqual(@as(f32, 1), own.meter.level);
    }
    try testing.expect(away > 20);
    // On a card that is as slow for good it is tried, unseen, and given up.
    air.* = .{ .now = 28, .measured = 1 };
    own.meter.retry = .{};
    var ran: usize = 0;
    for (0..50) |_| {
        try pictureOn(&studio, 28);
        ran += own.airs.steps;
        try testing.expectEqual(@as(f32, 0), own.airs.shareOf(studio.system.id, studio.system.find(handle).?, 0));
    }
    errdefer std.debug.print("{d} steps in 50 pictures\n", .{ran});
    try testing.expect(ran >= 1 and ran <= 6);
    try testing.expect(!own.airs.trial);
}

test "effects: what begins while another fire is kept away for want of room has the room there is" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    try studio.put("burn", fire);
    try studio.put("small", quick_fire);
    const own = &studio.renderer.effect_draw;
    own.meter.clock.cannot = true;
    own.meter.rates.air = .{ .now = budget.small_card, .measured = 9 };
    // The large one is eight times the small one.
    studio.system.budget_ms = budgetFor(1.3 * 8, 8, budget.small_card) + withStandIns();
    const large = try studio.play(&.{ .name = "burn" });
    for (0..3) |_| try pictureOn(&studio, budget.small_card);
    try testing.expectEqual(@as(f32, 1), own.airs.shareOf(studio.system.id, studio.system.find(large).?, 0));
    // The player asks for more pictures a second.
    studio.system.budget_ms = budgetFor(0.3 * 8, 8, budget.small_card) + withStandIns();
    for (0..3) |_| try pictureOn(&studio, budget.small_card);
    try testing.expectEqual(@as(usize, 0), live(&studio));
    const small = try studio.play(&.{ .name = "small", .place = .{ .position = .{ 1.5, 0, 0 } } });
    for (0..20) |number| {
        try pictureOn(&studio, budget.small_card);
        errdefer tell(&own.airs, number);
        try testing.expect(own.airs.closed);
        try testing.expectEqual(@as(f32, 1), own.airs.shareOf(studio.system.id, studio.system.find(small).?, 0));
        try testing.expectEqual(@as(f32, 0), own.airs.shareOf(studio.system.id, studio.system.find(large).?, 0));
    }
}

test "effects: a blast that went on out of sight is caught up with before it is seen again" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    try studio.put("blast", blast);
    const handle = try studio.play(&.{ .name = "blast" });
    const airs = &studio.renderer.effect_draw.airs;
    studio.renderer.effect_draw.meter.clock.cannot = true;
    const towards = studio.eye;
    for (0..20) |_| {
        studio.run(1);
        try studio.frame(80, 50);
    }
    try testing.expectEqual(@as(f32, 1), airs.shareOf(studio.system.id, studio.system.find(handle).?, 0));
    // The player looks the other way for more than a second.
    studio.eye = .lookingAt(math.vec3(0, 1.7, 5.2), math.vec3(0, 1, 12));
    for (0..70) |_| {
        studio.run(1);
        try studio.frame(80, 50);
        try testing.expectEqual(@as(usize, 0), live(&studio));
    }
    studio.eye = towards;
    var hidden: usize = 0;
    var share: f32 = 0;
    for (0..60) |number| {
        studio.run(1);
        try studio.frame(80, 50);
        share = airs.shareOf(studio.system.id, studio.system.find(handle).?, 0);
        errdefer std.debug.print("picture {d}: {d} of it is seen, {d} s behind\n", .{ number, share, airs.wanted[0].behind() });
        if (share > 0) try testing.expect(airs.wanted[0].behind() < 0.05) else hidden += 1;
    }
    try testing.expectEqual(@as(f32, 1), share);
    try testing.expect(hidden > 5);
}

test "effects: a fire nothing stands in for is live though there is no room for it, when it is the only one" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    try studio.put("bare",
        \\{"length": 2, "loop": true, "fluids": [{"name": "flames", "size": [1.6, 2.4, 1.6], "cells": 24,
        \\   "pours": [{"radius": 0.3, "fuel": 14, "ragged": 1.2, "rags": 0.2, "flicker": 6}], "lift": 14, "cooling": 5, "color": "#444444"}]}
    );
    studio.system.budget_ms = budgetFor(0.2, 0, budget.small_card);
    studio.renderer.effect_draw.meter.clock.cannot = true;
    _ = try studio.play(&.{ .name = "bare" });
    for (0..60) |_| {
        studio.run(1);
        try studio.frame(160, 100);
        try testing.expectEqual(@as(usize, 1), live(&studio));
    }
    const pixels = try studio.seen(320, 200);
    defer allocator.free(pixels);
    errdefer std.debug.print("{d} red\n", .{reds(pixels)});
    try testing.expect(reds(pixels) > 300);
}

test "effects: a live fire that is told to stop burns out, and is gone" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    const dark = try studio.picture(320, 200);
    defer allocator.free(dark);
    try studio.put("burn", fire);
    const handle = try studio.play(&.{ .name = "burn" });
    studio.run(90);
    const burning = try studio.picture(320, 200);
    defer allocator.free(burning);
    _ = studio.system.stop(handle, .let_go);
    studio.run(60);
    const dying = try studio.picture(320, 200);
    defer allocator.free(dying);
    errdefer std.debug.print("burning {d}, dying {d}\n", .{ reds(burning), reds(dying) });
    try testing.expect(reds(burning) > 300 and reds(dying) < reds(burning) / 4);
    try reference_picture.expectNotSame(dark, dying);
    studio.run(200);
    const after = try studio.picture(320, 200);
    defer allocator.free(after);
    try reference_picture.expectSame(dark, after);
}

test "effects: a flat fire turns to the camera wherever it is seen from, and one is seen from inside its box" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    try studio.put("card",
        \\{"length": 2, "loop": true, "fluids": [{"name": "flames", "size": [1.6, 2.4, 1.6], "cells": 96, "flat": true,
        \\   "pours": [{"radius": 0.3, "fuel": 14, "ragged": 1.2, "rags": 0.2, "flicker": 6}], "lift": 14, "cooling": 5, "color": "#444444"}]}
    );
    const card = try studio.play(&.{ .name = "card" });
    studio.run(90);
    for ([_][3]f32{ .{ 0, 1.7, 5.2 }, .{ 5.2, 1.7, 0 }, .{ -3.5, 1.7, 3.5 } }) |eye| {
        studio.eye = .lookingAt(math.vec3(eye[0], eye[1], eye[2]), math.vec3(0, 1, 0));
        const pixels = try studio.picture(320, 200);
        defer allocator.free(pixels);
        errdefer std.debug.print("from {any}: {d} red\n", .{ eye, reds(pixels) });
        try testing.expect(reds(pixels) > 300);
    }
    _ = studio.system.stop(card, .now);
    try studio.put("burn", fire);
    _ = try studio.play(&.{ .name = "burn" });
    studio.run(90);
    studio.eye = .lookingAt(math.vec3(0, 0.6, 0.5), math.vec3(0, 0.8, 0));
    const inside = try studio.picture(320, 200);
    defer allocator.free(inside);
    try testing.expect(reds(inside) > 320 * 200 / 6);
}

/// A ready effect with nothing left of it but its live fire and what stands in
/// for that, or only the latter. Allocated in `arena`.
fn bareOf(arena: std.mem.Allocator, name: []const u8, with_box: bool) ![]const u8 {
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, ready.find(name).?.text, .{});
    const fluid = &root.object.get("fluids").?.array.items[0];
    const instead = fluid.object.get("instead").?.string;
    // A little coarser: a graphics card made of software is slow.
    try fluid.object.put(arena, "cells", .{ .integer = 72 });
    var emitters: std.json.Array = .init(arena);
    for (root.object.get("emitters").?.array.items) |emitter| {
        if (std.mem.eql(u8, emitter.object.get("name").?.string, instead)) try emitters.append(emitter);
    }
    var out: std.json.ObjectMap = .empty;
    for ([_][]const u8{ "length", "loop" }) |key| if (root.object.get(key)) |value| try out.put(arena, key, value);
    // As long as it takes to be as high as it gets.
    if (root.object.get("warm") != null) try out.put(arena, "warm", .{ .float = 2.4 });
    try out.put(arena, "emitters", .{ .array = emitters });
    if (with_box) try out.put(arena, "fluids", root.object.get("fluids").?);
    return std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = out }, .{});
}

/// What an effect adds to a picture: how much, from which row to which, and
/// how red it is rather than white or grey.
const Added = struct {
    sum: f64 = 0,
    top: f64 = 0,
    bottom: f64 = 0,
    red: f64 = 0,

    fn of(pixels: []const u8, bare: []const u8, width: usize) Added {
        var rows: [512]f64 = @splat(0);
        const height = pixels.len / (4 * width);
        var added: Added = .{};
        for (0..height) |row| for (0..width) |column| {
            var off: [3]f64 = undefined;
            const at = (row * width + column) * 4;
            for (&off, pixels[at..][0..3], bare[at..][0..3]) |*one, now, before| one.* = @as(f64, @floatFromInt(now)) - @as(f64, @floatFromInt(before));
            const much = @abs(off[0]) + @abs(off[1]) + @abs(off[2]);
            if (much < 12) continue;
            rows[row] += much;
            added.sum += much;
            added.red += off[0] - off[2];
        };
        added.red /= @max(added.sum, 1);
        var passed: f64 = 0;
        for (rows[0..height], 0..) |much, row| {
            if (passed < 0.03 * added.sum) added.top = @floatFromInt(row);
            if (passed < 0.97 * added.sum) added.bottom = @floatFromInt(row);
            passed += much;
        }
        return added;
    }
};

test "effects: what stands in for live fire and smoke is as large, as thick and as hot" {
    const width = 150;
    const height = 165;
    const Seen = struct { name: []const u8, from: [3]f32, at: f32, light: @import("effects_studio.zig").Light, moments: []const usize };
    var unlike: usize = 0;
    for ([_]Seen{
        .{ .name = "bonfire", .from = .{ 0, 1.6, 4.6 }, .at = 1.2, .light = .night, .moments = &.{ 10, 25 } },
        .{ .name = "plume", .from = .{ 0, 2, 7 }, .at = 2.2, .light = .day, .moments = &.{ 10, 25 } },
        .{ .name = "fuel_blast", .from = .{ 0, 2.6, 11 }, .at = 2.8, .light = .day, .moments = &.{ 48, 88, 138 } },
    }) |seen| {
        var added: [2][3]Added = undefined;
        for (&added, [_]bool{ true, false }) |*all, with_box| {
            var arena: std.heap.ArenaAllocator = .init(allocator);
            defer arena.deinit();
            var studio = try Studio.init(seen.light);
            defer studio.deinit();
            studio.eye = .lookingAt(math.vec3(seen.from[0], seen.from[1], seen.from[2]), math.vec3(0, seen.at, 0));
            const bare = try studio.picture(width, height);
            defer allocator.free(bare);
            try studio.put("bare", try bareOf(arena.allocator(), seen.name, with_box));
            _ = try studio.play(&.{ .name = "bare", .seed = 5 });
            var ran: usize = 0;
            for (seen.moments, all[0..seen.moments.len]) |moment, *one| {
                studio.run(moment - ran);
                ran = moment;
                const pixels = try studio.picture(width, height);
                defer allocator.free(pixels);
                one.* = .of(pixels, bare, width);
                if (with_box) try testing.expectEqual(@as(usize, 1), live(&studio));
            }
        }
        for (seen.moments, added[0][0..seen.moments.len], added[1][0..seen.moments.len]) |moment, box, stand_in| {
            const tall = (stand_in.bottom - stand_in.top) / (box.bottom - box.top);
            const much = stand_in.sum / box.sum;
            // (And on the ground, not above it.)
            if (tall > 0.72 and tall < 1.4 and much > 0.5 and much < 1.65 and @abs(box.red - stand_in.red) < 0.25 and @abs(box.bottom - stand_in.bottom) < 12) continue;
            std.debug.print("{s} after {d} ticks: live {any}, in its place {any}\n", .{ seen.name, moment, box, stand_in });
            unlike += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), unlike);
}

test "effects: pictures of live smoke and fire" {
    var studio = try Studio.init(.day);
    defer studio.deinit();
    if (studio.device.software) {
        std.debug.print("effects: a software adapter takes minutes to draw these, and they are only to be looked at; skipping\n", .{});
        return error.SkipZigTest;
    }
    try studio.put("column",
        \\{"length": 2, "loop": true, "warm": 0, "fluids": [{"name": "smoke", "size": [2.6, 3.9, 2.6], "cells": 96,
        \\   "pours": [{"radius": 0.35, "smoke": 9, "heat": 7, "ragged": 0.8, "rags": 0.2, "flicker": 4}],
        \\   "lift": 7, "cooling": 1.5, "fading": 0.5, "swirl": 7, "stir": 8, "color": "#c8c4be", "thick": 7}]}
    );
    try studio.put("burn", fire);
    _ = try studio.play(&.{ .name = "column", .place = .{ .position = .{ -1.4, 0, 0 } } });
    _ = try studio.play(&.{ .name = "burn", .place = .{ .position = .{ 1.2, 0, 0.6 } } });
    studio.run(60);
    try studio.strip("air_day", 4, 30, 480, 320);
    // What a player sees who turns round to a fire that has burned for a
    // while: its stand-in, and how the live one takes over.
    var turned = try Studio.init(.night);
    defer turned.deinit();
    _ = try turned.play(&.{ .name = "bonfire" });
    turned.run(180);
    const count = 8;
    const sheet = try allocator.alloc(u8, 320 * count * 240 * 4);
    defer allocator.free(sheet);
    for (0..count) |number| {
        for (0..5) |_| {
            turned.run(1);
            try turned.frame(320, 240);
        }
        const pixels = try turned.seen(320, 240);
        defer allocator.free(pixels);
        for (0..240) |row| @memcpy(sheet[(row * count + number) * 320 * 4 ..][0 .. 320 * 4], pixels[row * 320 * 4 ..][0 .. 320 * 4]);
    }
    look_at.save(allocator, "air_turned", sheet, 320 * count, 240);
}
