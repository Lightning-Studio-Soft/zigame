//! Beams, lightning and the bands blades leave, as a picture shows them: where
//! their file says, as wide as it says, turned to whoever looks, behind what
//! stands before them, and gone when they are over.
const std = @import("std");
const Studio = @import("effects_studio.zig").Studio;
const look_at = @import("../effects/look_at.zig");
const support = @import("render_test_support.zig");
const reference_picture = @import("reference_picture.zig");
const world_renderer = @import("world_renderer.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const zm = @import("zmath");

const testing = std.testing;
const allocator = testing.allocator;
const wide = 320;
const high = 200;

/// Where `place` lies in the picture `eye` takes.
fn pixelOf(eye: *const world_renderer.EntityCamera, place: [3]f32) [2]usize {
    const view_proj = zm.mul(eye.viewMatrix(), eye.projectionMatrix(@as(f32, wide) / high));
    const clip = zm.mul(math.vec4(place[0], place[1], place[2], 1), view_proj);
    const column = (0.5 + 0.5 * clip[0] / clip[3]) * wide;
    const row = (0.5 - 0.5 * clip[1] / clip[3]) * high;
    return .{ @intFromFloat(std.math.clamp(column, 2, wide - 3)), @intFromFloat(std.math.clamp(row, 2, high - 3)) };
}

/// How much greener `pixels` is than `empty` round `place`.
fn greenAt(pixels: []const u8, empty: []const u8, eye: *const world_renderer.EntityCamera, place: [3]f32) f64 {
    const column, const row = pixelOf(eye, place);
    const left: u32 = @intCast(column - 1);
    const top: u32 = @intCast(row - 1);
    return support.meanColor(pixels, wide, left, left + 3, top, top + 3)[1] - support.meanColor(empty, wide, left, left + 3, top, top + 3)[1];
}

/// Which pixels a line lit that were dark before.
fn litBy(pixels: []const u8, empty: []const u8) [wide * high]bool {
    var lit: [wide * high]bool = undefined;
    for (&lit, 0..) |*one, at| one.* = pixels[at * 4 + 1] > empty[at * 4 + 1] +| 24;
    return lit;
}

fn litDown(lit: *const [wide * high]bool, column: usize) usize {
    var count: usize = 0;
    for (0..high) |row| count += @intFromBool(lit[row * wide + column]);
    return count;
}

/// How much of what either lit both did.
fn alike(left: *const [wide * high]bool, right: *const [wide * high]bool) f32 {
    var both: f32 = 0;
    var either: f32 = 0;
    for (left, right) |one, other| {
        if (one and other) both += 1;
        if (one or other) either += 1;
    }
    return both / @max(either, 1);
}

fn ray(comptime width: []const u8, comptime more: []const u8) []const u8 {
    return "{\"length\": 4, \"beams\": [{\"name\": \"ray\", \"toward\": \"place\", \"from\": [-2, 0, 0], \"to\": [2, 0, 0], \"color\": \"#40ff60\", \"glow\": 1, \"width\": " ++ width ++ more ++ "}]}";
}

test "effects: a beam runs from end to end, as wide as its file says, and is turned to whoever looks" {
    var studio = try Studio.init(.none);
    defer studio.deinit();
    try studio.put("thin", ray("0.2", ""));
    try studio.put("thick", ray("0.4", ""));
    // From the front, from above and from below, always six metres off.
    for ([_][3]f32{ .{ 0, 0, 6 }, .{ 0, 4.8, 3.6 }, .{ 0, -4.8, 3.6 } }) |from| {
        studio.eye = .lookingAt(math.vec3(from[0], from[1], from[2]), math.vec3(0, 0, 0));
        const empty = try studio.picture(wide, high);
        defer allocator.free(empty);
        var widths: [2]usize = undefined;
        for ([_][]const u8{ "thin", "thick" }, &widths) |name, *width| {
            const handle = try studio.play(&.{ .name = name });
            defer _ = studio.system.stop(handle, .now);
            studio.run(4);
            const pixels = try studio.picture(wide, high);
            defer allocator.free(pixels);
            const ends = [_]f64{ greenAt(pixels, empty, &studio.eye, .{ -1.85, 0, 0 }), greenAt(pixels, empty, &studio.eye, .{ 1.85, 0, 0 }) };
            // (Its light goes on past each by half its width.)
            const past = [_]f64{ greenAt(pixels, empty, &studio.eye, .{ -2.26, 0, 0 }), greenAt(pixels, empty, &studio.eye, .{ 2.26, 0, 0 }) };
            errdefer std.debug.print("{s} from {any}: ends {any}, past them {any}\n", .{ name, from, ends, past });
            for (ends) |end| try testing.expect(end > 40);
            for (past) |beyond| try testing.expect(beyond < 4);
            width.* = litDown(&litBy(pixels, empty), wide / 2);
        }
        errdefer std.debug.print("from {any}: {any} pixels wide\n", .{ from, widths });
        // Six metres off a fifth of a metre is six or seven pixels.
        try testing.expect(widths[0] >= 4 and widths[0] <= 8);
        try testing.expect(widths[1] >= 2 * widths[0] - 2 and widths[1] <= 2 * widths[0] + 2);
    }
}

test "effects: lightning jumps off its line, keeps its way while a strike lasts and takes another with the next" {
    var studio = try Studio.init(.none);
    defer studio.deinit();
    studio.eye = .lookingAt(math.vec3(0, 0, 6), math.vec3(0, 0, 0));
    const empty = try studio.picture(wide, high);
    defer allocator.free(empty);
    try studio.put("straight", ray("0.1", ""));
    try studio.put("bolt", ray("0.1", ", \"jagged\": 0.3, \"strikes\": 6, \"branches\": 3, \"kinks\": 24"));
    var strays: [2]usize = undefined;
    var ways: [3][wide * high]bool = undefined;
    for ([_][]const u8{ "straight", "bolt" }, &strays) |name, *stray| {
        const handle = try studio.play(&.{ .name = name, .seed = 5 });
        defer _ = studio.system.stop(handle, .now);
        // Twice in one strike, which lasts ten steps, and once in the next.
        for (&ways, [_]usize{ 2, 5, 6 }) |*way, steps| {
            studio.run(steps);
            const pixels = try studio.picture(wide, high);
            defer allocator.free(pixels);
            way.* = litBy(pixels, empty);
            if (way == &ways[0]) look_at.save(allocator, name, pixels, wide, high);
        }
        stray.* = 0;
        for (0..high) |row| {
            if (row + 8 > high / 2 and row < high / 2 + 8) continue;
            for (0..wide) |column| stray.* += @intFromBool(ways[0][row * wide + column]);
        }
    }
    const kept = alike(&ways[0], &ways[1]);
    const changed = alike(&ways[1], &ways[2]);
    errdefer std.debug.print("{any} pixels far from the line; {d} alike in one strike, {d} with the next\n", .{ strays, kept, changed });
    try testing.expectEqual(@as(usize, 0), strays[0]);
    try testing.expect(strays[1] > 60);
    try testing.expect(kept > 0.6 and changed < 0.4);
}

test "effects: a band fills what the blade swept a moment ago, and nothing before it or long behind it" {
    var studio = try Studio.init(.none);
    defer studio.deinit();
    studio.eye = .lookingAt(math.vec3(0, 0, 5), math.vec3(0, 0, 0));
    const empty = try studio.picture(wide, high);
    defer allocator.free(empty);
    try studio.put("sweep",
        \\{"length": 4, "ribbons": [{"name": "band", "from": [0.3, 0, 0], "to": [1.7, 0, 0], "seconds": 0.2, "color": "#40ff60", "glow": 1, "sprite": "beam"}]}
    );
    const blade = try studio.world.createNamedEntity("Blade");
    try studio.world.setComponent(blade, Transform, Transform.ident);
    const handle = try studio.play(&.{ .name = "sweep", .entity = blade });
    // Nine degrees a step, to 180: the band is the last 108 of them.
    for (0..21) |step| {
        const angle = math.toRadians(9 * @as(f32, @floatFromInt(step)));
        try studio.world.setComponent(blade, Transform, .{ .rotation = zm.quatFromNormAxisAngle(math.vec3(0, 0, 1), angle) });
        studio.run(1);
    }
    const pixels = try studio.picture(wide, high);
    defer allocator.free(pixels);
    look_at.save(allocator, "sweep", pixels, wide, high);
    var swept: [3]f64 = undefined;
    var dark: [3]f64 = undefined;
    for ([_]f32{ 170, 140, 110 }, &swept) |angle, *green| green.* = greenAt(pixels, empty, &studio.eye, .{ @cos(math.toRadians(angle)), @sin(math.toRadians(angle)), 0 });
    for ([_]f32{ 200, 270, 40 }, &dark) |angle, *green| green.* = greenAt(pixels, empty, &studio.eye, .{ @cos(math.toRadians(angle)), @sin(math.toRadians(angle)), 0 });
    errdefer std.debug.print("swept {any}, elsewhere {any}\n", .{ swept, dark });
    for (swept) |green| try testing.expect(green > 40);
    for (dark) |green| try testing.expect(green < 4);
    // The blade stands still: what is behind it fades, and nothing is left.
    _ = studio.system.stop(handle, .let_go);
    studio.run(20);
    const after = try studio.picture(wide, high);
    defer allocator.free(after);
    try reference_picture.expectSame(empty, after);
}

test "effects: a beam behind smoke shines through it as far as the smoke lets it, and one before the smoke is as bright as ever" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    try studio.put("smoke",
        \\{"length": 3, "loop": true, "warm": 3, "emitters": [
        \\  {"name": "puffs", "rate": 40, "life": 3, "size": 1.6, "shape": {"kind": "box", "size": [2, 1, 0.6]}, "speed": 0.05,
        \\   "offset": [0, 1, 0], "color": "#404040e0", "lit": 1, "sprite": "smoke"}]}
    );
    const beam = "{\"length\": 9, \"beams\": [{\"name\": \"ray\", \"toward\": \"place\", \"color\": \"#40ff60\", \"glow\": 1, \"width\": 0.3, ";
    try studio.put("behind", beam ++ "\"from\": [-2, 1, -2.5], \"to\": [2, 1, -2.5]}]}");
    try studio.put("before", beam ++ "\"from\": [-2, 1, 2], \"to\": [2, 1, 2]}]}");
    // For each beam: how green it is without the smoke and with it.
    var green: [2][2]f64 = undefined;
    for ([_][]const u8{ "behind", "before" }, [_][3]f32{ .{ 0, 1, -2.5 }, .{ 0, 1, 2 } }, &green) |name, place, *both| {
        for (both, [_]bool{ false, true }) |*much, smoky| {
            const smoke = if (smoky) try studio.play(&.{ .name = "smoke", .seed = 3 }) else null;
            defer if (smoke) |handle| {
                _ = studio.system.stop(handle, .now);
            };
            studio.run(20);
            const empty = try studio.picture(wide, high);
            defer allocator.free(empty);
            const handle = try studio.play(&.{ .name = name });
            defer _ = studio.system.stop(handle, .now);
            studio.run(1);
            const pixels = try studio.picture(wide, high);
            defer allocator.free(pixels);
            if (smoky) look_at.save(allocator, name, pixels, wide, high);
            much.* = greenAt(pixels, empty, &studio.eye, place);
        }
    }
    errdefer std.debug.print("behind the smoke {any}, before it {any}\n", .{ green[0], green[1] });
    try testing.expect(green[0][0] > 40 and green[0][1] < 0.4 * green[0][0]);
    try testing.expect(green[1][1] > 0.8 * green[1][0]);
}

