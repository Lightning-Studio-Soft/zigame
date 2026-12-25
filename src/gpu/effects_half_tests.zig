//! Large soft particles drawn at half the resolution look as they do at the
//! whole one, and what stands in them keeps its edges.
const std = @import("std");
const Studio = @import("effects_studio.zig").Studio;
const effects_screen = @import("effects_screen.zig");
const look_at = @import("../effects/look_at.zig");

const testing = std.testing;
const allocator = testing.allocator;

const width = 960;
const height = 600;

/// Smoke round the pillar and before the wall.
const cloud =
    \\{"length": 3, "loop": true, "warm": 3,
    \\ "emitters": [
    \\  {"name": "puffs", "rate": 40, "life": 3, "size": 3, "shape": {"kind": "box", "size": [4, 2, 2]}, "speed": 0.2,
    \\   "offset": [1, 1, -1.5], "color": "#40352cb0", "lit": 1, "sprite": "smoke", "soft": 0.4}]}
;

/// Two pictures against each other: how far apart they are on average and in
/// the worst place, of 255.
const Apart = struct {
    mean: f64,
    worst: u32,
    /// Pixels further apart than 24 of 255.
    far: u32,
};

fn apart(left: []const u8, right: []const u8) Apart {
    var sum: u64 = 0;
    var worst: u32 = 0;
    var far: u32 = 0;
    var index: usize = 0;
    while (index < left.len) : (index += 4) {
        var most: u32 = 0;
        for (0..3) |channel| most = @max(most, @abs(@as(i32, left[index + channel]) - @as(i32, right[index + channel])));
        sum += most;
        worst = @max(worst, most);
        if (most > 24) far += 1;
    }
    return .{ .mean = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(left.len / 4)), .worst = worst, .far = far };
}

test "effects: smoke at half the resolution looks as it does at the whole, and a pillar in it keeps its edges" {
    var studio = try Studio.init(.day);
    defer studio.deinit();
    const bare = try studio.picture(width, height);
    defer allocator.free(bare);
    try studio.put("cloud", cloud);
    _ = try studio.play(&.{ .name = "cloud" });
    studio.run(30);
    const own = &studio.renderer.effect_draw;
    own.halving = .never;
    const whole = try studio.picture(width, height);
    defer allocator.free(whole);
    try testing.expect(!own.halves);
    own.halving = .always;
    const half = try studio.picture(width, height);
    defer allocator.free(half);
    try testing.expect(own.halves);
    look_at.save(allocator, "half-whole", whole, width, height);
    look_at.save(allocator, "half-half", half, width, height);
    const seen = apart(bare, whole);
    const off = apart(whole, half);
    errdefer std.debug.print("bare {any}\nhalf {any}\n", .{ seen, off });
    // (The smoke is there: the picture is far from the bare one.)
    try testing.expect(seen.mean > 5);
    try testing.expect(off.mean < 0.05 * seen.mean);
    // No line of light or dark along the pillar's edges.
    try testing.expect(off.far < width * height / 2000);
}

/// How much green light there is in a picture, over all of it.
fn greenIn(pixels: []const u8) f64 {
    var sum: f64 = 0;
    var index: usize = 0;
    while (index < pixels.len) : (index += 4) sum += @max(0, @as(f64, @floatFromInt(pixels[index + 1])) - 0.5 * @as(f64, @floatFromInt(@as(u32, pixels[index]) + pixels[index + 2])));
    return sum;
}

test "effects: sparks within smoke at half the resolution are hidden by the smoke before them, as at the whole" {
    var studio = try Studio.init(.night);
    defer studio.deinit();
    const sparks =
        \\{"name": "sparks", "rate": 300, "life": 3, "size": 0.06, "shape": {"kind": "box", "size": [4, 2, 2]}, "speed": 0.2,
        \\ "offset": [0, 1, -1.5], "color": "#20ff20", "glow": 1, "sprite": "dot"}
    ;
    try studio.put("sparks", "{\"length\": 3, \"loop\": true, \"warm\": 3, \"emitters\": [" ++ sparks ++ "]}");
    try studio.put("within", "{\"length\": 3, \"loop\": true, \"warm\": 3, \"emitters\": [" ++ sparks ++
        \\, {"name": "puffs", "rate": 40, "life": 3, "size": 2.4, "shape": {"kind": "box", "size": [4, 2, 2]}, "speed": 0.2,
        \\ "offset": [0, 1, -1.5], "color": "#40352ce0", "lit": 1, "sprite": "smoke", "soft": 0.4}]}
    );
    const own = &studio.renderer.effect_draw;
    const bare = try studio.picture(width, height);
    defer allocator.free(bare);
    var green: [3]f64 = undefined;
    for ([_][]const u8{ "sparks", "within", "within" }, [_][]const u8{ "alone", "whole", "half" }, &green, 0..) |name, shown, *much, turn| {
        const handle = try studio.play(&.{ .name = name, .seed = 7 });
        defer _ = studio.system.stop(handle, .now);
        studio.run(30);
        own.halving = if (turn == 2) .always else .never;
        const pixels = try studio.picture(width, height);
        defer allocator.free(pixels);
        try testing.expectEqual(turn == 2, own.halves);
        look_at.save(allocator, shown, pixels, width, height);
        much.* = greenIn(pixels) - greenIn(bare);
    }
    errdefer std.debug.print("green light: alone {d:.0}, in smoke {d:.0}, in smoke at half the resolution {d:.0}\n", .{ green[0], green[1], green[2] });
    // The smoke hides more than half of them all.
    try testing.expect(green[1] < 0.5 * green[0] and green[1] > 0.02 * green[0]);
    try testing.expect(green[2] < 1.4 * green[1] and green[2] > 0.6 * green[1]);
}

test "effects: large soft particles go to half the resolution by themselves once enough of them lie over each other" {
    var studio = try Studio.init(.day);
    defer studio.deinit();
    try studio.put("cloud", cloud);
    const own = &studio.renderer.effect_draw;
    _ = try studio.play(&.{ .name = "cloud" });
    studio.run(30);
    // Forty puffs of three metres before a wall: worth it.
    for (0..2) |_| try studio.frame(1280, 800);
    try testing.expect(own.halves);
    // Seen from far off each is smaller than its own picture.
    studio.eye = .lookingAt(.{ 0, 6, 60, 0 }, .{ 0, 1, 0, 0 });
    for (0..2) |_| try studio.frame(1280, 800);
    try testing.expect(!own.halves);
}

test "effects: the half of a part of a picture covers all of it" {
    const Rect = effects_screen.Rect;
    const odd: Rect = .{ .left = 3, .top = 5, .width = 8, .height = 4 };
    const half = odd.halved(50, 40);
    try testing.expect(half.left * 2 <= odd.left and half.top * 2 <= odd.top);
    try testing.expect((half.left + half.width) * 2 >= odd.left + odd.width);
    try testing.expect((half.top + half.height) * 2 >= odd.top + odd.height);
    const all: Rect = .{ .left = 0, .top = 0, .width = 99, .height = 79 };
    const small = all.halved(50, 40);
    try testing.expectEqual(@as(u32, 50), small.width);
    try testing.expectEqual(@as(u32, 40), small.height);
}
