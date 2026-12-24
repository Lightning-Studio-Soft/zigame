//! Strokes painted on a picture (`on_pixels.zig`): they land where the camera
//! says, cover what they should with smooth edges, and leave the rest alone.
const std = @import("std");
const math = @import("../math/vec.zig");
const pen_mod = @import("pen.zig");
const on_pixels = @import("on_pixels.zig");
const Batch = @import("../gpu/overlay_batch.zig").Batch;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const size = 40;

/// A camera at +Z looking at the origin: 2 m top to bottom, a pixel 0.05 m.
fn flatView() pen_mod.View {
    return pen_mod.View.init(math.lookAtRh(math.vec3(0, 0, 5), math.vec3(0, 0, 0), math.vec3(0, 1, 0)), math.orthographicOffCenterRh(-1, 1, 1, -1, 0.1, 10), size, size);
}

fn at(pixels: []const u8, column: usize, row: usize) [4]u8 {
    return pixels[(row * size + column) * 4 ..][0..4].*;
}

test "a stroke lands where the camera sees it, over whatever is there" {
    var pixels: [size * size * 4]u8 = @splat(100);
    var batch = Batch.init(allocator);
    defer batch.deinit();
    // A red square 0.5 m to a side, from the middle to the right and up.
    try batch.addQuad(math.vec3(0, 0, 0), math.vec3(0.5, 0, 0), math.vec3(0.5, 0.5, 0), math.vec3(0, 0.5, 0), .{ 1, 0, 0, 1 });
    // A line half as strong along the bottom, one pixel wide.
    try batch.addLine(math.vec3(-1, -0.875, 0), math.vec3(1, -0.875, 0), .{ 0, 1, 0, 0.5 });
    try on_pixels.draw(allocator, &pixels, size, size, &batch, flatView());
    try expectEqual([4]u8{ 255, 0, 0, 100 }, at(&pixels, 21, 18));
    try expectEqual([4]u8{ 255, 0, 0, 100 }, at(&pixels, 29, 10));
    // The two triangles of a square meet without a seam.
    for (0..10) |step| try expectEqual([4]u8{ 255, 0, 0, 100 }, at(&pixels, 20 + step, 19 - step));
    try expectEqual([4]u8{ 100, 100, 100, 100 }, at(&pixels, 19, 18));
    try expectEqual([4]u8{ 100, 100, 100, 100 }, at(&pixels, 21, 21));
    const line = at(&pixels, 3, 37);
    try expect(line[0] == 50 and line[1] > 175 and line[1] < 180);
    try expectEqual([4]u8{ 100, 100, 100, 100 }, at(&pixels, 3, 36));
}

test "a slanted edge is smooth, and nothing off the picture or behind the camera is drawn" {
    var pixels: [size * size * 4]u8 = @splat(0);
    var batch = Batch.init(allocator);
    defer batch.deinit();
    try batch.addTriangle(math.vec3(-1, -1, 0), math.vec3(1, -1, 0), math.vec3(-1, 0.6, 0), .{ 1, 1, 1, 1 });
    try batch.addTriangle(math.vec3(50, 0, 0), math.vec3(60, 0, 0), math.vec3(50, 1, 0), .{ 1, 1, 1, 1 });
    try batch.addLine(math.vec3(std.math.nan(f32), 0, 0), math.vec3(1, 1, 0), .{ 1, 1, 1, 1 });
    try on_pixels.draw(allocator, &pixels, size, size, &batch, flatView());
    var part: usize = 0;
    for (0..size * size) |index| {
        const red = pixels[index * 4];
        if (red > 0 and red < 255) part += 1;
    }
    try expect(part > 20 and part < 90);
    const behind = pen_mod.View.init(math.lookAtRh(math.vec3(0, 0, -5), math.vec3(0, 0, -9), math.vec3(0, 1, 0)), math.perspectiveFovRh(1, 1, 0.1, 10), size, size);
    var untouched: [size * size * 4]u8 = @splat(7);
    try on_pixels.draw(allocator, &untouched, size, size, &batch, behind);
    for (untouched) |value| try expectEqual(@as(u8, 7), value);
}

test "a muted picture is greyer and darker, and keeps its alpha" {
    var pixels = [_]u8{ 200, 100, 0, 255 };
    on_pixels.mute(&pixels, 0.5);
    try expect(pixels[0] < 150 and pixels[2] > 20 and pixels[3] == 255);
    try expect(pixels[0] > pixels[1] and pixels[1] > pixels[2]);
    var same = [_]u8{ 200, 100, 0, 255 };
    on_pixels.mute(&same, 0);
    try expectEqual([4]u8{ 200, 100, 0, 255 }, same);
}