test "effects: a beam is hidden by what stands before it, and a soft one fades into the wall it meets" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    const empty = try studio.picture(wide, high);
    defer allocator.free(empty);
    // Behind the pillar and into the wall, whose face is 3.8 metres back.
    const across = "{\"length\": 4, \"beams\": [{\"name\": \"ray\", \"toward\": \"place\", \"from\": [0.4, 1, -2.8], \"to\": [4.6, 1, -2.8], \"color\": \"#40ff60\", \"glow\": 1, \"width\": 0.3}]}";
    const into = "{\"length\": 4, \"beams\": [{\"name\": \"ray\", \"toward\": \"place\", \"from\": [-1.5, 1, -1], \"to\": [-1.5, 1, -4.4], \"color\": \"#40ff60\", \"glow\": 1, \"width\": 0.3";
    try studio.put("across", across);
    try studio.put("hard", into ++ "}]}");
    try studio.put("soft", into ++ ", \"soft\": 1.2}]}");
    var last: [2]f64 = undefined;
    var first: [2]f64 = undefined;
    for ([_][]const u8{ "hard", "soft" }, &first, &last) |name, *near, *far| {
        const handle = try studio.play(&.{ .name = name });
        defer _ = studio.system.stop(handle, .now);
        studio.run(4);
        const pixels = try studio.picture(wide, high);
        defer allocator.free(pixels);
        near.* = greenAt(pixels, empty, &studio.eye, .{ -1.5, 1, -1.4 });
        far.* = greenAt(pixels, empty, &studio.eye, .{ -1.5, 1, -3.7 });
    }
    errdefer std.debug.print("near its start {any}, at the wall {any}\n", .{ first, last });
    try testing.expect(last[0] > 40 and last[1] < 0.5 * last[0]);
    try testing.expect(first[1] > 0.8 * first[0]);
    _ = try studio.play(&.{ .name = "across" });
    studio.run(4);
    const pixels = try studio.picture(wide, high);
    defer allocator.free(pixels);
    look_at.save(allocator, "behind", pixels, wide, high);
    const hidden = greenAt(pixels, empty, &studio.eye, .{ 2.6, 1, -1.15 });
    const seen = greenAt(pixels, empty, &studio.eye, .{ 1, 1, -2.8 });
    errdefer std.debug.print("before the pillar {d}, beside it {d}\n", .{ hidden, seen });
    try testing.expect(@abs(hidden) < 0.5 and seen > 40);
}

