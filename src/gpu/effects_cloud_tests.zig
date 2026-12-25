//! A cloud of smoke shades itself: what is behind it, seen from the sun, gets
//! less of the sun; a puff alone and a thin haze get all of it.
const std = @import("std");
const Studio = @import("effects_studio.zig").Studio;
const support = @import("render_test_support.zig");
const reference_picture = @import("reference_picture.zig");
const math = @import("../math/vec.zig");

const testing = std.testing;
const allocator = testing.allocator;

/// How bright the picture is over the square of 12 pixels round a place that
/// is `right` and `up` metres from the middle of the cloud.
fn brightAt(pixels: []const u8, scale: f32, right: f32, up: f32) f32 {
    const column: u32 = @intFromFloat(160 + right * scale);
    const row: u32 = @intFromFloat(120 - up * scale);
    const mean = support.meanColor(pixels, 320, column - 6, column + 6, row - 6, row + 6);
    return @floatCast((mean[0] + mean[1] + mean[2]) / 3);
}

/// The sun side and the far side of what `text` has in the air after a while.
fn sides(text: []const u8, out: f32) ![2]f32 {
    var studio = try Studio.init(.day);
    defer studio.deinit();
    studio.eye = .lookingAt(math.vec3(0, 2, 6), math.vec3(0, 2, 0));
    try studio.put("cloud", text);
    _ = try studio.play(&.{ .name = "cloud", .place = .{ .position = .{ 0, 2, 0 } } });
    studio.run(6);
    const pixels = try studio.picture(320, 240);
    defer allocator.free(pixels);
    const scale = 240.0 / (2.0 * 6.0 * @tan(0.5 * studio.eye.fov_y));
    // The studio's sun comes from the right, from above and from behind the
    // camera.
    return .{ brightAt(pixels, scale, 0.75 * out, 0.65 * out), brightAt(pixels, scale, -0.75 * out, -0.65 * out) };
}

test "effects: a cloud of smoke is darker on the side away from the sun" {
    const thick = try sides(
        \\{"length": 10, "emitters": [{"name": "smoke", "burst": 160, "life": 10, "shape": {"kind": "sphere", "radius": 0.9}, "speed": 0,
        \\  "size": 0.8, "sprite": "soft", "color": "#d0d0d0c0", "lit": 1}]}
    , 0.8);
    errdefer std.debug.print("a thick cloud: {any}\n", .{thick});
    try testing.expect(thick[0] > 1.12 * thick[1]);
    // It is no black hole: what the sun gives the rest of it is passed on.
    try testing.expect(thick[1] > 25);
}

test "effects: a puff alone is as bright on both sides, and so is a thin haze" {
    const alone = try sides(
        \\{"length": 10, "emitters": [{"name": "smoke", "burst": 1, "life": 10, "speed": 0, "size": 3.4, "sprite": "soft", "color": "#d0d0d0", "lit": 1}]}
    , 0.8);
    errdefer std.debug.print("alone: {any}\n", .{alone});
    try testing.expectApproxEqAbs(alone[0], alone[1], 9);
    const thin = try sides(
        \\{"length": 10, "emitters": [{"name": "smoke", "burst": 160, "life": 10, "shape": {"kind": "sphere", "radius": 0.9}, "speed": 0,
        \\  "size": 0.8, "sprite": "soft", "color": "#d0d0d003", "lit": 1}]}
    , 0.8);
    errdefer std.debug.print("a haze: {any}\n", .{thin});
    try testing.expectApproxEqAbs(thin[0], thin[1], 9);
}

/// The studio's picture of `text` after a while.
fn pictureOf(text: []const u8) ![]u8 {
    var studio = try Studio.init(.day);
    defer studio.deinit();
    studio.eye = .lookingAt(math.vec3(0, 2, 6), math.vec3(0, 2, 0));
    try studio.put("cloud", text);
    _ = try studio.play(&.{ .name = "cloud", .place = .{ .position = .{ 0, 2, 0 } } });
    studio.run(6);
    return studio.picture(320, 240);
}

test "effects: a cloud that is thin and small because it is slow is shaded as one that is so by itself" {
    const by_speed = try pictureOf(
        \\{"length": 10, "emitters": [{"name": "smoke", "burst": 160, "life": 10, "shape": {"kind": "sphere", "radius": 0.9}, "speed": 0,
        \\  "size": 1.6, "sprite": "soft", "color": [0.6, 0.6, 0.6, 1], "lit": 1,
        \\  "by_speed": {"speed": [1, 2], "size": [0.5, 1], "color": [[1, 0.5, 0.25, 0.25], [1, 1, 1, 1]]}}]}
    );
    defer allocator.free(by_speed);
    const by_itself = try pictureOf(
        \\{"length": 10, "emitters": [{"name": "smoke", "burst": 160, "life": 10, "shape": {"kind": "sphere", "radius": 0.9}, "speed": 0,
        \\  "size": 0.8, "sprite": "soft", "color": [0.6, 0.3, 0.15, 0.25], "lit": 1}]}
    );
    defer allocator.free(by_itself);
    try reference_picture.expectSame(by_itself, by_speed);
}