test "effects: a ray is seen where it crosses the picture though both its ends are out of it, and so is what was left on the way" {
    var studio = try Studio.init(.none);
    defer studio.deinit();
    studio.eye = .lookingAt(math.vec3(0, 0, 6), math.vec3(0, 0, 0));
    const empty = try studio.picture(wide, high);
    defer allocator.free(empty);
    try studio.put("ray", "{\"length\": 4, \"beams\": [{\"name\": \"ray\", \"color\": \"#40ff60\", \"glow\": 1, \"width\": 0.3}]}");
    try studio.put("smoke", "{\"length\": 4, \"emitters\": [{\"name\": \"smoke\", \"per_metre\": 4, \"life\": 3, \"speed\": 0, \"size\": 1, \"sprite\": \"soft\", \"color\": \"#40ff60\"}]}");
    const shot = try studio.play(&.{ .name = "ray", .place = .{ .position = .{ -20, 0, 0 } }, .target = .{ .place = .{ 20, 0, 0 } } });
    studio.run(4);
    const crossed = try studio.picture(wide, high);
    defer allocator.free(crossed);
    _ = studio.system.stop(shot, .now);
    // It flies through the picture in half a second, and out of it.
    const flown = try studio.play(&.{ .name = "smoke", .place = .{ .position = .{ -8, 0, 0 } } });
    for (0..90) |tick| {
        _ = studio.system.move(flown, .{ .position = .{ -8 + 0.3 * @as(f32, @floatFromInt(tick)), 0, 0 } });
        studio.run(1);
    }
    const left = try studio.picture(wide, high);
    defer allocator.free(left);
    const lit = [_]f64{ greenAt(crossed, empty, &studio.eye, .{ 0, 0, 0 }), greenAt(left, empty, &studio.eye, .{ 0, 0, 0 }), greenAt(left, empty, &studio.eye, .{ -2, 0, 0 }) };
    errdefer std.debug.print("the ray, the smoke in the middle and to its left: {any}\n", .{lit});
    for (lit) |much| try testing.expect(much > 40);
}

/// How light the pixel at `column` and `row` of `pixels` is over that of
/// `empty`, of 255.
fn lighterAt(pixels: []const u8, empty: []const u8, column: usize, row: usize) i32 {
    const at = (row * wide + column) * 4;
    var sum: i32 = 0;
    for (pixels[at..][0..3], empty[at..][0..3]) |now, was| sum += @as(i32, now) - was;
    return @divTrunc(sum, 3);
}

/// The largest step from one column to the next, or from one row to the next,
/// that a fortieth of the lines have at least: the line something ends in.
fn stepsIn(pixels: []const u8, empty: []const u8) [2]i32 {
    var out: [2]i32 = undefined;
    for (&out, [_]bool{ true, false }) |*step, sideways| {
        const lines: usize = if (sideways) high else wide;
        const long: usize = if (sideways) wide else high;
        var worst: [wide]i32 = @splat(0);
        for (worst[0..lines], 0..) |*most, line| {
            var before: i32 = 0;
            for (0..long) |place| {
                const now = if (sideways) lighterAt(pixels, empty, place, line) else lighterAt(pixels, empty, line, place);
                if (place > 0) most.* = @max(most.*, @as(i32, @intCast(@abs(now - before))));
                before = now;
            }
        }
        std.mem.sort(i32, worst[0..lines], {}, std.sort.desc(i32));
        step.* = worst[lines / 40];
    }
    return out;
}

test "effects: a beam, a trail and a band of light end round, with a floor and without; a picture of its own is seen to its end" {
    const Case = struct { name: []const u8, light: @import("effects_studio.zig").Light = .none, eye: [3]f32 = .{ 0, 0, 3.2 }, part: []const u8, moves: bool = false };
    const cases = [_]Case{
        .{ .name = "ray", .part = "\"beams\": [{\"name\": \"one\", \"toward\": \"place\", \"from\": [-0.7, 0, 0], \"to\": [0.7, 0, 0], \"color\": \"#40ff60\", \"glow\": 6, \"width\": 1}]" },
        .{ .name = "thin", .part = "\"beams\": [{\"name\": \"one\", \"toward\": \"place\", \"from\": [-0.7, 0, 0], \"to\": [0.7, 0, 0], \"color\": \"#40ff60\", \"glow\": 1.5, \"width\": 0.7}]" },
        .{ .name = "leaning", .eye = .{ 1.2, 0.7, 3 }, .part = "\"beams\": [{\"name\": \"one\", \"toward\": \"place\", \"from\": [-0.5, -0.3, 0.6], \"to\": [0.5, 0.3, -0.6], \"color\": \"#40ff60\", \"glow\": 3, \"width\": 1}]" },
        .{ .name = "at-us", .eye = .{ 0.05, 0.03, 3.2 }, .part = "\"beams\": [{\"name\": \"one\", \"toward\": \"place\", \"from\": [0, 0, -1], \"to\": [0, 0, 1], \"color\": \"#40ff60\", \"glow\": 1.5, \"width\": 1}]" },
        .{ .name = "rope", .part = "\"beams\": [{\"name\": \"one\", \"toward\": \"place\", \"from\": [-0.7, 0.2, 0], \"to\": [0.7, 0.2, 0], \"color\": \"#ffffff\", \"glow\": 1, \"blend\": \"alpha\", \"sag\": 0.3, \"width\": 0.8}]" },
        .{ .name = "floor", .light = .night, .eye = .{ 0, 1.4, 3 }, .part = "\"beams\": [{\"name\": \"one\", \"toward\": \"place\", \"from\": [-0.7, 0.04, 0], \"to\": [0.7, 0.04, 0], \"color\": \"#40ff60\", \"glow\": 6, \"width\": 1}]" },
        .{ .name = "into-floor", .light = .night, .eye = .{ 0, 1, 3 }, .part = "\"beams\": [{\"name\": \"one\", \"toward\": \"place\", \"from\": [-0.5, 0.9, 0], \"to\": [0.4, 0, 0], \"color\": \"#40ff60\", \"glow\": 4, \"width\": 1}]" },
        .{ .name = "trail", .part = "\"emitters\": [{\"name\": \"one\", \"burst\": 1, \"life\": 9, \"direction\": [1, 0, 0], \"speed\": 2, \"offset\": [-1, 0, 0], \"draw\": \"trail\", \"trail\": 0.5, \"sprite\": \"soft\", \"size\": 1, \"color\": \"#40ff60\", \"glow\": 2, \"blend\": \"additive\"}]" },
        .{ .name = "band", .moves = true, .part = "\"ribbons\": [{\"name\": \"one\", \"from\": [0, -0.5, 0], \"to\": [0, 0.5, 0], \"seconds\": 2, \"lasts\": 0.3, \"sprite\": \"beam\", \"color\": \"#40ff60\", \"glow\": 2}]" },
    };
    var bad: usize = 0;
    for (&cases) |*case| for ([_]bool{ false, true }) |half| {
        var studio = try Studio.init(case.light);
        defer studio.deinit();
        studio.eye = .lookingAt(math.vec3(case.eye[0], case.eye[1], case.eye[2]), math.vec3(0, 0, 0));
        studio.renderer.effect_draw.halving = if (half) .always else .never;
        const empty = try studio.picture(wide, high);
        defer allocator.free(empty);
        var text: [512]u8 = undefined;
        try studio.put("one", try std.fmt.bufPrint(&text, "{{\"length\": 9, {s}}}", .{case.part}));
        const handle = try studio.play(&.{ .name = "one", .seed = 3 });
        for (0..30) |tick| {
            if (case.moves) _ = studio.system.move(handle, .{ .position = .{ @min(@as(f32, @floatFromInt(tick)), 18) / 14 - 0.7, 0, 0 } });
            studio.run(1);
        }
        const pixels = try studio.picture(wide, high);
        defer allocator.free(pixels);
        var name: [64]u8 = undefined;
        look_at.save(allocator, try std.fmt.bufPrint(&name, "end-{s}{s}", .{ case.name, if (half) "-half" else "" }), pixels, wide, high);
        const steps = stepsIn(pixels, empty);
        var most: i32 = 0;
        for (0..high) |row| for (0..wide) |column| {
            most = @max(most, lighterAt(pixels, empty, column, row));
        };
        std.debug.print("the end of a {s}{s}: a step of {d} sideways, {d} up and down; at most {d} lighter\n", .{ case.name, if (half) " at half the resolution" else "", steps[0], steps[1], most });
        if (most < 90 or steps[0] > 40 or steps[1] > 40) bad += 1;
    };
    try testing.expectEqual(@as(usize, 0), bad);
    // One with another picture is as long as its file says, and one of light by
    // half its width longer at each end.
    var studio = try Studio.init(.none);
    defer studio.deinit();
    studio.eye = .lookingAt(math.vec3(0, 0, 6), math.vec3(0, 0, 0));
    const empty = try studio.picture(wide, high);
    defer allocator.free(empty);
    for ([_][]const u8{ ray("1.2", ""), ray("1.2", ", \"sprite\": \"slash\"") }, [_][]const u8{ "light", "slash" }, [_]bool{ true, false }) |file, name, goes_on| {
        try studio.put(name, file);
        const handle = try studio.play(&.{ .name = name });
        defer _ = studio.system.stop(handle, .now);
        studio.run(4);
        const pixels = try studio.picture(wide, high);
        defer allocator.free(pixels);
        var past: [2]usize = @splat(0);
        for ([_]f32{ 0.05, 0.65 }, &past) |out, *lit| {
            const left = pixelOf(&studio.eye, .{ -2 - out, 0, 0 })[0];
            const right = pixelOf(&studio.eye, .{ 2 + out, 0, 0 })[0];
            for (0..high) |row| for (0..wide) |column| {
                if ((column < left or column > right) and lighterAt(pixels, empty, column, row) > 8) lit.* += 1;
            };
        }
        errdefer std.debug.print("{s}: {any} pixels lit past the end, and past half its width beyond that\n", .{ name, past });
        try testing.expect(if (goes_on) past[0] > 60 else past[0] == 0);
        try testing.expectEqual(@as(usize, 0), past[1]);
    }
}

test "effects: what passes the camera is seen as far as the camera: a beam, a trail and a spark drawn long" {
    const Case = struct { name: []const u8, eye: [3]f32 = .{ 0, 0, 0 }, toward: [3]f32 = .{ 0, 0, -1 }, flat: bool = false, ticks: usize = 4, part: []const u8 };
    const cases = [_]Case{
        // From behind the camera, close by it and into the picture.
        .{ .name = "along", .eye = .{ 0.12, 0.2, 0 }, .part = "\"beams\": [{\"name\": \"one\", \"toward\": \"place\", \"from\": [0, 0, 3], \"to\": [0, 0, -7], \"kinks\": 1, \"color\": \"#40ff60\", \"glow\": 1.5, \"width\": 0.5" },
        .{ .name = "along-in-pieces", .eye = .{ 0.12, 0.2, 0 }, .part = "\"beams\": [{\"name\": \"one\", \"toward\": \"place\", \"from\": [0, 0, 3], \"to\": [0, 0, -7], \"color\": \"#40ff60\", \"glow\": 1.5, \"width\": 0.5" },
        // Its end is before the camera, but nearer than it is wide.
        .{ .name = "from-the-hand", .part = "\"beams\": [{\"name\": \"one\", \"toward\": \"place\", \"from\": [0.2, -0.2, -0.25], \"to\": [0, 0, -7], \"kinks\": 1, \"color\": \"#40ff60\", \"glow\": 1.5, \"width\": 0.9" },
        .{ .name = "across", .part = "\"beams\": [{\"name\": \"one\", \"toward\": \"place\", \"from\": [-1.2, 0, 1], \"to\": [1.5, 0.2, -4], \"kinks\": 1, \"color\": \"#40ff60\", \"glow\": 1.5, \"width\": 0.4" },
        .{ .name = "no-perspective", .flat = true, .toward = .{ 0.4, -0.3, -1 }, .part = "\"beams\": [{\"name\": \"one\", \"toward\": \"place\", \"from\": [0.3, 0, 3], \"to\": [0, 0, -7], \"kinks\": 1, \"color\": \"#40ff60\", \"glow\": 1.5, \"width\": 0.5" },
        .{ .name = "trail", .ticks = 60, .part = "\"emitters\": [{\"name\": \"one\", \"burst\": 1, \"life\": 9, \"direction\": [0, 0, 1], \"speed\": 6, \"offset\": [0.15, 0.1, -5], \"draw\": \"trail\", \"trail\": 0.9, \"sprite\": \"soft\", \"size\": 0.4, \"color\": \"#40ff60\", \"glow\": 1.5, \"blend\": \"additive\"" },
        // (So near it is faint: it takes a bright one to see it.)
        .{ .name = "spark", .part = "\"emitters\": [{\"name\": \"one\", \"burst\": 1, \"life\": 9, \"direction\": [0, 0, -1], \"speed\": 0.6, \"stretch\": 10, \"offset\": [0.35, 0.2, -5], \"sprite\": \"soft\", \"size\": 0.8, \"color\": \"#40ff60\", \"glow\": 40, \"blend\": \"additive\"" },
    };
    var bad: usize = 0;
    for (&cases) |*case| for ([_]bool{ false, true }) |half| {
        var studio = try Studio.init(.none);
        defer studio.deinit();
        try Studio.block(&studio.world, "Wall", .{ 0, 0, -9 }, .{ 30, 30, 0.5 });
        const eye = math.vec3(case.eye[0], case.eye[1], case.eye[2]);
        studio.eye = .lookingAt(eye, eye + math.vec3(case.toward[0], case.toward[1], case.toward[2]));
        if (case.flat) {
            studio.eye.mode = .orthographic;
            studio.eye.ortho_size = 1.5;
        }
        studio.renderer.effect_draw.halving = if (half) .always else .never;
        const empty = try studio.picture(wide, high);
        defer allocator.free(empty);
        // Nothing is in its way, so it is what it is where the walls cut it hard.
        var taken: [2][]u8 = undefined;
        for (&taken, [_][]const u8{ "", ", \"soft\": 0" }) |*pixels, soft| {
            var text: [512]u8 = undefined;
            studio.system.clear();
            try studio.put("one", try std.fmt.bufPrint(&text, "{{\"length\": 9, {s}{s}}}]}}", .{ case.part, soft }));
            _ = try studio.play(&.{ .name = "one", .seed = 3 });
            studio.run(case.ticks);
            pixels.* = try studio.picture(wide, high);
        }
        defer for (taken) |pixels| allocator.free(pixels);
        var name: [64]u8 = undefined;
        look_at.save(allocator, try std.fmt.bufPrint(&name, "past-{s}{s}", .{ case.name, if (half) "-half" else "" }), taken[0], wide, high);
        var lit: usize = 0;
        var other: usize = 0;
        for (0..high) |row| for (0..wide) |column| {
            const hard = lighterAt(taken[1], empty, column, row);
            lit += @intFromBool(hard > 8);
            other += @intFromBool(@abs(lighterAt(taken[0], empty, column, row) - hard) > 2);
        };
        std.debug.print("past the camera, {s}{s}: {d} pixels lit where it is cut hard, {d} other as it is\n", .{ case.name, if (half) " at half the resolution" else "", lit, other });
        if (lit < 500 or other > 0) bad += 1;
    };
    try testing.expectEqual(@as(usize, 0), bad);
}

test "effects: the bright line of a trail that gets narrower lies in its middle all the way" {
    var studio = try Studio.init(.none);
    defer studio.deinit();
    studio.eye = .lookingAt(math.vec3(0, 0, 3.2), math.vec3(0, 0, 0));
    const empty = try studio.picture(wide, high);
    defer allocator.free(empty);
    try studio.put("one", "{\"length\": 9, \"emitters\": [{\"name\": \"one\", \"burst\": 1, \"life\": 9, \"direction\": [1, 0, 0], \"speed\": 6, \"offset\": [-1.2, 0, 0], \"draw\": \"trail\", \"trail\": 0.4, \"sprite\": \"soft\", \"size\": 1.2, \"color\": \"#ffffff\", \"glow\": 0.4, \"blend\": \"additive\"}]}");
    _ = try studio.play(&.{ .name = "one", .seed = 3 });
    studio.run(24);
    const pixels = try studio.picture(wide, high);
    defer allocator.free(pixels);
    look_at.save(allocator, "narrower", pixels, wide, high);
    var most: f32 = 0;
    var held: usize = 0;
    for (0..wide) |column| {
        var light: f32 = 0;
        var weighed: f32 = 0;
        for (0..high) |row| {
            const one: f32 = @floatFromInt(@max(lighterAt(pixels, empty, column, row), 0));
            light += one;
            weighed += one * (@as(f32, @floatFromInt(row)) + 0.5 - high / 2);
        }
        if (light < 200) continue;
        held += 1;
        most = @max(most, @abs(weighed / light));
    }
    std.debug.print("{d} columns, their light at most {d:.2} pixels off the middle\n", .{ held, most });
    try testing.expect(held > 100);
    try testing.expect(most < 0.5);
}

/// Where the middle of a beam at `place` is on the picture, and how many
/// pixels half its width is there.
fn discOf(eye: *const world_renderer.EntityCamera, place: math.Vec, half: f32) [3]f32 {
    const view_proj = zm.mul(eye.viewMatrix(), eye.projectionMatrix(@as(f32, wide) / high));
    var at: [2][2]f32 = undefined;
    for (&at, [_]math.Vec{ place, place + math.normalize3(eye.up) * math.splat3(half) }) |*one, spot| {
        const clip = zm.mul(math.vec4(spot[0], spot[1], spot[2], 1), view_proj);
        one.* = .{ (0.5 + 0.5 * clip[0] / clip[3]) * wide, (0.5 - 0.5 * clip[1] / clip[3]) * high };
    }
    return .{ at[0][0], at[0][1], std.math.hypot(at[1][0] - at[0][0], at[1][1] - at[0][1]) };
}

test "effects: a beam shorter than it is wide, or seen nearly from its end, is as light round it as a long one" {
    // Close by, where the picture of the beam is seen in all its fineness.
    const Case = struct { name: []const u8, eye: [3]f32 = .{ 0, 0, 1.3 }, from: [3]f32, to: [3]f32 };
    const cases = [_]Case{
        .{ .name = "long", .from = .{ -1.2, 0, 0 }, .to = .{ 1.2, 0, 0 } },
        .{ .name = "a-width", .from = .{ -0.5, 0, 0 }, .to = .{ 0.5, 0, 0 } },
        .{ .name = "half-a-width", .from = .{ -0.25, 0, 0 }, .to = .{ 0.25, 0, 0 } },
        .{ .name = "a-fifth", .from = .{ -0.1, 0, 0 }, .to = .{ 0.1, 0, 0 } },
        .{ .name = "a-twentieth", .from = .{ -0.025, 0, 0 }, .to = .{ 0.025, 0, 0 } },
        .{ .name = "a-hundredth", .from = .{ -0.005, 0, 0 }, .to = .{ 0.005, 0, 0 } },
        .{ .name = "a-tenth-far", .eye = .{ 0, 0, 3 }, .from = .{ 0, 0, 0 }, .to = .{ 0.1, 0, 0 } },
        .{ .name = "short-and-turned", .eye = .{ 0, 0, 2 }, .from = .{ -0.1, 0, -0.11 }, .to = .{ 0.1, 0, 0.11 } },
        .{ .name = "from-its-end", .eye = .{ 0.15, 0.1, 2.3 }, .from = .{ 0, 0, -1 }, .to = .{ 0, 0, 1 } },
        .{ .name = "nearly-from-its-end", .eye = .{ 0.45, 0.15, 2.3 }, .from = .{ 0, 0, -1 }, .to = .{ 0, 0, 1 } },
        .{ .name = "from-aside", .eye = .{ 1, 0.2, 2.2 }, .from = .{ 0, 0, -1 }, .to = .{ 0, 0, 1 } },
    };
    // How light the long one is, from its middle (0) to its side.
    var across: [33]f32 = @splat(0);
    var bad: usize = 0;
    for (&cases, 0..) |*case, number| {
        var studio = try Studio.init(.none);
        defer studio.deinit();
        studio.eye = .lookingAt(math.vec3(case.eye[0], case.eye[1], case.eye[2]), math.vec3(0, 0, 0));
        const empty = try studio.picture(wide, high);
        defer allocator.free(empty);
        var text: [512]u8 = undefined;
        try studio.put("one", try std.fmt.bufPrint(&text, "{{\"length\": 9, \"beams\": [{{\"name\": \"one\", \"toward\": \"place\", \"from\": [{d}, {d}, {d}], \"to\": [{d}, {d}, {d}], \"color\": \"#40ff60\", \"glow\": 1.5, \"width\": 1}}]}}", .{ case.from[0], case.from[1], case.from[2], case.to[0], case.to[1], case.to[2] }));
        _ = try studio.play(&.{ .name = "one", .seed = 3 });
        studio.run(4);
        const pixels = try studio.picture(wide, high);
        defer allocator.free(pixels);
        var name: [64]u8 = undefined;
        look_at.save(allocator, try std.fmt.bufPrint(&name, "short-{s}", .{case.name}), pixels, wide, high);
        const from = math.vec3(case.from[0], case.from[1], case.from[2]);
        const to = math.vec3(case.to[0], case.to[1], case.to[2]);
        if (number == 0) {
            const middle = discOf(&studio.eye, math.vec3(0, 0, 0), 0.5);
            for (&across, 0..) |*light, step| {
                const down = middle[1] + middle[2] * @as(f32, @floatFromInt(step)) / 32 - 0.5;
                const row: usize = @intFromFloat(down);
                const part = down - @floor(down);
                // (Its picture is not quite the same all along.)
                for ([_]usize{ 80, 120, 160, 200, 240 }) |column| light.* += ((1 - part) * @as(f32, @floatFromInt(lighterAt(pixels, empty, column, row))) + part * @as(f32, @floatFromInt(lighterAt(pixels, empty, column, row + 1)))) / 5;
            }
        }
        var most: f32 = 0;
        var other: usize = 0;
        var at: [2]usize = .{ 0, 0 };
        // Of one whose far end lies behind the near one, that is all one sees.
        const far_end = discOf(&studio.eye, from, 0.5);
        const near_end = discOf(&studio.eye, to, 0.5);
        const hides = std.math.hypot(near_end[0] - far_end[0], near_end[1] - far_end[1]) + far_end[2] < near_end[2];
        for (0..high) |row| for (0..wide) |column| {
            var rule: f32 = 0;
            for (if (hides) 32 else 0..33) |step| {
                const disc = discOf(&studio.eye, from + (to - from) * math.splat3(@as(f32, @floatFromInt(step)) / 32), 0.5);
                const off = std.math.hypot(@as(f32, @floatFromInt(column)) + 0.5 - disc[0], @as(f32, @floatFromInt(row)) + 0.5 - disc[1]) / disc[2] * 32;
                if (off >= 32) continue;
                const low: usize = @intFromFloat(off);
                rule = @max(rule, across[low] + (across[low + 1] - across[low]) * (off - @floor(off)));
            }
            const apart = @abs(@as(f32, @floatFromInt(lighterAt(pixels, empty, column, row))) - rule);
            other += @intFromBool(apart > 30);
            if (apart > most) {
                most = apart;
                at = .{ column, row };
            }
        };
        std.debug.print("a beam {s}: {d} pixels are other than the rule by more than 30, the most by {d:.0} at {any}; {d:.0} in its middle\n", .{ case.name, other, most, at, across[0] });
        if (other > 0) bad += 1;
    }
    try testing.expect(across[0] > 90);
    try testing.expectEqual(@as(usize, 0), bad);
}

test "effects: a trail is whole up to its head when that has stopped" {
    var studio = try Studio.init(.none);
    defer studio.deinit();
    studio.eye = .lookingAt(math.vec3(0, 0, 3.2), math.vec3(0, 0, 0));
    const empty = try studio.picture(wide, high);
    defer allocator.free(empty);
    try studio.put("one", "{\"length\": 9, \"emitters\": [{\"name\": \"one\", \"burst\": 1, \"life\": 9, \"direction\": [0, -1, 0], \"speed\": 3, \"offset\": [0, 1.6, 0], \"collide\": \"ground\", \"on_hit\": \"stick\", \"draw\": \"trail\", \"trail\": 0.4, \"sprite\": \"soft\", \"size\": 0.7, \"color\": \"#40ff60\", \"glow\": 1.5, \"blend\": \"additive\"}]}");
    _ = try studio.play(&.{ .name = "one", .seed = 3, .place = .{ .position = .{ 0, -0.7, 0 } } });
    var most: [2]f32 = .{ 0, 0 };
    var seen: usize = 0;
    // It lies there after half a second, and its trail is gone two fifths of a
    // second later.
    for (0..56) |tick| {
        studio.run(1);
        if (tick < 24) continue;
        const pixels = try studio.picture(wide, high);
        defer allocator.free(pixels);
        // Down its middle it gets lighter all the way to its head.
        var down: [high]i32 = undefined;
        for (&down, 0..) |*light, row| {
            light.* = 0;
            for (wide / 2 - 3..wide / 2 + 3) |column| light.* = @max(light.*, lighterAt(pixels, empty, column, row));
        }
        var above: i32 = 0;
        var gap: i32 = 0;
        for (0..high) |row| {
            above = @max(above, down[row]);
            gap = @max(gap, @min(above, std.mem.max(i32, down[row..])) - down[row]);
        }
        if (above > 40) seen += 1;
        if (gap > @as(i32, @intFromFloat(most[0]))) {
            most = .{ @floatFromInt(gap), @floatFromInt(tick) };
            look_at.save(allocator, "stuck", pixels, wide, high);
        }
    }
    std.debug.print("{d} pictures of a trail that stops; a gap of at most {d} before its head, at tick {d}\n", .{ seen, most[0], most[1] });
    try testing.expect(seen > 20);
    try testing.expect(most[0] <= 8);
}

test "effects: a beam that turns until it points at the camera does not jump" {
    var studio = try Studio.init(.none);
    defer studio.deinit();
    studio.eye = .lookingAt(math.vec3(0, 0, 2), math.vec3(0, 0, 0));
    var before: ?[]u8 = null;
    defer if (before) |pixels| allocator.free(pixels);
    var most: struct { pixels: usize = 0, degrees: f32 = 0 } = .{};
    for (0..73) |step| {
        const degrees = 72 + 0.25 * @as(f32, @floatFromInt(step));
        const aside = 0.5 * @cos(std.math.degreesToRadians(degrees));
        const ahead = 0.5 * @sin(std.math.degreesToRadians(degrees));
        studio.system.clear();
        var text: [512]u8 = undefined;
        try studio.put("one", try std.fmt.bufPrint(&text, "{{\"length\": 9, \"beams\": [{{\"name\": \"one\", \"toward\": \"place\", \"from\": [{d:.6}, 0, {d:.6}], \"to\": [{d:.6}, 0, {d:.6}], \"color\": \"#40ff60\", \"glow\": 1.5, \"width\": 0.6}}]}}", .{ -aside, -ahead, aside, ahead }));
        _ = try studio.play(&.{ .name = "one", .seed = 3 });
        studio.run(4);
        const pixels = try studio.picture(wide, high);
        if (before) |last| {
            var changed: usize = 0;
            for (0..high) |row| for (0..wide) |column| {
                changed += @intFromBool(@abs(lighterAt(pixels, last, column, row)) > 24);
            };
            if (changed > most.pixels) most = .{ .pixels = changed, .degrees = degrees };
            allocator.free(last);
        }
        before = pixels;
    }
    errdefer std.debug.print("{d} pixels change by more than 24 in a quarter of a degree, at {d}\n", .{ most.pixels, most.degrees });
    try testing.expect(most.pixels <= 20);
}

test "effects: a band of light that stops goes bit by bit" {
    const Ends = enum { over, let_go };
    var bad: usize = 0;
    for (std.enums.values(Ends)) |ends| {
        var studio = try Studio.init(.none);
        defer studio.deinit();
        studio.eye = .lookingAt(math.vec3(0, 0, 3.2), math.vec3(0, 0, 0));
        const empty = try studio.picture(wide, high);
        defer allocator.free(empty);
        // The path of a blade: twice as long as it is wide.
        const band = "{\"length\": 9, \"ribbons\": [{\"name\": \"one\", \"from\": [0, -0.4, 0], \"to\": [0, 0.4, 0], \"seconds\": 0.4, \"sprite\": \"beam\", \"color\": \"#40ff60\", \"glow\": 1.5";
        try studio.put("one", if (ends == .over) band ++ ", \"lasts\": 0.5}]}" else band ++ "}]}");
        const handle = try studio.play(&.{ .name = "one", .seed = 3 });
        var before: f32 = 0;
        var whole: f32 = 0;
        var most: [2]f32 = .{ 0, 0 };
        for (0..60) |tick| {
            // At half a second it has stopped.
            _ = studio.system.move(handle, .{ .position = .{ 0.07 * @as(f32, @floatFromInt(tick)) - 1.6, 0, 0 } });
            if (tick == 30 and ends == .let_go) _ = studio.system.stop(handle, .let_go);
            studio.run(1);
            if (tick < 26) continue;
            const pixels = try studio.picture(wide, high);
            defer allocator.free(pixels);
            var light: f32 = 0;
            for (0..high) |row| for (0..wide) |column| {
                light += @floatFromInt(lighterAt(pixels, empty, column, row));
            };
            if (tick == 26) whole = light else if (@abs(before - light) / whole > most[0]) most = .{ @abs(before - light) / whole, @floatFromInt(tick) };
            before = light;
        }
        std.debug.print("a band that stops ({t}): {d:.0} light, at most {d:.3} of it goes at once, at tick {d}; {d:.3} is left\n", .{ ends, whole, most[0], most[1], before / whole });
        // (One that is let go fades as a whole meanwhile.)
        if (whole < 20_000 or most[0] > 0.12 or before > 0.01 * whole) bad += 1;
    }
    try testing.expectEqual(@as(usize, 0), bad);
}
